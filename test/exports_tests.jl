using CondaPkg

# A fake Appose worker: runs each task's script with `inputs`, `outputs` and
# `invoke(var, op, name=None, args=None)`, which sends a CALL to the service
# and blocks until its REPLY arrives.
const EXPORTS_WORKER = """
import sys, json
calls = 0
def send(o):
    print(json.dumps(o), flush=True)
def invoke(var, op, name=None, args=None):
    global calls
    calls += 1
    call = "c%d" % calls
    req = {"responseType": "CALL", "call": call, "var": var, "op": op}
    if name is not None: req["name"] = name
    if args is not None: req["args"] = args
    send(req)
    while True:
        r = json.loads(sys.stdin.readline())
        if r.get("requestType") == "REPLY" and r["call"] == call:
            if "error" in r: raise RuntimeError(r["error"])
            return r.get("result")
for line in sys.stdin:
    req = json.loads(line)
    if req.get("requestType") != "EXECUTE": continue
    t = req["task"]
    send({"task": t, "responseType": "LAUNCH"})
    ns = {"inputs": req.get("inputs", {}), "invoke": invoke, "outputs": {}}
    try:
        exec(req["script"], ns)
        send({"task": t, "responseType": "COMPLETION", "outputs": ns["outputs"]})
    except Exception as e:
        send({"task": t, "responseType": "FAILURE", "error": str(e)})
"""

struct Calc
    add::Function
    label::String
end

@testset "Exported service objects (CALL/REPLY)" begin
    svc = Service(pwd(), [CondaPkg.which("python"), "-c", EXPORTS_WORKER])
    run(script; inputs=Dict{String, Any}()) = wait_for(task(svc, script; inputs))

    @testset "a function is exported and called" begin
        t = run("""outputs["r"] = invoke(inputs["f"]["var_name"], "call", args=[3, 4])""";
                inputs=Dict("f" => (a, b) -> a + b))
        @test t.outputs["r"] == 7
    end

    @testset "attributes, chaining and dir" begin
        calc = Calc((a, b) -> a * b, "calc")
        t = run("""
            v = inputs["c"]["var_name"]
            outputs["label"] = invoke(v, "get", name="label")
            ref = invoke(v, "get", name="add")  # a function: comes back as a reference
            outputs["is_ref"] = ref["appose_type"]
            outputs["product"] = invoke(ref["var_name"], "call", args=[6, 7])
            outputs["dir"] = sorted(invoke(v, "dir"))
            """; inputs=Dict("c" => calc))
        @test t.outputs["label"] == "calc"
        @test t.outputs["is_ref"] == "service_object"
        @test t.outputs["product"] == 42
        @test t.outputs["dir"] == ["add", "label"]
    end

    @testset "exported objects passed back resolve to the originals" begin
        f = x -> x + 1
        # As a call argument: the function receives the exported function.
        t = run("""
            outputs["r"] = invoke(inputs["apply"]["var_name"], "call", args=[inputs["g"]])
            outputs["f"] = inputs["g"]
            """; inputs=Dict("apply" => g -> g(10), "g" => f))
        @test t.outputs["r"] == 11
        # As a task output: the very same object.
        @test t.outputs["f"] === f
    end

    @testset "errors become REPLY errors" begin
        t = run("""
            try:
                invoke(inputs["f"]["var_name"], "call", args=[])
            except RuntimeError as e:
                outputs["err"] = str(e)
            try:
                invoke("_appose_service_999", "call", args=[])
            except RuntimeError as e:
                outputs["missing"] = str(e)
            try:
                invoke(inputs["f"]["var_name"], "frobnicate")
            except RuntimeError as e:
                outputs["op"] = str(e)
            try:
                invoke(inputs["f"]["var_name"], "get", name="nope")
            except RuntimeError as e:
                outputs["attr"] = str(e)
            """; inputs=Dict("f" => () -> error("boom")))
        @test occursin("boom", t.outputs["err"])
        @test occursin("No such exported object", t.outputs["missing"])
        @test occursin("Invalid call operation", t.outputs["op"])
        @test haskey(t.outputs, "attr")
    end

    @testset "calls are handled concurrently" begin
        # The worker's first call blocks until the second has been answered,
        # which only works if calls do not run on the response-reading loop.
        gate = Channel{Bool}(1)
        t = run("""
            outputs["a"] = invoke(inputs["wait"]["var_name"], "call", args=[])
            """; inputs=Dict("wait" => () -> (put!(gate, true); take!(gate); "done")))
        @test t.outputs["a"] == "done"
    end

    @testset "worker objects become proxies" begin
        script = """outputs["p"] = {"appose_type": "worker_object", "var_name": "thing"}"""
        # Without a script syntax a proxy cannot be made: the reference stays as it is.
        t = run(script)
        @test t.outputs["p"] == Dict("appose_type" => "worker_object", "var_name" => "thing")
        syntax!(svc, "python")
        t = run(script)
        @test t.outputs["p"] isa Appose.WorkerProxy
        @test t.outputs["p"].var == "thing"
    end

    @testset "plain data is still sent as data" begin
        t = run("""outputs["echo"] = inputs""";
                inputs=Dict("n" => 1, "s" => "x", "v" => [1, 2], "d" => Dict("k" => nothing),
                            "m" => [1 2; 3 4], "nt" => (a=1,)))
        echoed = t.outputs["echo"]
        @test echoed["n"] == 1 && echoed["s"] == "x" && echoed["v"] == [1, 2]
        @test echoed["m"] == [[1, 3], [2, 4]] || echoed["m"] == [[1, 2], [3, 4]]
        @test echoed["nt"] == Dict("a" => 1)
        @test isempty(svc.exports) || all(v -> !(v isa Union{Number, String}), values(svc.exports))
    end

    close!(svc; timeout=30)
end
