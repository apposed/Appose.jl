# Tests against a real appose-python worker that implements the protocol features
# Appose.jl relies on beyond the released 0.12: libraries, calls from the worker
# (CALL/REPLY exports), and the HELLO handshake. They run when the Python in the
# test environment has them, or when APPOSE_TEST_PYTHON names a Python that does,
# for example one made with:
#
#     python -m venv v && v/bin/pip install https://github.com/apposed/appose-python/archive/refs/heads/main.zip

using CondaPkg

# A Python that has the features, or nothing.
function real_worker_python()
    candidates = String[]
    haskey(ENV, "APPOSE_TEST_PYTHON") && push!(candidates, ENV["APPOSE_TEST_PYTHON"])
    push!(candidates, CondaPkg.which("python"))
    for py in candidates
        ok = try
            success(pipeline(`$py -c "import appose.library, appose.util.proxy as p; p.ServiceProxy"`; stdout=devnull, stderr=devnull))
        catch
            false
        end
        ok && return py
    end
    return nothing
end

const REAL_PYTHON = real_worker_python()
real_worker_version() = readchomp(`$REAL_PYTHON -c "from appose._version import __version__ as v; print(v)"`)
real_worker() = syntax!(Service(pwd(), [REAL_PYTHON, "-c", "import appose.python_worker; appose.python_worker.main()"]), "python")

struct RealCalc
    add::Function
    label::String
end

if REAL_PYTHON === nothing
    # CI sets this, so that a missing worker fails the job instead of skipping the tests.
    get(ENV, "APPOSE_REQUIRE_REAL_WORKER", "0") == "1" &&
        error("APPOSE_REQUIRE_REAL_WORKER is set, but there is no Python with appose 0.13 or newer")
    @info "Skipping the real-worker tests: no Python with appose 0.13 or newer (set APPOSE_TEST_PYTHON)"
else
@testset "real appose-python $(real_worker_version())" begin
    svc = real_worker()
    init!(svc, "import numpy as np\nfrom_init = 123")
    import_library!(svc, "early"; source="state = {'n': 0}\ndef bump():\n    state['n'] += 1\n    return state['n']\n")
    import_library!(svc, "pkg"; source=Dict("__init__.py" => "from .sub import hello", "sub.py" => "def hello(): return 'hi from pkg'"))

    @testset "handshake" begin
        @test result(wait_for(task(svc, "1 + 1"))) == 2
        info = worker_info(svc)
        @test info["implementation"] == "appose-python"
        @test Appose._minor(string(info["version"])) == Appose.APPOSE_VERSION
        @test svc.incompatibility === nothing
    end

    @testset "init! and libraries registered at startup" begin
        @test result(wait_for(task(svc, "'numpy' in __import__('sys').modules and from_init"))) == 123
        @test result(wait_for(task(svc, "import early; early.bump()"))) == 1
        @test result(wait_for(task(svc, "import early; early.bump()"))) == 2   # state persists
        @test result(wait_for(task(svc, "import pkg; pkg.hello()"))) == "hi from pkg"
    end

    @testset "library registered with a running worker" begin
        import_library!(svc, "late"; source="value = 'late'")
        @test result(wait_for(task(svc, "import late; late.value"))) == "late"
        # unchanged source is a no-op: state kept; changed source evicts the module
        import_library!(svc, "early"; source="state = {'n': 0}\ndef bump():\n    state['n'] += 1\n    return state['n']\n")
        @test result(wait_for(task(svc, "import early; early.bump()"))) == 3
        import_library!(svc, "early"; source="def bump(): return 'new'")
        @test result(wait_for(task(svc, "import early; early.bump()"))) == "new"
        mktempdir() do d
            write(joinpath(d, "frompath.py"), "answer = 42\n")
            import_library!(svc, "frompath"; path=joinpath(d, "frompath.py"))
            @test result(wait_for(task(svc, "import frompath; frompath.answer"))) == 42
            mkpath(joinpath(d, "pk", "inner")); write(joinpath(d, "pk", "__init__.py"), "")
            write(joinpath(d, "pk", "inner", "m.py"), "x = 'deep'\n")
            import_library!(svc, "pk"; path=joinpath(d, "pk"))
            @test result(wait_for(task(svc, "from pk.inner import m; m.x"))) == "deep"
        end
    end

    @testset "worker calls Julia (CALL/REPLY)" begin
        t = wait_for(task(svc, "outputs = {'r': f(3, 4)}; task.outputs.update(outputs)"; inputs=Dict("f" => (a, b) -> a + b)))
        @test t.outputs["r"] == 7
        calc = RealCalc((a, b) -> a * b, "calc")
        t = wait_for(task(svc, """
            task.outputs["label"] = c.label
            task.outputs["product"] = c.add(6, 7)
            task.outputs["dir"] = sorted(d for d in dir(c) if not d.startswith("_"))
            """; inputs=Dict("c" => calc)))
        @test t.outputs["label"] == "calc"
        @test t.outputs["product"] == 42
        @test "add" in t.outputs["dir"] && "label" in t.outputs["dir"]
        t = wait_for(task(svc, """
            try:
                f()
            except RuntimeError as e:
                task.outputs["err"] = str(e)
            """; inputs=Dict("f" => () -> error("kaboom"))))
        @test occursin("kaboom", t.outputs["err"])
        f = x -> x + 1
        @test wait_for(task(svc, "f"; inputs=Dict("f" => f))).outputs["result"] === f   # proxy back -> original object
        @test wait_for(task(svc, "apply(g)"; inputs=Dict("apply" => g -> g(10), "g" => f))).outputs["result"] == 11
    end

    @testset "worker objects become proxies" begin
        wait_for(task(svc, """
            class Counter:
                total = 0
                def add(self, n):
                    self.total += n
                    return self.total
            task.export(counter=Counter(), Counter=Counter)
            """))
        counter = proxy(svc, "counter")
        @test counter.add(5) == 5
        @test fetch(counter.total) == 5
        r = wait_for(task(svc, "Counter()")).outputs["result"]   # auto-exported worker object
        @test r isa Appose.WorkerProxy
        @test r.add(2) == 2
    end

    @testset "shared memory, variables, calls" begin
        A = Float32[1 2 3; 4 5 6]; nd = ApposeArray(A)
        t = wait_for(task(svc, "a = nd.ndarray(); a *= 2; task.outputs['shape'] = list(a.shape)"; inputs=Dict("nd" => nd)))
        @test t.outputs["shape"] == [3, 2]; @test array(nd) == 2A
        put_var(svc, "answer", 42); @test get_var(svc, "answer") == 42
        @test call(svc, "max", 3, 9, 4) == 9
    end

    @testset "cancel and failure" begin
        t = task(svc, "import time\nwhile not task.cancel_requested:\n    time.sleep(0.01)\ntask.cancel()"); start!(t); sleep(0.5); cancel!(t)
        @test_throws TaskException wait_for(t); @test t.status == CANCELED
        t = task(svc, "raise ValueError('boom')"); @test_throws TaskException wait_for(t); @test occursin("ValueError: boom", t.error)
    end
    close!(svc; timeout=30)
end

end
