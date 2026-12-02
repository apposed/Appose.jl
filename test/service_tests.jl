@testset "Service and Task API" begin
    svc = start_python_service()
    messages = String[]
    debug!(svc, m -> push!(messages, m))
    @test is_alive(svc)
    @test returncode(svc) === nothing

    @testset "result, outputs, events" begin
        events = Appose.TaskEvent[]
        t = task(svc, """
            for i in range(3):
                task.update("step", i, 3)
            task.outputs["x"] = 7
            5 + 6
            """)
        @test t.status == INITIAL
        listen!(t, e -> push!(events, e))
        @test wait_for(t) === t # starts the task if needed
        @test t.status == COMPLETE
        @test result(t) == 11
        @test t.outputs["x"] == 7
        types = [e.response_type for e in events]
        @test types[1] == Appose.LAUNCH
        @test types[end] == Appose.COMPLETION
        updates = filter(e -> e.response_type == Appose.UPDATE, events)
        @test [(e.message, e.current, e.maximum) for e in updates] ==
              [("step", 0, 3), ("step", 1, 3), ("step", 2, 3)]
        @test all(e -> e.task === t, events)
        # The do-block form of listen!
        seen = String[]
        t2 = task(svc, "7")
        listen!(t2) do event
            push!(seen, string(event.response_type))
        end
        wait_for(t2)
        @test seen == ["LAUNCH", "COMPLETION"]
        # Listeners can only be added before a task starts.
        @test_throws ErrorException listen!(t, e -> nothing)
        # The debug callback saw the traffic.
        @test any(m -> occursin("COMPLETION", m), messages)
    end

    @testset "task registry and uuids" begin
        # A task joins the registry only once started.
        t = task(svc, "1")
        @test Appose.lookup_task(svc, t.uuid) === nothing
        # Uuids do not come from the global RNG, which @testset resets.
        Random.seed!(1); u1 = task(svc, "1").uuid
        Random.seed!(1); u2 = task(svc, "1").uuid
        @test u1 != u2
    end

    @testset "inputs" begin
        t = wait_for(task(svc, "task.outputs['sum'] = a + b"; inputs=Dict("a" => 2, "b" => 3)))
        @test t.outputs["sum"] == 5
    end

    @testset "queue on the main thread" begin
        t = wait_for(task(svc, "import threading; threading.current_thread().name"; queue="main"))
        @test result(t) == "MainThread"
    end

    @testset "failure" begin
        t = task(svc, "raise ValueError('boom')")
        e = try wait_for(t); nothing catch e; e end
        @test e isa TaskException
        @test e.task === t
        @test t.status == FAILED
        @test occursin("ValueError: boom", t.error)
        @test occursin("Task failed", sprint(showerror, e))
        @test_throws TaskException wait_for(t) # still raises once finished
    end

    @testset "cancel" begin
        t = task(svc, """
            import time
            while not task.cancel_requested:
                time.sleep(0.01)
            task.cancel()
            """)
        start!(t)
        sleep(0.3)
        cancel!(t)
        @test_throws TaskException wait_for(t)
        @test t.status == CANCELED
    end

    @testset "start! only once" begin
        t = task(svc, "1")
        start!(t)
        @test_throws ErrorException start!(t)
        wait_for(t)
    end

    @testset "ApposeArray in and out" begin
        A = Float32[1 2 3; 4 5 6]
        nd = ApposeArray(A)
        t = wait_for(task(svc, """
            a = nd.ndarray()
            a *= 2
            task.outputs["shape"] = list(a.shape)
            task.outputs["out"] = nd
            """; inputs=Dict("nd" => nd)))
        @test t.outputs["shape"] == [3, 2]
        out = t.outputs["out"]
        @test out isa ApposeArray
        @test array(out) == 2A

        t = wait_for(task(svc, """
            import appose
            nd2 = appose.NDArray("int32", [2, 3])
            nd2.ndarray()[:] = 9
            task.outputs["r"] = nd2
            """))
        @test array(t.outputs["r"]) == fill(Int32(9), 3, 2)
        dispose!(nd)
    end

    @testset "worker output capture" begin
        wait_for(task(svc, "import sys; print('to stderr', file=sys.stderr)"))
        sleep(0.2)
        @test any(l -> occursin("to stderr", l), error_lines(svc))
        @test isempty(invalid_lines(svc))
    end

    @testset "env!, init!" begin
        s = Service(pwd(), ["julia", "-e", "1"])
        @test env!(s; FOO="bar") === s
        @test s.env_vars["FOO"] == "bar"
        env!(s, Dict("GONE" => nothing))
        @test s.env_vars["GONE"] === nothing
        @test init!(s, "import numpy") === s
        @test s.init_script == "import numpy"
        @test_throws ErrorException close!(s) # not started
    end

    @testset "kill crashes pending tasks" begin
        svc2 = start_python_service()
        t = task(svc2, "import time; time.sleep(60)")
        start!(t)
        sleep(0.5)
        kill!(svc2)
        e = try wait_for(t); nothing catch e; e end
        @test e isa TaskException
        @test t.status == CRASHED
        @test occursin("Worker", t.error)
        @test !is_alive(svc2)
        @test returncode(svc2) !== nothing
        # A dead service cannot be written to.
        @test_throws ErrorException wait_for(task(svc2, "1"))
    end

    @testset "close! with timeout" begin
        svc3 = start_python_service()
        wait_for(task(svc3, "1 + 1"))
        @test close!(svc3; timeout=30) == 0
        @test !is_alive(svc3)
        @test_throws ErrorException wait_for(task(svc3, "1")) # closed for new tasks

        svc4 = start_python_service()
        @test_throws Appose.TimeoutError wait_for(svc4, 0.2)
        close!(svc4; timeout=0) # kills the worker at once
        @test !is_alive(svc4)
    end

    close!(svc; timeout=30)
end

@testset "Task without a service" begin
    t = Appose.Task(nothing, "1 + 1"; inputs=Dict("a" => 1))
    @test t.service === nothing
    @test t.inputs == Dict("a" => 1)
    @test_throws ErrorException start!(t)
    @test_throws ErrorException cancel!(t)
    @test result(t) === nothing
    @test occursin("INITIAL", sprint(show, t))
end

@testset "Response types" begin
    @test Appose.is_terminal(Appose.COMPLETION)
    @test Appose.is_terminal(Appose.FAILURE)
    @test !Appose.is_terminal(Appose.UPDATE)
    @test Appose.parse_response_type("LAUNCH") == Appose.LAUNCH
    @test Appose.parse_response_type("nope") === nothing
end
