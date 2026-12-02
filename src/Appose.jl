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
       @appose, @python_str, @groovy_str, @julia_str, with_worker, current_worker

using JSON
using UUIDs
using ScopedValues
using Mmap
using Downloads
using SHA: sha256
import pixi_jll

include("types.jl")
include("shm.jl")
include("service.jl")
include("syntax.jl")
include("proxy.jl")
include("base_task.jl")
include("scheme.jl")
include("environment.jl")
include("tool.jl")
include("builder.jl")
include("resident.jl")
include("worker.jl")

end # module Appose
