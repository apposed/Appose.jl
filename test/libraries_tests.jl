using CondaPkg

# A fake worker with a stub `appose.library.register` that records its calls.
# Like a real worker, it runs APPOSE_LIBRARY_SCRIPT and then APPOSE_INIT_SCRIPT
# at startup, and then runs each task's script with `outputs` in scope.
const LIBRARY_WORKER = """
import sys, json, os, types
registered = []
lib = types.ModuleType("appose.library")
lib.register = lambda *a: registered.append(list(a))
pkg = types.ModuleType("appose"); pkg.library = lib
sys.modules["appose"] = pkg; sys.modules["appose.library"] = lib
def send(o): print(json.dumps(o), flush=True)
ns = {"registered": registered}
for var in ("APPOSE_LIBRARY_SCRIPT", "APPOSE_INIT_SCRIPT"):
    if var in os.environ:
        exec(open(os.environ[var], encoding="utf-8").read(), ns)
for line in sys.stdin:
    req = json.loads(line)
    if req.get("requestType") != "EXECUTE": continue
    t = req["task"]
    send({"task": t, "responseType": "LAUNCH"})
    ns["outputs"] = {}
    try:
        exec(req["script"], ns)
        send({"task": t, "responseType": "COMPLETION", "outputs": ns["outputs"]})
    except Exception as e:
        send({"task": t, "responseType": "FAILURE", "error": str(e)})
"""

library_service() = syntax!(Service(pwd(), [CondaPkg.which("python"), "-c", LIBRARY_WORKER]), "python")

@testset "Libraries" begin
    @testset "script generation" begin
        py = PythonSyntax()
        @test Appose.library_suffix(py) == ".py"
        @test Appose.library_suffix(GroovySyntax()) == ".groovy"
        @test Appose.import_library_script(py, "m", ["m.py" => "x = 1"], "<appose>/m.py", false) ==
              "from appose.library import register as _appose_register\n" *
              "_appose_register('m', {'m.py': 'x = 1'}, '<appose>/m.py', False)\n"
        # Awkward source survives quoting: quotes, backslashes, newlines, unicode.
        src = "s = 'it\\'s'\nprint(\"é ✓\\n\")\t# \\\\ \r\n"
        script = Appose.import_library_script(py, "m", ["m.py" => src], "o", true)
        @test occursin("True)", script)
        g = Appose.import_library_script(GroovySyntax(), "m", Pair{String, String}[], "o", false)
        @test occursin("register('m', [:], 'o', false)", g)
    end

    @testset "validation" begin
        svc = library_service()
        @test_throws ArgumentError import_library!(svc, "not valid"; source="x = 1")
        @test_throws ArgumentError import_library!(svc, "1abc"; source="x = 1")
        @test_throws ArgumentError import_library!(svc, "m")
        @test_throws ArgumentError import_library!(svc, "m"; path=".", source="x = 1")
        @test_throws ArgumentError import_library!(svc, "m"; path=joinpath(tempdir(), "no-such-library"))
        @test_throws ArgumentError import_library!(Service(pwd(), ["x"]), "m"; source="x = 1") # no syntax
        @test isempty(svc.libraries)
    end

    @testset "registered during startup, before the init script" begin
        svc = library_service()
        @test import_library!(svc, "mymod"; source="x = 42") === svc
        import_library!(svc, "mypkg"; source=Dict("__init__.py" => "", "sub/mod.py" => "y = 1"))
        init!(svc, "init_saw = [r[0] for r in registered]")
        t = wait_for(task(svc, """
            outputs["init_saw"] = init_saw
            outputs["registered"] = registered
            """))
        @test t.outputs["init_saw"] == ["mymod", "mypkg"] # libraries ran first
        mod, pkg = t.outputs["registered"]
        @test mod == ["mymod", Dict("mymod.py" => "x = 42"), "<appose>/mymod.py", false]
        @test pkg[1] == "mypkg"
        @test pkg[2] == Dict("__init__.py" => "", "sub/mod.py" => "y = 1")
        @test pkg[3] == "<appose>/mypkg"
        @test pkg[4] == true
        close!(svc; timeout=30)
        @test all(!isfile, svc.temp_files)
    end

    @testset "registered with a running worker" begin
        svc = library_service()
        wait_for(task(svc, "1")) # starts the worker
        import_library!(svc, "later"; source="z = 3") # blocks until registered
        t = wait_for(task(svc, """outputs["names"] = [r[0] for r in registered]"""))
        @test t.outputs["names"] == ["later"]
        close!(svc; timeout=30)
    end

    @testset "from a file and a directory" begin
        mktempdir() do dir
            file = joinpath(dir, "single.py")
            write(file, "value = 'é'\n")
            pkg = joinpath(dir, "pkg")
            mkpath(joinpath(pkg, "sub")); mkpath(joinpath(pkg, "__pycache__"))
            write(joinpath(pkg, "__init__.py"), "")
            write(joinpath(pkg, "sub", "deep.py"), "d = 1\n")
            write(joinpath(pkg, "notes.txt"), "not source")
            write(joinpath(pkg, "__pycache__", "x.py"), "ignored")

            svc = library_service()
            import_library!(svc, "single"; path=file)
            import_library!(svc, "pkg"; path=pkg)
            t = wait_for(task(svc, """outputs["registered"] = registered"""))
            single, package = t.outputs["registered"]
            @test single[2] == Dict("single.py" => "value = 'é'\n")
            @test single[3] == replace(abspath(file), '\\' => '/')
            @test single[4] == false
            @test package[2] == Dict("__init__.py" => "", "sub/deep.py" => "d = 1\n")
            @test package[4] == true
            close!(svc; timeout=30)
        end
    end
end

@testset "ResidentWorker" begin
    mktempdir() do dir
        lazy = LazyEnvironment("resident-test", base!(SimpleBuilder(), dir))
        worker = ResidentWorker(lazy, env -> start_python_service())
        messages = String[]
        @test debug!(worker, m -> push!(messages, m)) === worker
        @test environment(worker) === lazy
        @test exclusive(worker) isa ReentrantLock
        @test !is_alive(worker)
        @test !is_built(lazy)

        # The first task builds the environment and starts the worker.
        @test result(wait_for(task(worker, "5 + 6"))) == 11
        @test is_built(lazy)
        @test is_alive(worker)
        svc = service(worker)
        @test service(worker) === svc # reused

        # Exported state stays in the worker between tasks.
        wait_for(task(worker, "task.export(counter=10)"))
        @test result(wait_for(task(worker, "counter + 1"))) == 11
        @test any(m -> occursin("COMPLETION", m), messages) # debug output is forwarded
        # ...and the listener can change at any time.
        debug!(worker, nothing)
        n = length(messages)
        wait_for(task(worker, "1"))
        @test length(messages) == n

        # Exclusive use.
        lock(exclusive(worker)) do
            @test result(wait_for(task(worker, "2"))) == 2
        end

        # Kill: pending tasks crash, and the next task transparently starts a new worker.
        t = task(worker, "import time; time.sleep(60)")
        start!(t)
        sleep(0.5)
        kill!(worker)
        @test_throws TaskException wait_for(t)
        @test !is_alive(worker)
        @test result(wait_for(task(worker, "7"))) == 7
        @test service(worker) !== svc
        e = try wait_for(task(worker, "counter")); nothing catch e; e end
        @test e isa TaskException # the new process has no state

        # Release ends the worker gently; the environment stays built.
        release!(worker)
        @test !is_alive(worker)
        @test is_built(lazy)
        release!(worker); kill!(worker) # no-ops when there is no worker
        @test result(wait_for(task(worker, "8"))) == 8
        close!(worker)
        @test !is_alive(worker)
    end

    # A failing build surfaces when the worker is first used.
    broken = ResidentWorker(LazyEnvironment("resident-fail", base!(SimpleBuilder(), joinpath(tempdir(), "no-such-dir-appose"))),
                            env -> start_python_service())
    @test_throws BuildException task(broken, "1")
    @test !is_alive(broken)
end
