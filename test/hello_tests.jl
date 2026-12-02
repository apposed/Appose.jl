using CondaPkg

# A minimal Appose worker. If `version` is given, it identifies itself with a
# HELLO response first; it then completes every task with result 42.
function fake_worker(version::Union{String, Nothing})
    hello = version === nothing ? "" :
        "print(json.dumps({'responseType': 'HELLO', 'implementation': 'fake', 'version': '$version'}), flush=True)"
    script = """
        import sys, json
        $hello
        for line in sys.stdin:
            req = json.loads(line)
            print(json.dumps({'task': req['task'], 'responseType': 'LAUNCH'}), flush=True)
            print(json.dumps({'task': req['task'], 'responseType': 'COMPLETION', 'outputs': {'result': 42}}), flush=True)
        """
    return [CondaPkg.which("python"), "-c", script]
end

# Wait until `f()` is true, or fail after a timeout.
function wait_until(f; timeout=30.0)
    t0 = time()
    while !f()
        time() - t0 > timeout && return false
        sleep(0.05)
    end
    return true
end

@testset "Version compatibility (HELLO)" begin
    @test Appose.APPOSE_VERSION == "0.13"
    @test Appose._minor("0.13.0.dev0") == "0.13"
    @test Appose._minor("0.13.2") == "0.13"
    @test Appose._minor("0.13.1-SNAPSHOT") == "0.13"
    @test Appose._minor("1.2") == "1.2"
    @test Appose._minor("nonsense") === nothing

    @testset "compatible worker" begin
        svc = Service(pwd(), fake_worker("0.13.5"))
        t = wait_for(task(svc, "anything"))
        @test result(t) == 42
        @test worker_info(svc)["implementation"] == "fake"
        @test worker_info(svc)["version"] == "0.13.5"
        @test svc.incompatibility === nothing
        close!(svc; timeout=30)
    end

    @testset "incompatible worker is rejected" begin
        svc = Service(pwd(), fake_worker("9.9.9"))
        start!(svc)
        @test wait_until(() -> svc.incompatibility !== nothing)
        @test occursin("fake 9.9.9 is incompatible", svc.incompatibility)
        @test occursin("Appose $(Appose.APPOSE_VERSION).x", svc.incompatibility)
        @test occursin("APPOSE_SKIP_VERSION_CHECK", svc.incompatibility)
        @test wait_until(() -> !is_alive(svc)) # the worker was killed
        @test worker_info(svc)["version"] == "9.9.9"

        # A task started afterwards crashes at once, with the reason.
        t = Appose.Task(svc, "1")
        e = try wait_for(t); nothing catch e; e end
        @test e isa TaskException
        @test t.status == CRASHED
        @test occursin("incompatible", t.error)
    end

    @testset "a task pending when the worker is rejected crashes" begin
        svc = Service(pwd(), fake_worker("9.9.9"))
        t = task(svc, "1") # starts the worker; HELLO arrives while we wait
        e = try wait_for(t); nothing catch e; e end
        @test e isa TaskException
        @test t.status == CRASHED
        @test occursin("incompatible", t.error)
    end

    @testset "APPOSE_SKIP_VERSION_CHECK" begin
        withenv("APPOSE_SKIP_VERSION_CHECK" => "1") do
            svc = Service(pwd(), fake_worker("9.9.9"))
            @test result(wait_for(task(svc, "x"))) == 42
            @test svc.incompatibility === nothing
            close!(svc; timeout=30)
        end
    end

    @testset "workers that never identify themselves" begin
        # Released workers do not send HELLO, so they are accepted by default.
        svc = Service(pwd(), fake_worker(nothing))
        @test result(wait_for(task(svc, "x"))) == 42
        @test worker_info(svc) === nothing
        close!(svc; timeout=30)

        # But a service can insist on one.
        strict = Service(pwd(), fake_worker(nothing); require_hello=true)
        t = task(strict, "x")
        e = try wait_for(t); nothing catch e; e end
        @test e isa TaskException
        @test occursin("did not identify itself", t.error)
        @test strict.incompatibility !== nothing
    end

    @testset "real worker" begin
        # Whatever version of the Python worker is installed, tasks run:
        # old ones send no HELLO, and new ones must match APPOSE_VERSION.
        svc = start_python_service()
        @test result(wait_for(task(svc, "1 + 1"))) == 2
        info = worker_info(svc)
        info === nothing || @test Appose._minor(string(info["version"])) == Appose.APPOSE_VERSION
        close!(svc; timeout=30)
    end
end
