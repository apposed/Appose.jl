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
       TaskException, Service, task, start!, listen!, wait_for, cancel!, result, close!,
       get_var, put_var, proxy, julia_worker, ResidentWorker, release!,
       SharedMemory, NDArray,
       @appose, @python_str, @groovy_str, @julia_str, with_worker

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
