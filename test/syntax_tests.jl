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
    @test_throws TaskException svc["no_such_var"]
    # Iteration lists the exported variables.
    @test sort(collect(keys(svc))) == ["answer", "fresh", "other"]
    @test length(svc) == 3 && !isempty(svc)
    @test Dict(svc) == Dict("answer" => 42, "other" => 7, "fresh" => 11)
    @test svc isa AbstractDict{String, Any}
    @test svc == svc && hash(svc) == hash(svc)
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

    close!(svc; timeout=30)
end
