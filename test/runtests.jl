using Appose
# The names Appose does not export, which the tests use unqualified.
using Appose: NDArray, is_error, is_finished, RequestType, ResponseType, TaskEvent, is_terminal, set_status!,
    kill!, is_alive, returncode, worker_info, invalid_lines, error_lines, debug!, init!,
    env!, syntax!, import_library!, environment, exclusive, PixiTool, pixi_tool!, install!,
    self_update!, tool_version, is_installed, call, WorkerProxy, ScriptSyntax,
    PythonSyntax, GroovySyntax, script_syntax, Environment, EnvStatus, BuildException,
    BuildListener, LazyEnvironment, Builder, PixiBuilder, SimpleBuilder, build, rebuild,
    status, delete, wrap, activate, pixi, python, groovy, java, service, appose_envs_dir,
    is_built, add_build_listener!, conda!, pypi!, name!, base!, channels!, flags!,
    content!, file!, url!, lock_content!, lock_file!, lock_url!, scheme!, bin_paths!,
    append_system_path!, subscribe_progress!, subscribe_output!, subscribe_error!, bytes,
    array, dispose!, current_worker
using Test
using Random
using CondaPkg

"Start a Python worker in the test CondaPkg environment, which provides `appose`."
function start_python_service()::Service
    env = CondaPkg.withenv(() -> Dict{String, String}(ENV))
    python_command = "import appose.python_worker; appose.python_worker.main()"
    svc = Service(pwd(), [CondaPkg.which("python"), "-c", python_command]; env)
    return start!(syntax!(svc, "python"))
end

@testset "Appose.jl Python Service" begin
    svc = start_python_service()
    t = start!(task(svc, "task.outputs['answer'] = 6*7"))
    wait_for(t) # Test actually fails if you don't wait
    @test t.outputs["answer"] == 42

    # Test concurrent wait_for() on a single task.
    t = start!(task(svc, "task.outputs['nohang'] = 1"))
    done = Threads.Atomic{Bool}(false)
    waiter = Threads.@spawn begin
        Appose.wait_for(t)
        done[] = true
    end
    for _ in 1:10
        done[] && break
        sleep(0.01)
    end
    @test done[]  # False means it hung
    
    # 50 concurrent tasks on same service, confirm uuid dispatch
    tasks = [ task(svc,
        "import time, random; time.sleep(0.05*random.random()); task.outputs['v']=$i*2")
              for i in 1:50 ]
    foreach(start!, tasks)
    for t in tasks
        wait_for(t)
    end
    wait_for(tasks[1]) # Shouldn't hang.
    for i in 1:length(tasks)
        @test tasks[i].outputs["v"] == i*2
    end

    # Test mix of success and failure
    tasks = [ task(svc,
        "import time, random; time.sleep(0.05*random.random()); task.outputs['sf']= 'even' if $i % 2 == 0 else odd") #Deliberate NameError
              for i in 1:50 ]
    foreach(start!, tasks)
    for (i, t) in enumerate(tasks)
        if i % 2 == 0
            wait_for(t)
        else
            @test_throws TaskException wait_for(t) # Failed tasks throw
        end
    end
    @test_throws TaskException wait_for(tasks[1]) # Shouldn't hang.
    for i in 1:length(tasks)
        if i % 2 == 0
            @test tasks[i].outputs["sf"] == "even"
        else
            @test occursin("NameError", tasks[1].error)
        end
        
    end

    
    
    @testset "Python-created arrays" begin
        for T in (Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64, Float32, Float64),
            _size in ((2,), (2,3), (2,3,4), (2,3,4,5))
            dtype = lowercase(string(T))
            t = wait_for(task(svc, """
                import appose
                data = appose.NDArray("$dtype", $(collect(reverse(_size))))
                data.ndarray()[$(zero.(_size))] = 123
                task.outputs["result"] = data
                """))
            nd = t.outputs["result"]
            @test nd isa ApposeArray
            A = array(nd)
            @test size(A) == _size
            @test eltype(A) == T
            @test first(A) == 123
        end
    end

    close(svc)
end


@testset "Many tasks complete" begin
    # Without a service, these are driven by hand: queued as if started, then completed.
    tasks = [Appose.Task(nothing, "noop") for _ in 1:50]
    foreach(t -> Appose.set_status!(t, Appose.QUEUED), tasks)
    @async begin
        for t in shuffle(tasks)
            Appose.set_status!(t, Appose.COMPLETE)
        end
    end
    for t in tasks
        Appose.wait_for(t)
        @test t.status == Appose.COMPLETE
    end
end

@testset "TaskStatus enum" begin
    @test is_finished(COMPLETE)
    @test is_finished(FAILED)
    @test !is_finished(RUNNING)
    @test is_error(FAILED)
    @test !is_error(COMPLETE)
end

@testset "Task struct and wait_for" begin
    
    
    # Task with completion
    t = Appose.Task(nothing, "#This task completes")
    @test t.status == Appose.INITIAL
    @test t.uuid != ""
    @test isempty(t.inputs)
    @test isempty(t.outputs)
    # Nothing can start a task without a service, so waiting on it throws instead of hanging.
    @test_throws ErrorException Appose.wait_for(t)
    @test_throws ErrorException wait(t)
    @test_throws ErrorException fetch(t)
    @test t.status == Appose.INITIAL

    # Driven by hand, as if started, it can be waited on.
    Appose.set_status!(t, Appose.QUEUED)
    @async begin
        sleep(0.1)
        Appose.set_status!(t, Appose.COMPLETE)
    end

    Appose.wait_for(t)
    @test t.status == Appose.COMPLETE

    # Task with failure
    t = Appose.Task(nothing, "#This task fails")
    Appose.set_status!(t, Appose.QUEUED)
    @async begin
        sleep(0.05)
        t.error = "Task forced to fail."
        Appose.set_status!(t, Appose.FAILED)
    end
    @test_throws TaskException Appose.wait_for(t)
    @test t.status == Appose.FAILED
    @test t.error == "Task forced to fail."
end


include("shm_tests.jl")
include("service_tests.jl")
include("syntax_tests.jl")
include("base_task_tests.jl")
include("environment_tests.jl")
include("hello_tests.jl")
include("exports_tests.jl")
include("libraries_tests.jl")
include("julia_worker_tests.jl")
include("tool_tests.jl")
include("real_worker_tests.jl")
