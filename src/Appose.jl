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

# Only the everyday API is exported; the rest is reached as Appose.name. In particular,
# we don't export Task, because that collides with Base.Task: use Appose.Task.
export TaskStatus, INITIAL, QUEUED, RUNNING, COMPLETE, CANCELED, FAILED, CRASHED,
       TaskException, Service, task, start!, listen!, wait_for, cancel!, result,
       get_var, put_var, proxy, julia_worker, ResidentWorker, release!,
       SharedMemory, ApposeArray,
       @appose, @python_str, @groovy_str, @julia_str, with_worker

# The rest of the supported API is public, though not exported (Julia 1.11+). The
# `public` keyword is a syntax error before 1.11, hence the eval.
@static if VERSION >= v"1.11.0-DEV.469"
    eval(Meta.parse("""
        public NDArray, is_finished, is_error, TaskEvent, ResponseType, current_worker,
               kill!, is_alive, returncode, worker_info, invalid_lines, error_lines,
               debug!, init!, env!, syntax!, import_library!, call, WorkerProxy,
               ScriptSyntax, PythonSyntax, GroovySyntax, script_syntax,
               environment, exclusive, PixiTool, pixi_tool!, install!, self_update!,
               tool_version, is_installed,
               Environment, EnvStatus, BuildException, BuildListener, LazyEnvironment,
               Builder, PixiBuilder, SimpleBuilder, build, rebuild, status, delete, wrap,
               activate, pixi, python, groovy, java, service, appose_envs_dir, is_built,
               add_build_listener!, conda!, pypi!, name!, base!, channels!, flags!,
               content!, file!, url!, lock_content!, lock_file!, lock_url!, scheme!,
               bin_paths!, append_system_path!, subscribe_progress!, subscribe_output!,
               subscribe_error!, bytes, array, dispose!,
               AbstractService, Task, JuliaSyntax, ProxyMember, TimeoutError, run_worker,
               RequestType, is_terminal, APPOSE_VERSION, exit_timeout,
               syntax_name, get_var_script, lookup_script, result_script, put_var_script,
               list_vars_script, call_script, get_attribute_script, get_attributes_script,
               library_suffix, import_library_script
        """))
end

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
