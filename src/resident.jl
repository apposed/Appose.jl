## A worker that stays resident across tasks, mirroring ResidentWorker in
## appose-python.

"""
    ResidentWorker(environment::LazyEnvironment, launcher)

A worker process that stays resident across tasks: it is started on first use,
reused afterward, and ended only on request.

Keeping the worker alive is what makes repeated runs fast: modules the worker has
imported stay imported, and objects a task hands to `task.export(...)` stay
available to later tasks. The price is that the worker's memory, GPU memory
included, stays claimed until [`release!`](@ref) ends the process, which is the
only reliable way to free it.

The worker runs in a [`LazyEnvironment`](@ref), which it builds if needed; any
number of workers may share one environment. `launcher` creates the worker's
[`Service`](@ref) from the built environment, for example
`env -> init!(python(env), "import numpy")`. If the worker dies (it crashes, or
[`kill!`](@ref) is called), the next task starts a new process.

```julia
lazy = LazyEnvironment("demo", conda!(name!(Appose.pixi(), "demo"), "python>=3.10"))
worker = ResidentWorker(lazy, python)
result(wait_for(task(worker, "5 + 6")))   # builds and starts on first use
release!(worker)                          # ends the process; the environment stays built
```
"""
mutable struct ResidentWorker
    environment::LazyEnvironment
    launcher::Any
    lock::ReentrantLock
    exclusive::ReentrantLock
    debug::Union{Function, Nothing}
    service::Union{Service, Nothing}
end

ResidentWorker(environment::LazyEnvironment, launcher) =
    ResidentWorker(environment, launcher, ReentrantLock(), ReentrantLock(), nothing, nothing)

"The [`LazyEnvironment`](@ref) the worker runs in."
environment(w::ResidentWorker) = w.environment

"""
    exclusive(w::ResidentWorker) -> ReentrantLock

A lock for callers needing exclusive use of the worker, for example to attribute
its output to a single task: `lock(exclusive(w)) do ... end`. The worker's other
functions do not take this lock, so it can be released or killed while someone
holds it.
"""
exclusive(w::ResidentWorker) = w.exclusive

"""
    debug!(w::ResidentWorker, listener)

Set where the worker's debug output goes, as for [`debug!`](@ref) on a service.
It may be changed at any time, including while the worker is running; `nothing`
discards the output. Returns `w`.
"""
function debug!(w::ResidentWorker, listener::Union{Function, Nothing})
    w.debug = listener
    return w
end

function _forward_debug(w::ResidentWorker, message)
    listener = w.debug
    listener === nothing || Base.invokelatest(listener, message)
    return nothing
end

"""
    service(w::ResidentWorker) -> Service

The worker's service, building the environment and starting the worker process
first if needed. Throws [`BuildException`](@ref) if the environment cannot be
built.
"""
function service(w::ResidentWorker)
    lock(w.lock) do
        w.service !== nothing && is_alive(w.service) && return w.service
        svc = w.launcher(get(w.environment))::Service
        debug!(svc, message -> _forward_debug(w, message))
        start!(svc)
        w.service = svc
        return svc
    end
end

"Create a task to run on this worker, starting the worker if needed."
task(w::ResidentWorker, args...; kwargs...) = task(service(w), args...; kwargs...)

"Whether the worker process is currently running."
is_alive(w::ResidentWorker) = lock(w.lock) do
    w.service !== nothing && is_alive(w.service)
end

"""
    release!(w::ResidentWorker)

End the worker process gently, letting pending tasks finish, and release
everything it holds. The environment stays built.
"""
function release!(w::ResidentWorker)
    lock(w.lock) do
        svc = w.service
        svc === nothing && return nothing
        w.service = nothing
        is_alive(svc) && close(svc)
        return nothing
    end
end

"End the worker process immediately, interrupting any pending tasks."
function kill!(w::ResidentWorker)
    lock(w.lock) do
        svc = w.service
        svc === nothing && return nothing
        w.service = nothing
        is_alive(svc) && kill!(svc)
        return nothing
    end
end

Base.close(w::ResidentWorker) = release!(w)

"""
    open(w::ResidentWorker) -> ResidentWorker
    open(f, w::ResidentWorker)

Build the environment if needed and start the worker, as the first task would, and
return `w`. With a function, call `f(w)`, then [`release!`](@ref) the worker, even if
`f` throws, and return `f`'s result.
"""
Base.open(w::ResidentWorker) = (service(w); w)
function Base.open(f::Function, w::ResidentWorker)
    open(w)
    try
        return f(w)
    finally
        close(w)
    end
end

"Whether the worker process is currently running, the same as [`is_alive`](@ref)."
Base.isopen(w::ResidentWorker) = is_alive(w)
