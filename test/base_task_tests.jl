@testset "Appose.Task as a Base.Task" begin
    script(ex) = Appose._appose_script(ex)

    @testset "script generation" begin
        @test script("1 + 1") == ("1 + 1", [])
        s, inputs = script(Meta.parse("\"x + \$y * \$(z + 1)\""))
        @test s == "x + _appose_in1 * _appose_in2"
        @test inputs == ["_appose_in1" => :y, "_appose_in2" => :(z + 1)]
        s, inputs = script(Meta.parse("begin; a = \$n; a + 1; end"))
        @test s == "a = _appose_in1\na + 1"
        @test inputs == ["_appose_in1" => :n]
        @test script(:(sum(1:10)))[1] == "sum(1:10)"
    end

    svc = julia_worker()
    n = 10
    t = @appose svc begin
        sum(1:$n)
    end
    @test t isa Appose.Task
    @test istaskstarted(t)
    @test fetch(t) == 55
    @test istaskdone(t) && !istaskfailed(t)
    @test wait(t) === nothing

    # Without interpolation, and with several.
    @test fetch(@appose svc 6 * 7) == 42
    a, b = 2, 3
    @test fetch(@appose svc $a + $b) == 5
    # A string is a script in the worker's language, with inputs interpolated.
    @test fetch(@appose svc "x = $a; x * $b") == 6

    # The worker sees its own globals, not ours.
    local_only = 1
    @test_throws TaskException fetch(@appose svc local_only + 1)

    # A failing task.
    bad = @appose svc error("boom")
    @test_throws TaskException wait(bad)
    @test istaskdone(bad) && istaskfailed(bad)

    # schedule starts a task made by task().
    t = task(svc, "1 + 1")
    @test !istaskstarted(t) && !istaskdone(t)
    @test schedule(t) === t
    @test fetch(t) == 2

    close(svc)
end

@testset "String macros and with_worker" begin
    @test Appose._interpolate("a + \$x * \$(y + 1) + \$\$z") ==
          ("a + _appose_in1 * _appose_in2 + \$z", ["_appose_in1" => :x, "_appose_in2" => :(y + 1)])
    @test_throws ArgumentError Appose._interpolate("trailing \$")
    @test_throws ArgumentError Appose._interpolate("bad \$ 1")
    # Names follow Julia's identifier rules, including Unicode, and stop before != and !==.
    @test Appose._interpolate("\$α + \$xα + \$x₁") ==
          ("_appose_in1 + _appose_in2 + _appose_in3", ["_appose_in1" => :α, "_appose_in2" => :xα, "_appose_in3" => :x₁])
    @test Appose._interpolate("\$x!=0") == ("_appose_in1!=0", ["_appose_in1" => :x])
    @test Appose._interpolate("\$x!==y") == ("_appose_in1!==y", ["_appose_in1" => :x])
    @test Appose._interpolate("\$f!(1) \$g!") == ("_appose_in1(1) _appose_in2", ["_appose_in1" => :f!, "_appose_in2" => :g!])
    @test_throws ArgumentError current_worker()

    svc = julia_worker()
    n = 4
    # The suffix names the worker.
    t = julia"sum(1:$n)"svc
    @test t isa Appose.Task && istaskstarted(t)
    @test fetch(t) == 10
    # Without a suffix, the scoped worker is used, including by @appose.
    with_worker(svc) do w
        @test w === svc && current_worker() === svc
        @test fetch(julia"$n * 2") == 8
        @test fetch(@appose $n + 1) == 5
        @test fetch(julia"""
            x = $(n + 1)
            x * 2
            """) == 10
    end
    @test_throws ArgumentError current_worker()
    # The block may take no argument.
    @test with_worker(() -> fetch(julia"$n + 1"), svc) == 5
    with_worker(svc) do
        @test fetch(julia"$n + 2") == 6
    end
    # A script for another language is refused.
    @test_throws ArgumentError python"1 + 1"svc
    @test_throws ArgumentError groovy"1 + 1"svc
    close(svc)
end

@static if VERSION >= v"1.11.0-DEV.469"
    @testset "public API" begin
        for name in (:python, :build, :call, :array, :is_finished, :TaskEvent, :current_worker,
                     :AbstractService, :Task, :JuliaSyntax, :run_worker, :TimeoutError,
                     :lookup_script, :result_script)
            @test Base.ispublic(Appose, name)
            @test !Base.isexported(Appose, name)
        end
        @test Base.isexported(Appose, :task) && Base.ispublic(Appose, :task)
        # Internals stay private.
        @test !Base.ispublic(Appose, :set_status!) && !Base.ispublic(Appose, :handle_response!)
        @test !Base.ispublic(Appose, :encode) && !Base.ispublic(Appose, :WorkerTask)
    end
end

@testset "Keyword arguments as task inputs" begin
    svc = julia_worker()
    @test fetch(task(svc, "a + b"; a=2, b=3)) == 5
    # inputs still works, and is merged with the keywords.
    @test fetch(task(svc, "a + b"; inputs=Dict("a" => 2), b=3)) == 5
    @test fetch(task(svc, "a + b"; inputs=Dict("a" => 2, "b" => 3))) == 5
    # queue is the one reserved keyword; an input called queue goes in inputs.
    @test fetch(task(svc, "queue * 2"; inputs=Dict("queue" => 21))) == 42
    @test fetch(task(svc, "Threads.threadid()"; queue="main")) == 1
    @test fetch(task(svc, "x"; queue="main", x=7)) == 7
    # An input given twice is an error.
    @test_throws ArgumentError task(svc, "a"; inputs=Dict("a" => 1), a=2)
    # No inputs at all.
    @test fetch(task(svc, "nothing")) === nothing
    close(svc)
end

@testset "close" begin
    svc = julia_worker()
    @test fetch(task(svc, "1 + 1")) == 2
    @test close(svc; timeout=30) == 0
    @test !is_alive(svc)
end

@testset "open and isopen" begin
    svc = julia_worker()
    @test !isopen(svc)
    @test open(svc) === svc
    @test isopen(svc)
    @test fetch(task(svc, "1 + 1")) == 2
    close(svc; timeout=30)
    @test !isopen(svc)

    # The do block closes the service afterward, and returns the block's value.
    kept = nothing
    value = open(julia_worker(); timeout=30) do s
        kept = s
        @test isopen(s)
        fetch(task(s, "5 + 6"))
    end
    @test value == 11
    @test !isopen(kept)

    # It closes the service when the block throws, too.
    kept = nothing
    @test_throws ErrorException open(julia_worker(); timeout=30) do s
        kept = s
        fetch(task(s, "1"))
        error("boom")
    end
    @test !isopen(kept)
end

@testset "Review regressions" begin
    @testset "displaying a service does not contact the worker" begin
        bare = Service(pwd(), ["julia"])                 # no syntax: listing would throw
        @test sprint(show, MIME"text/plain"(), bare) == sprint(show, bare)
        fresh = julia_worker()
        @test occursin("not started", sprint(show, MIME"text/plain"(), fresh))
        @test !isopen(fresh)                             # and displaying did not start it
        @test occursin("not started", repr(fresh))
    end

    svc = julia_worker()

    @testset "only exported variables are keys" begin
        @test isempty(svc) && collect(keys(svc)) == String[]
        @test !haskey(svc, "sum") && !haskey(svc, "task") && !haskey(svc, "ApposeArray")
        @test get(svc, "sum", :dflt) === :dflt
        @test_throws KeyError svc["task"]
        @test get!(svc, "count", 0) == 0 && svc["count"] == 0   # not Base.count
        fetch(task(svc, "merely_assigned = 1"))
        @test !haskey(svc, "merely_assigned")
        n = 3
        @test fetch(julia"string(\"n is \", $n)"svc) == "n is 3"
    end

    @testset "dictionary values survive a lookup" begin
        svc["config"] = Dict("x" => 1, "nested" => Dict("y" => [1, 2]))
        @test svc["config"] == Dict("x" => 1, "nested" => Dict("y" => [1, 2]))
        svc["tricky"] = Dict("result" => 5)       # a dict with a "result" entry stays whole
        @test svc["tricky"] == Dict("result" => 5)
        @test get(svc, "tricky", nothing) == Dict("result" => 5)
        @test haskey(svc, "tricky")
        @test Dict(svc)["config"] == Dict("x" => 1, "nested" => Dict("y" => [1, 2]))
        fetch(task(svc, "task.export(table=Dict(\"a\" => 1))"))
        @test fetch(task(svc, "table[\"a\"]")) == 1
        @test call(svc, "identity", Dict("k" => 2)) == Dict("k" => 2)
    end

    @testset "only a missing variable counts as missing" begin
        @test get(svc, "no_such_variable", :dflt) === :dflt
        @test !haskey(svc, "no_such_variable")
        @test_throws KeyError svc["no_such_variable"]
        # Names are data, not code: an expression is just a name that does not exist.
        @test get(svc, "error(\"boom\")", :dflt) === :dflt
        fetch(task(svc, """
            struct Gauge; level::Int; end
            function Base.getproperty(g::Gauge, s::Symbol)
                s === :broken && return gauge_helper()      # UndefVarError for a missing helper
                s === :gauge && return no_such_global       # UndefVarError naming nothing on the path
                s === :fails && error("boom")
                return getfield(g, s)
            end
            Base.propertynames(::Gauge) = (:level, :broken, :gauge, :fails)
            task.export(gauge=Gauge(3))
            """))
        @test svc["gauge.level"] == 3
        @test haskey(svc, "gauge") && haskey(svc, "gauge.level")
        @test get(svc, "gauge.nothere", :dflt) === :dflt
        @test !haskey(svc, "gauge.nothere")
        @test get(svc, "gauge.level.nothere", :dflt) === :dflt
        @test get(svc, "no_such_variable.level", :dflt) === :dflt
        # A property that exists but fails to compute propagates, whatever the error names.
        for name in ("gauge.broken", "gauge.gauge", "gauge.fails")
            @test_throws TaskException get(svc, name, :dflt)
            @test_throws TaskException haskey(svc, name)
            @test_throws TaskException get!(svc, name, 0)
            @test_throws TaskException svc[name]
        end
    end

    @testset "a service is passed as a reference, and compares by identity" begin
        @test Appose.encode(svc) === svc
        @test Appose.encode(svc, x -> :reference) === :reference
        @test Appose.encode(Dict("s" => svc), x -> :reference) == Dict("s" => :reference)
        other = julia_worker()
        @test !(svc == other) && !isequal(svc, other)
        d = Dict(svc)
        @test !(svc == d) && !(d == svc) && !isequal(svc, d) && !isequal(d, svc)
        @test hash(svc) != hash(d)
    end

    @testset "string macros pass Unicode names and unspaced comparisons" begin
        α = 3
        x = 1
        @test fetch(julia"$α + 1"svc) == 4
        @test fetch(julia"$x!=0"svc) === true
        @test fetch(julia"$x!==1"svc) === false
    end

    @testset "a service returned by a task, or exported, is a reference" begin
        # A task returning a service sends a reference back, not the service's variables.
        t = wait_for(task(svc, "using Appose\nAppose.Service(pwd(), [\"julia\"])"))
        @test collect(keys(t.outputs)) == ["result"]
        @test result(t) isa Appose.WorkerProxy
        # A worker reading an exported service's properties gets its fields, not its variables.
        bare = Service(pwd(), ["julia"])
        @test Appose._get_attribute(bare, "cwd") == bare.cwd
        @test "cwd" in Appose._attribute_names(bare)
        @test_throws Exception Appose._get_attribute(bare, "no_such_field")
    end

    @testset "@appose keeps the quotes of literals" begin
        @test Appose._appose_script(Meta.parse("begin; \"done\"; end"))[1] == "\"done\""
        @test Appose._appose_script(Meta.parse("'a'"))[1] == "'a'"
        @test Appose._appose_script(Meta.parse("begin; x = 1; \"s\"; end"))[1] == "x = 1\n\"s\""
        @test fetch(@appose svc begin; "done"; end) == "done"
        @test fetch(@appose svc begin; x = 2; "v=" * string(x); end) == "v=2"
    end

    close(svc; timeout=30)
end
