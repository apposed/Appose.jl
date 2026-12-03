# A syntax with only a name, to check the defaults.
struct OtherSyntax <: Appose.ScriptSyntax end
Appose.syntax_name(::OtherSyntax) = "other"

@testset "ScriptSyntax" begin
    py = script_syntax("python")
    @test py isa PythonSyntax
    @test Appose.syntax_name(py) == "python"
    @test script_syntax("groovy") isa GroovySyntax
    @test script_syntax("cobol") === nothing

    @test Appose.get_var_script(py, "x") == "x"
    @test Appose.put_var_script(py, "x", "_value") == "x = _value\ntask.export(x=x)"
    @test Appose.call_script(py, "max", ["arg0", "arg1"]) == "max(arg0, arg1)"
    @test Appose.get_attribute_script(py, "obj", "attr") == "obj.attr"
    @test Appose.get_attributes_script(py, "obj") == "dir(obj)"

    gr = GroovySyntax()
    @test Appose.put_var_script(gr, "x", "_value") == "x = _value\ntask.export([x: x])"
    @test occursin("MissingPropertyException", Appose.get_attribute_script(gr, "obj", "attr"))
    @test occursin("metaClass", Appose.get_attributes_script(gr, "obj"))

    # Lookup scripts take the names as string literals, not code.
    for syn in (py, gr, Appose.JuliaSyntax())
        s = Appose.lookup_script(syn, "a.b'c")
        @test occursin("_appose_missing", s)
        @test !occursin("a.b", s)
    end
    @test occursin("binding.hasVariable('a')", Appose.lookup_script(gr, "a.b"))
    @test occursin("['b', 'c']", Appose.lookup_script(gr, "a.b.c"))
    @test occursin("haskey(w.exports, \"a\")", Appose.lookup_script(Appose.JuliaSyntax(), "a"))
    @test_throws ArgumentError Appose.lookup_script(OtherSyntax(), "a")
    @test_throws ArgumentError Appose.lookup_script(OtherSyntax(), "a", false)
    # With fetch=false the found value is not sent back.
    @test occursin("task.outputs['result'] = True", Appose.lookup_script(py, "a", false))
    @test occursin("task.outputs['result'] = _appose_v", Appose.lookup_script(py, "a"))
    @test occursin("task.outputs['result'] = true", Appose.lookup_script(gr, "a", false))
    @test occursin("task.outputs[\"result\"] = true", Appose.lookup_script(Appose.JuliaSyntax(), "a", false))
end

@testset "Service variables, calls, proxies" begin
    # Without a syntax configured, these cannot generate scripts.
    bare = Service(pwd(), ["julia"])
    @test_throws ArgumentError get_var(bare, "x")
    @test_throws ArgumentError put_var(bare, "x", 1)
    @test_throws ArgumentError bare["x"]
    @test_throws ArgumentError call(bare, "max", 1)
    @test_throws ArgumentError proxy(bare, "x")
    @test syntax!(bare, "python").syntax isa PythonSyntax
    @test_throws ArgumentError syntax!(bare, "cobol")

    svc = start_python_service() # configured with the python syntax

    # A worker with nothing exported yet is an empty dictionary.
    @test isempty(svc) && length(svc) == 0 && collect(keys(svc)) == String[]
    # Only exported variables are keys: not builtins, nor the task's own names.
    @test !haskey(svc, "len") && !haskey(svc, "task")
    @test get(svc, "max", :dflt) === :dflt
    @test_throws KeyError svc["len"]
    @test get!(svc, "sorted", 5) == 5 && svc["sorted"] == 5
    wait_for(task(svc, "task._worker.exports.pop('sorted') if hasattr(task._worker, 'exports') else task._worker._exports.pop('sorted')"))
    wait_for(task(svc, "merely_assigned = 1"))
    @test !haskey(svc, "merely_assigned")
    # \$ in a quoted string of the script leaves the placeholder; an f-string evaluates it.
    let n = 3
        @test fetch(python"f'n is {$n}'"svc) == "n is 3"
        @test fetch(python"'n is ' + str($n)"svc) == "n is 3"
    end

    put_var(svc, "answer", 42)
    @test get_var(svc, "answer") == 42
    # The dictionary interface does the same.
    svc["other"] = 7
    @test svc["other"] == 7
    @test haskey(svc, "other") && !haskey(svc, "no_such_var")
    @test get(svc, "no_such_var", :dflt) === :dflt
    @test get(() -> 5, svc, "no_such_var") == 5
    @test get!(svc, "other", 0) == 7
    @test get!(svc, "fresh", 11) == 11 && svc["fresh"] == 11
    @test_throws KeyError svc["no_such_var"]
    # Iteration lists the exported variables.
    @test sort(collect(keys(svc))) == ["answer", "fresh", "other"]
    @test length(svc) == 3 && !isempty(svc)
    @test Dict(svc) == Dict("answer" => 42, "other" => 7, "fresh" => 11)
    @test svc isa AbstractDict{String, Any}
    @test svc == svc && hash(svc) == hash(svc)
    # A dict value stays whole, though the worker takes a final dict as outputs.
    svc["config"] = Dict("x" => 1, "result" => 2)
    @test svc["config"] == Dict("x" => 1, "result" => 2)
    @test call(svc, "dict", Dict("k" => 2)) == Dict("k" => 2)
    # Only a variable or attribute that does not exist is missing; an error in computing a
    # value that exists propagates.
    wait_for(task(svc, """
        class Gauge:
            def __init__(self):
                self.level = 3
            @property
            def broken(self):
                return self.dependency + 1      # AttributeError for 'dependency', not 'broken'
            @property
            def failing(self):
                return gauge_helper()           # NameError for a missing helper
            @property
            def manual(self):
                raise AttributeError()          # no name: 'manual' is in dir(), so not missing
            def __getattr__(self, name):
                if name == 'dynamic':
                    return 'made'
                raise AttributeError(name)      # no name or obj: missing unless dir() lists it
        task.export(gauge=Gauge())
        """))
    @test svc["gauge.level"] == 3
    @test haskey(svc, "gauge")   # without sending the object itself back
    @test haskey(svc, "gauge.level") && get(svc, "gauge.dynamic", nothing) == "made"
    @test !haskey(svc, "gauge.nothere") && get(svc, "gauge.nothere", :dflt) === :dflt
    @test get(svc, "gauge.level.nothere", :dflt) === :dflt   # missing further along the path
    @test get(svc, "no_such_var.level", :dflt) === :dflt
    @test_throws KeyError svc["gauge.nothere"]
    for name in ("gauge.broken", "gauge.failing", "gauge.manual")
        @test_throws TaskException get(svc, name, :dflt)
        @test_throws TaskException haskey(svc, name)
        @test_throws TaskException get!(svc, name, 0)
        @test_throws TaskException svc[name]
    end
    @test !haskey(svc, "gauge.dependency")
    # Exported variables are visible to later tasks.
    @test result(wait_for(task(svc, "answer + 1"))) == 43

    @test call(svc, "max", 3, 9, 4) == 9
    @test call(svc, "len", [1, 2, 3]) == 3
    @test call(svc, "str.upper", "abc") == "ABC"
    @test_throws TaskException call(svc, "no_such_function", 1)

    wait_for(task(svc, """
        class Counter:
            def __init__(self):
                self.total = 0
            def add(self, n):
                self.total += n
                return self.total
        task.export(counter=Counter())
        """))
    p = proxy(svc, "counter")
    @test p isa WorkerProxy
    @test p.add(5) == 5
    @test p.add(2) == 7
    @test fetch(p.total) == 7
    @test :add in propertynames(p)
    @test :total in propertynames(p)
    @test get_var(svc, "counter.total") == 7
    @test_throws TaskException fetch(p.nothing_here)
    @test occursin("counter", sprint(show, p))

    close(svc; timeout=30)
end
