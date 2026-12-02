@testset "Julia worker" begin
    svc = julia_worker()
    run(script; kwargs...) = wait_for(task(svc, script; kwargs...))

    @testset "handshake" begin
        @test result(run("5 + 6")) == 11
        info = worker_info(svc)
        @test info["implementation"] == "appose-julia"
        @test Appose._minor(info["version"]) == Appose.APPOSE_VERSION
        @test svc.incompatibility === nothing
    end

    @testset "results and outputs" begin
        @test result(run("\"a\" * \"b\"")) == "ab"
        t = run("x = 1; y = x + 1; y * 10")
        @test result(t) == 20
        # A dict result becomes the outputs.
        t = run("Dict(\"p\" => 1, \"q\" => [2, 3])")
        @test t.outputs["p"] == 1 && t.outputs["q"] == [2, 3]
        @test !haskey(t.outputs, "result")
        # An assignment or definition at the end has no result.
        @test !haskey(run("z = 5").outputs, "result")
        @test !haskey(run("f(x) = x").outputs, "result")
        t = run("task.outputs[\"a\"] = 7\nnothing")
        @test t.outputs == Dict("a" => 7)
        # Inputs are globals.
        @test result(run("a + b"; inputs=Dict("a" => 2, "b" => 3))) == 5
    end

    @testset "progress updates" begin
        events = Appose.TaskEvent[]
        t = task(svc, """
            for i in 0:2
                task.update("step", i, 3)
            end
            """)
        listen!(t, e -> push!(events, e))
        wait_for(t)
        updates = filter(e -> e.response_type == Appose.UPDATE, events)
        @test [(e.message, e.current, e.maximum) for e in updates] ==
              [("step", 0, 3), ("step", 1, 3), ("step", 2, 3)]
    end

    @testset "failure" begin
        t = task(svc, "error(\"boom\")")
        e = try wait_for(t); nothing catch e; e end
        @test e isa TaskException
        @test t.status == FAILED
        @test occursin("boom", t.error)
        t = task(svc, "1 +")
        @test_throws TaskException wait_for(t) # a syntax error fails the task too
        @test result(run("1 + 1")) == 2        # and the worker carries on
    end

    @testset "cancel" begin
        t = task(svc, """
            while !task.cancel_requested
                sleep(0.01)
            end
            task.cancel()
            """)
        start!(t)
        sleep(0.5)
        cancel!(t)
        @test_throws TaskException wait_for(t)
        @test t.status == CANCELED
    end

    @testset "a busy loop can still be canceled" begin
        # Needs the worker to hear the cancelation while a task hogs a thread.
        t = task(svc, """
            n = 0
            while !task.cancel_requested
                n += 1
            end
            task.cancel()
            """)
        start!(t)
        sleep(1.0)
        # A watchdog turns a hang into a failure in a minute, not a stuck CI job.
        watchdog = Timer(_ -> kill!(svc), 60)
        cancel!(t)
        @test_throws TaskException wait_for(t)
        close(watchdog)
        @test t.status == CANCELED
    end

    @testset "loops at the top level assign to globals" begin
        # Soft scope, as in the REPL: not an error, as in a Julia script.
        t = run("""
            total = 0
            for i in 1:4
                total += i
            end
            total
            """)
        @test result(t) == 10
        @test result(run("k = 0\nwhile k < 5\n    k += 2\nend\nk")) == 6
    end

    @testset "printing goes to stderr, not the protocol" begin
        run("println(\"to stderr\"); 1")
        sleep(0.2)
        @test any(l -> occursin("to stderr", l), error_lines(svc))
        @test isempty(invalid_lines(svc))
    end

    @testset "queue on the main thread" begin
        @test result(run("Threads.threadid()"; queue="main")) == 1
        @test result(run("1 + 1"; queue="main")) == 2
    end

    @testset "variables, calls and exports" begin
        put_var(svc, "answer", 42)
        @test get_var(svc, "answer") == 42
        @test call(svc, "max", 3, 9, 4) == 9
        # task.export keeps objects for later tasks.
        run("task.export(counter=10)")
        @test result(run("counter + 1")) == 11
    end

    @testset "proxies to worker objects" begin
        t = run("""
            struct Counter
                total::Int
                add::Function
            end
            Counter(5, (a, b) -> a + b)
            """)
        counter = result(t)
        @test counter isa Appose.WorkerProxy
        @test fetch(counter.total) == 5
        @test counter.add(2, 3) == 5
        @test Symbol("total") in propertynames(counter)
    end

    @testset "shared memory arrays" begin
        A = Float32[1 2 3; 4 5 6]
        nd = ApposeArray(A)
        t = run("""
            a = array(nd)
            a .*= 2
            task.outputs["size"] = collect(size(a))
            nd
            """; inputs=Dict("nd" => nd))
        @test t.outputs["size"] == [2, 3]  # the Julia worker sees Julia's own size
        @test array(nd) == 2A              # changed in place, through shared memory
        @test array(result(t)) == 2A
        t = run("""
            nd2 = ApposeArray("int32", [2, 3])
            array(nd2) .= 9
            nd2
            """)
        @test array(result(t)) == fill(Int32(9), 3, 2)
        dispose!(nd)
    end

    @testset "the worker calls Julia objects" begin
        # Functions arrive as callable proxies, and structs through their fields.
        @test result(run("f(3, 4)"; inputs=Dict("f" => (a, b) -> a + b))) == 7
        calc = Calc((a, b) -> a * b, "calc")
        t = run("""
            task.outputs["label"] = c.label
            task.outputs["product"] = c.add(6, 7)
            task.outputs["names"] = sort(string.(propertynames(c)))
            """; inputs=Dict("c" => calc))
        @test t.outputs["label"] == "calc"
        @test t.outputs["product"] == 42
        @test t.outputs["names"] == ["add", "label"]
        # An error in Julia surfaces in the worker, which can catch it.
        t = run("""
            try
                f()
            catch e
                task.outputs["err"] = sprint(showerror, e)
            end
            """; inputs=Dict("f" => () -> error("kaboom")))
        @test occursin("kaboom", t.outputs["err"])
        # Handing a proxy back gives the original object.
        f = x -> x + 1
        @test run("f"; inputs=Dict("f" => f)).outputs["result"] === f
    end

    @testset "workers' exports and the service's exports coexist" begin
        t = run("""task.outputs["n"] = g(1)"""; inputs=Dict("g" => x -> x + 100))
        @test t.outputs["n"] == 101
    end

    close(svc; timeout=30)
    @test !is_alive(svc)
end

@testset "Julia worker start-up" begin
    svc = julia_worker()
    init!(svc, "from_init = 99\n_private = 1")
    @test result(wait_for(task(svc, "from_init"))) == 99
    t = task(svc, "_private") # underscore names are not exported
    e = try wait_for(t); nothing catch e; e end
    @test e isa TaskException
    @test occursin("UndefVarError", t.error)
    close(svc; timeout=30)

    # Libraries are not supported by Julia workers.
    @test_throws ArgumentError import_library!(julia_worker(), "m"; source="x = 1")

    # The syntax can be looked up by name.
    @test Appose.script_syntax("julia") isa Appose.JuliaSyntax
    @test Appose.library_suffix(Appose.JuliaSyntax()) == ".jl"
    @test julia_worker(project=nothing).syntax isa Appose.JuliaSyntax
end

@static if !Sys.iswindows()
    @testset "julia_worker in an environment" begin
        mktempdir() do dir
            mkpath(joinpath(dir, "bin"))
            # An environment whose julia is this one, by link.
            symlink(joinpath(Sys.BINDIR, Base.julia_exename()), joinpath(dir, "bin", "julia"))
            env = wrap(dir)
            svc = julia_worker(env)
            @test svc.syntax isa Appose.JuliaSyntax
            @test result(wait_for(task(svc, "5 + 6"))) == 11
            @test result(wait_for(task(svc, "Sys.BINDIR"))) == Sys.BINDIR
            close(svc; timeout=60)
            @test_throws ArgumentError julia_worker(wrap(mktempdir()))
        end
    end
end
