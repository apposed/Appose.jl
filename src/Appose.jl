"""
    Appose

Julia implementation of [Appose](https://apposed.org): interprocess
cooperation with shared memory.

The steps for using Appose are:

1. Build an [`Environment`](@ref) with the dependencies you need.
2. Create a [`Service`](@ref) linked to a *worker*, which runs in its own process.
3. Execute scripts on the worker by creating [`task`](@ref)s.
4. Receive status updates from the task asynchronously via [`listen!`](@ref) callbacks.
"""
module Appose

# We don't export Task, because that collides with Base.Task. Reference Appose.Task instead.
export TaskStatus, INITIAL, QUEUED, RUNNING, COMPLETE, CANCELED, FAILED, CRASHED,
       is_error, is_finished,
       RequestType, ResponseType, TaskEvent, TaskException, is_terminal,
       Service, task, start!, listen!, wait_for, cancel!, result, set_status!,
       close!, kill!, is_alive, returncode, worker_info, invalid_lines, error_lines,
       debug!, init!, env!, syntax!, import_library!, ResidentWorker, environment, exclusive, release!, julia_worker,
       PixiTool, pixi_tool!, install!, self_update!, tool_version, is_installed, get_var, put_var, call, proxy, WorkerProxy,
       ScriptSyntax, PythonSyntax, GroovySyntax, script_syntax,
       Environment, EnvStatus, BuildException, BuildListener, LazyEnvironment,
       Builder, PixiBuilder, SimpleBuilder, build, rebuild, status, delete, wrap, activate,
       pixi, python, groovy, java, service, appose_envs_dir, is_built, add_build_listener!,
       conda!, pypi!, name!, base!, channels!, flags!, content!, file!, url!,
       lock_content!, lock_file!, lock_url!, scheme!, bin_paths!, append_system_path!,
       subscribe_progress!, subscribe_output!, subscribe_error!,
       SharedMemory, NDArray, bytes, array, dispose!,
       start_python_service, register_task!, lookup_task, execute!, handle_response!

using JSON
using UUIDs
using Mmap
# TODO: Make into an extension package
using CondaPkg
using Downloads
using SHA: sha256
import pixi_jll

include("types.jl")
include("shm.jl")
include("service.jl")
include("syntax.jl")
include("proxy.jl")
include("scheme.jl")
include("environment.jl")
include("tool.jl")
include("builder.jl")
include("resident.jl")
include("worker.jl")

"""
    start_python_service() -> Service

Start a Python worker in this package's CondaPkg environment,
which must provide the `appose` Python package.
"""
function start_python_service()::Service
    env = CondaPkg.withenv(() -> Dict{String, String}(ENV))
    python_command = "import appose.python_worker; appose.python_worker.main()"
    svc = Service(pwd(), [CondaPkg.which("python"), "-c", python_command]; env)
    syntax!(svc, "python")
    return start!(svc)
end

"""
   launch_python_apposed()::(; ::Channel, ::Channel)

Deprecating or rewriting this interface soon.
Please use Appose.Service for new code.
"""
function launch_python_apposed()
    python_command = "import appose.python_worker; appose.python_worker.main()"
    to_python = Pipe()
    from_python = Pipe()
    err_python = Pipe()
    p = CondaPkg.withenv() do
        pl = pipeline(
            `python -c $python_command`,
            stdin=to_python,
            stdout=from_python,
            stderr=err_python
        )
        p = run(pl, wait=false)
    end
    Threads.@spawn while true
        println(stderr, readline(err_python))
    end
    output = Channel()
    Threads.@spawn while true
        push!(output, JSON.parse(readline(from_python)))
    end
    input = Channel()
    Threads.@spawn while true
        command = take!(input)
        println(to_python, JSON.json(command))
    end
    return (; input, output)
end


function appose_execute(script, inputs=Dict{String,Any}())::Dict
    # Request dictionary for the legacy channel-based interface.
    return Dict{String, Any}(
        "task" => string(uuid4()),
        "requestType" => "EXECUTE",
        "script" => script,
        "inputs" => inputs
    )
end

"""
create_python_shared_memory(
    input::Channel,
    output::Channel,
    dtype::Type,
    size::Dims
)

Function to test creation of Python Shared Memory
"""
function create_python_shared_memory(
    input::Channel,
    output::Channel,
    dtype::Type,
    size::Dims
)
    # Transform data for Python script
    python_rsize = sizeof(dtype) * prod(size)
    # TODO: Map Julia types to Numpy types via PythonCall?
    python_dtype = lowercase(string(dtype))
    python_size = reverse(size)
    python_zeros = zero.(size)

    # On Windows, a named file mapping disappears as soon as its last handle
    # closes, and the worker drops finished tasks (and their SharedMemory)
    # shortly after completion. Keep the segment alive in the worker so Julia
    # can attach to it. POSIX segments persist independently of the handle.
    keepalive = Sys.iswindows() ?
        "import builtins; builtins.__dict__.setdefault('_appose_jl_shm', []).append(shm)" : ""

    # Indentation matters here
    python_command = """
    import appose
    shm = appose.SharedMemory(create = True, rsize=$python_rsize)
    data = appose.NDArray("$python_dtype", $python_size, shm)
    data.ndarray()[$python_zeros] = 123 # testing
    task.outputs["result"] = data
    $keepalive
    """
    put!(input, appose_execute(python_command))

    # Handle LAUNCH message
    launch = take!(output)::JSON.Object
    if launch["responseType"] == "FAILURE"
        error("Appose Failure: " * launch["error"])
    elseif launch["responseType"] == "LAUNCH"
        @info "Launched" launch["task"]
    else
        error("Unknown Appose Response: " * string(launch))
    end

    # Handle COMPLETION message
    completion = take!(output)
    if completion["responseType"] == "FAILURE"
        error("Appose Failure: " * completion["error"])
    elseif completion["responseType"] == "COMPLETION"
        result = completion["outputs"]["result"]
    else
        error("Unknown Appose Response: " * string(launch))
    end

    return attach_shared_memory(dtype, result["shm"]["name"], size)
end

function create_python_shared_memory(dtype, size)
    in, out = launch_python_apposed()
    return create_python_shared_memory(in, out, dtype, size)
end

end # module Appose
