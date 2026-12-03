## Tasks and services, mirroring service.py in appose-python.

"""
    Appose.Task(service, script; inputs=Dict(), queue=nothing)

An Appose *task* is an asynchronous operation performed by its associated
Appose *service*. It is analogous to a `Future`.

Create tasks with [`task`](@ref), then optionally [`listen!`](@ref) for
events, [`start!`](@ref) it, and [`wait_for`](@ref) its completion.
Results are in `task.outputs` (see also [`result`](@ref)).
`Task` is not exported, since it collides with `Base.Task`.
"""
mutable struct Task
    uuid::String
    service::Union{AbstractService, Nothing}
    script::String
    inputs::Dict{String, Any}
    queue::Union{String, Nothing}
    outputs::Dict{String, Any}
    status::TaskStatus
    error::Union{String, Nothing}
    listeners::Vector{Function}
    cv::Threads.Condition
end

function Task(service::Union{AbstractService, Nothing}, script::AbstractString;
              inputs::AbstractDict = Dict{String, Any}(),
              queue::Union{AbstractString, Nothing} = nothing,
              uuid::AbstractString = replace(string(uuid4()), "-" => ""))
    return Task(String(uuid), service, String(script),
                Dict{String, Any}(string(k) => v for (k, v) in inputs),
                queue === nothing ? nothing : String(queue),
                Dict{String, Any}(), INITIAL, nothing, Function[], Threads.Condition())
end

Base.show(io::IO, t::Task) =
    print(io, "Appose.Task(uuid=\"", t.uuid, "\", status=", t.status, ", error=", repr(t.error), ")")

"""
    Appose.Service(cwd, args; env=Dict())

An Appose *service* provides access to a linked Appose *worker* running in
a different process. Using the service, programs create Appose *tasks* that
run asynchronously in the worker process, which notifies the service of
updates via communication over pipes (stdin and stdout).

`args` is the command line launching the worker, run in directory `cwd`.
`env` maps extra environment variables for the worker; a value of `nothing`
unsets the variable. A worker that identifies itself with a `HELLO` response
must implement the same major.minor Appose version as [`APPOSE_VERSION`](@ref),
or it is killed and its tasks crash; with `require_hello=true`, a worker that
never identifies itself is rejected too. Set `APPOSE_SKIP_VERSION_CHECK=1` to
skip these checks. Most programs get a service from an
[`Environment`](@ref) rather than constructing one directly.

A service still running when Julia exits is closed, and killed if its worker
has not exited within `Appose.exit_timeout[]` seconds.
"""
mutable struct Service <: AbstractService
    cwd::String
    env_vars::Dict{String, Union{String, Nothing}}
    args::Vector{String}
    service_id::Int
    tasks::Dict{String, Task}
    tasks_lock::ReentrantLock
    process::Union{Base.Process, Nothing}
    stdin::Union{IO, Nothing}
    stdin_lock::ReentrantLock
    threads::Vector{Base.Task}
    debug_callback::Union{Function, Nothing}
    init_script::Union{String, Nothing}
    syntax::Any # a ScriptSyntax, or nothing
    worker_info::Union{Dict{String, Any}, Nothing}
    incompatibility::Union{String, Nothing}
    invalid_lines::Vector{String}
    error_lines::Vector{String}
    closing::Bool
    require_hello::Bool
    temp_files::Vector{String}
    exports::Dict{String, Any}
    exports_lock::ReentrantLock
    export_count::Int
    libraries::Vector{String}
end

const _service_count = Threads.Atomic{Int}(0)

"Seconds to wait at Julia exit for a worker to shut down gracefully before killing it."
const exit_timeout = Ref{Union{Float64, Nothing}}(5.0)

function Service(cwd::AbstractString, args::AbstractVector{<:AbstractString};
                 env::AbstractDict = Dict{String, Union{String, Nothing}}(),
                 require_hello::Bool = false)
    Service(String(cwd),
            Dict{String, Union{String, Nothing}}(string(k) => v === nothing ? nothing : string(v) for (k, v) in env),
            String.(args),
            Threads.atomic_add!(_service_count, 1),
            Dict{String, Task}(), ReentrantLock(),
            nothing, nothing, ReentrantLock(), Base.Task[],
            nothing, nothing, nothing, nothing, nothing,
            String[], String[], false, require_hello, String[],
            Dict{String, Any}(), ReentrantLock(), 0, String[])
end

function _register_task!(svc::Service, task::Task)
    lock(svc.tasks_lock) do
        svc.tasks[task.uuid] = task
    end
end

"Return the pending task with the given uuid, or `nothing`."
function lookup_task(svc::Service, uuid::AbstractString)::Union{Task, Nothing}
    lock(svc.tasks_lock) do
        get(svc.tasks, String(uuid), nothing)
    end
end

function _pop_task!(svc::Service, uuid::AbstractString)
    lock(svc.tasks_lock) do
        pop!(svc.tasks, String(uuid), nothing)
    end
end

Base.show(io::IO, svc::Service) =
    print(io, "Appose.Service(id=", svc.service_id, ", ",
          svc.process === nothing ? "not started" : (is_alive(svc) ? "running" : "exited"), ")")
# Without this, the REPL would display a service as a dictionary: listing and fetching every
# variable, and starting the worker to do so.
Base.show(io::IO, ::MIME"text/plain", svc::AbstractService) = show(io, svc)

## Debugging

"""
    debug!(svc, callback)

Register `callback(message::String)` to receive messages describing current
service and worker activity. Returns `svc`.
"""
function debug!(svc::Service, callback::Union{Function, Nothing})
    svc.debug_callback = callback
    return svc
end

function _debug(svc::Service, prefix::AbstractString, message::AbstractString)
    cb = svc.debug_callback
    cb === nothing && return
    try
        Base.invokelatest(cb, "[$prefix-$(svc.service_id)] $message")
    catch e
        println(stderr, "Appose: debug callback failed: ", e)
    end
    return
end
_debug_service(svc::Service, message) = _debug(svc, "SERVICE", message)
_debug_worker(svc::Service, message) = _debug(svc, "WORKER", message)

## Configuration

"""
    init!(svc, script)

Register a script for the worker to execute when it first starts up, before
processing any tasks. Useful for early initialization, such as importing
libraries that would otherwise hang a worker whose input stream is open
(`init!(svc, "import numpy")` avoids a hang on Windows).
Requires a worker that supports the `APPOSE_INIT_SCRIPT` environment
variable. Returns `svc`.
"""
function init!(svc::Service, script::AbstractString)
    svc.process === nothing || error("Service already started")
    svc.init_script = String(script)
    return svc
end

"""
    env!(svc; vars...)
    env!(svc, vars::AbstractDict)

Set environment variables to pass to the worker process. A value of
`nothing` unsets the variable in the worker. Returns `svc`.
"""
function env!(svc::Service, vars::AbstractDict)
    for (k, v) in vars
        svc.env_vars[string(k)] = v === nothing ? nothing : string(v)
    end
    return svc
end
env!(svc::Service; vars...) = env!(svc, Dict(vars))

## Process management

function _write_startup_script(svc::Service, script::Union{String, Nothing}, prefix::AbstractString, var::AbstractString)
    (script === nothing || isempty(script)) && return
    path, io = mktemp(; cleanup=false)
    try
        write(io, script)
    finally
        close(io)
    end
    push!(svc.temp_files, path)
    svc.env_vars[var] = path
    return
end

function _launch_env(svc::Service)::Dict{String, String}
    env = Dict{String, String}(ENV)
    for (k, v) in svc.env_vars
        v === nothing ? delete!(env, k) : (env[k] = v)
    end
    return env
end

# Registry of started services, for shutting them down at exit.
const _live_services = Service[]
const _live_services_lock = ReentrantLock()
const _atexit_registered = Ref(false)

function _shutdown_services()
    svcs = lock(_live_services_lock) do
        copy(_live_services)
    end
    for svc in svcs
        try
            is_alive(svc) && close(svc; timeout=exit_timeout[])
        catch
        end
    end
end

"""
    start!(svc::Service) -> Service

Explicitly launch the worker process. This happens automatically when the
first task is created, but starting early lets the worker get going
asynchronously, and lets you register a [`debug!`](@ref) callback first so
no early events are missed.
"""
function start!(svc::Service)
    svc.process === nothing || return svc
    # The worker registers libraries first, so that the init script can use them.
    _write_startup_script(svc, join(svc.libraries), "appose-libraries-", "APPOSE_LIBRARY_SCRIPT")
    _write_startup_script(svc, svc.init_script, "appose-init-", "APPOSE_INIT_SCRIPT")

    cmd = setenv(Cmd(svc.args), _launch_env(svc); dir=svc.cwd)
    to_worker = Pipe()
    from_worker = Pipe()
    err_worker = Pipe()
    svc.process = run(pipeline(cmd, stdin=to_worker, stdout=from_worker, stderr=err_worker); wait=false)
    # Close this process's copies of the worker's ends of the pipes.
    close(to_worker.out)
    close(from_worker.in)
    close(err_worker.in)
    svc.stdin = to_worker.in

    lock(_live_services_lock) do
        push!(_live_services, svc)
        if !_atexit_registered[]
            _atexit_registered[] = true
            atexit(_shutdown_services)
        end
    end

    stdout_task = Threads.@spawn _stdout_loop(svc, from_worker.out)
    stderr_task = Threads.@spawn _stderr_loop(svc, err_worker.out)
    monitor_task = Threads.@spawn _monitor_loop(svc, stdout_task, stderr_task)
    for t in (stdout_task, stderr_task, monitor_task)
        errormonitor(t)
        push!(svc.threads, t)
    end
    return svc
end

"""
    open(svc::Service) -> Service
    open(f, svc::Service; timeout=nothing)

Launch the worker process, as [`start!`](@ref) does, and return `svc`. With a
function, call `f(svc)`, then [`close`](@ref) the service, even if `f` throws, and
return `f`'s result:

```julia
open(julia_worker()) do svc
    fetch(task(svc, "5 + 6"))
end
```

`timeout` is passed to `close`, so that the worker is killed if it has not exited
by then. Without a `timeout`, the worker is left to finish its pending tasks and
exit by itself.
"""
Base.open(svc::Service) = start!(svc)
function Base.open(f::Function, svc::Service; timeout::Union{Real, Nothing}=nothing)
    start!(svc)
    try
        return f(svc)
    finally
        close(svc; timeout)
    end
end

"""
    isopen(svc::Service) -> Bool

Whether the worker process is running, the same as [`is_alive`](@ref).
It is `false` for a service not yet opened.
"""
Base.isopen(svc::Service) = is_alive(svc)

_require_process(svc::Service) =
    svc.process === nothing && error("Service has not been started")

"""
    is_alive(svc) -> Bool

Whether the worker process is running.
"""
is_alive(svc::Service) = svc.process !== nothing && process_running(svc.process)

"""
    returncode(svc) -> Union{Int, Nothing}

The worker's exit code, or `nothing` if it is not started or still running.
"""
function returncode(svc::Service)
    p = svc.process
    (p === nothing || process_running(p)) && return nothing
    return p.exitcode
end

"Information the worker reported about itself in its `HELLO` response, if any."
worker_info(svc::Service) = svc.worker_info

"Lines the worker wrote to stdout that were not valid Appose responses."
invalid_lines(svc::Service) = svc.invalid_lines

"Lines the worker wrote to stderr over the lifetime of the service."
error_lines(svc::Service) = svc.error_lines

"""
    close(svc::Service; timeout=nothing)

Close the worker's input stream so it shuts down: the worker finishes
pending tasks, then exits. The stream closes only once tasks already started
have finished, and no new task can start meanwhile.

Without a `timeout`, this only begins the shutdown and returns `nothing`
immediately. With one, waits up to that many seconds for the worker to exit,
kills it ([`kill!`](@ref)) if it has not, and returns the exit code.
A timeout of zero kills the worker at once.
"""
function Base.close(svc::Service; timeout::Union{Real, Nothing}=nothing)
    _require_process(svc)
    svc.closing = true
    _close_if_idle(svc)
    timeout === nothing && return nothing
    try
        timeout <= 0 && throw(TimeoutError("zero timeout"))
        return wait_for(svc, timeout)
    catch e
        e isa TimeoutError || rethrow()
        kill!(svc)
    end
    wait(svc.process)
    _join_threads(svc, 5.0)
    return svc.process.exitcode
end

function _close_if_idle(svc::Service)
    svc.closing || return
    pending = lock(svc.tasks_lock) do
        any(t -> t.status in (QUEUED, RUNNING), values(svc.tasks))
    end
    pending && return
    lock(svc.stdin_lock) do
        io = svc.stdin
        if io !== nothing && isopen(io)
            close(io)
        end
    end
    return
end

# Kill a process and all its descendants. E.g. `pixi run` launches the actual
# worker as its child.
function _kill_tree(p::Base.Process)
    process_running(p) || return
    pid = getpid(p)
    if Sys.iswindows()
        try
            run(pipeline(`taskkill /F /T /PID $pid`; stdout=devnull, stderr=devnull); wait=true)
        catch
            kill(p)
        end
    else
        function descendants(pid)
            kids = try
                parse.(Int, split(read(pipeline(ignorestatus(`pgrep -P $pid`); stderr=devnull), String)))
            catch
                Int[]
            end
            return vcat(kids, (descendants(k) for k in kids)...)
        end
        for k in reverse(descendants(pid))
            try
                run(pipeline(ignorestatus(`kill -KILL $k`); stdout=devnull, stderr=devnull))
            catch
            end
        end
        kill(p, Base.SIGKILL)
    end
    return
end

"""
    kill!(svc::Service)

Force the worker process, and everything it launched, to shut down.
Pending tasks are interrupted and report `CRASHED`. To shut down gently,
letting pending tasks finish, use [`close`](@ref Base.close(::Appose.Service)).
"""
function kill!(svc::Service)
    _require_process(svc)
    _kill_tree(svc.process)
    return nothing
end

"""
    wait_for(svc::Service) -> Int
    wait_for(svc::Service, timeout::Real) -> Int

Wait for the worker process to terminate and all its output to be reported.
Returns its exit code. Throws [`Appose.TimeoutError`](@ref TimeoutError)
after `timeout` seconds, if one is given.
"""
wait_for(svc::Service) = _wait_for(svc, nothing)
wait_for(svc::Service, timeout::Real) = _wait_for(svc, timeout)

function _wait_for(svc::Service, timeout::Union{Real, Nothing})
    _require_process(svc)
    p = svc.process
    if timeout === nothing
        wait(p)
    else
        deadline = time() + timeout
        while process_running(p)
            time() >= deadline && throw(TimeoutError("worker did not exit within $timeout seconds"))
            sleep(0.01)
        end
    end
    _join_threads(svc, timeout === nothing ? nothing : max(0.0, deadline - time()))
    return p.exitcode
end

function _join_threads(svc::Service, timeout::Union{Real, Nothing})
    deadline = timeout === nothing ? nothing : time() + timeout
    for t in svc.threads
        while !istaskdone(t)
            deadline !== nothing && time() >= deadline && return false
            sleep(0.005)
        end
    end
    return true
end

## Version compatibility

"""
    Appose.APPOSE_VERSION

The major.minor version of the Appose protocol this package implements.
A worker that reports its version in a `HELLO` response must implement the
same major.minor version. (Workers only identify themselves from
appose-python 0.13, so older, released workers are accepted without a check.)
"""
const APPOSE_VERSION = "0.13"

# The "major.minor" of a version string, e.g. "0.13" for "0.13.2", "0.13.0.dev0"
# or "0.13.1-SNAPSHOT"; nothing if unparseable.
function _minor(version::AbstractString)::Union{String, Nothing}
    m = match(r"^(\d+)\.(\d+)", version)
    return m === nothing ? nothing : "$(m[1]).$(m[2])"
end

function _handle_hello(svc::Service, hello::Dict{String, Any})
    svc.worker_info = hello
    worker_version = string(get(hello, "version", nothing))
    _minor(worker_version) == APPOSE_VERSION && return
    implementation = get(hello, "implementation", "worker")
    _reject_worker(svc, "$implementation $worker_version is incompatible with " *
                        "Appose.jl, which implements Appose $APPOSE_VERSION: " *
                        "the worker must also implement Appose $APPOSE_VERSION.x.")
end

# Shut down an incompatible worker, crashing its tasks with the reason.
function _reject_worker(svc::Service, reason::AbstractString)
    if !isempty(get(ENV, "APPOSE_SKIP_VERSION_CHECK", ""))
        _debug_service(svc, "<ignoring incompatible worker> $reason")
        return
    end
    svc.incompatibility = "$reason Set APPOSE_SKIP_VERSION_CHECK=1 to skip this check."
    _debug_service(svc, "<incompatible worker> $(svc.incompatibility)")
    _kill_tree(svc.process)
    return
end

## Worker I/O

function _send(svc::Service, request::AbstractDict)
    encoded = JSON.json(encode(request, obj -> _export!(svc, obj)))
    lock(svc.stdin_lock) do
        io = svc.stdin
        (io === nothing || !isopen(io)) && error("Service input stream is closed")
        try
            write(io, encoded, '\n')
            flush(io)
        catch e
            e isa Base.IOError || rethrow()
            error("Service input stream is closed: the worker process is not running")
        end
    end
    _debug_service(svc, encoded)
    return
end

function _stdout_loop(svc::Service, io::IO)
    while !eof(io)
        line = try
            readline(io)
        catch e
            _debug_service(svc, "<worker stdout read failed: $e>")
            break
        end
        isempty(strip(line)) && continue
        try
            _handle_response(svc, line)
        catch e
            _debug_service(svc, "<INVALID> $line")
            push!(svc.invalid_lines, rstrip(line, ['\n', '\r']))
        end
    end
    _debug_service(svc, "<worker stdout closed>")
    return
end

function _stderr_loop(svc::Service, io::IO)
    while !eof(io)
        line = try
            readline(io)
        catch e
            _debug_service(svc, "<worker stderr read failed: $e>")
            break
        end
        _debug_worker(svc, line)
        push!(svc.error_lines, line)
    end
    _debug_service(svc, "<worker stderr closed>")
    return
end

## Calls from the worker into exported objects

# Export a value JSON cannot represent, so that the worker can reach it
# remotely: the worker receives a reference and calls back with CALL.
function _export!(svc::Service, obj)
    lock(svc.exports_lock) do
        var_name = "_appose_service_$(svc.export_count)"
        svc.export_count += 1
        svc.exports[var_name] = obj
        return Dict{String, Any}("appose_type" => "service_object", "var_name" => var_name)
    end
end

_resolves_service_objects(::Service) = true
_resolves_worker_objects(svc::Service) = svc.syntax !== nothing
_service_object(svc::Service, var_name) = _exported(svc, var_name)
_worker_object(svc::Service, var_name) = proxy(svc, var_name)

function _exported(svc::Service, var_name::AbstractString)
    lock(svc.exports_lock) do
        haskey(svc.exports, var_name) || error("No such exported object: $var_name")
        return svc.exports[var_name]
    end
end

function _get_attribute(obj, name::AbstractString)
    obj isa AbstractDict && haskey(obj, name) && return obj[name]
    return getproperty(obj, Symbol(name))
end
# A service is an AbstractDict over its worker's variables, but a reference to one exposes
# its own properties, without contacting that worker.
_get_attribute(obj::AbstractService, name::AbstractString) = getproperty(obj, Symbol(name))

_attribute_names(obj::AbstractDict) = String[string(k) for k in keys(obj)]
_attribute_names(obj) = String[string(n) for n in propertynames(obj)]
_attribute_names(obj::AbstractService) = String[string(n) for n in propertynames(obj)]

# Perform an operation the worker requested on an exported object, and send
# the outcome back to the worker as a REPLY.
function _handle_call(svc::Service, request::AbstractDict)
    reply = Dict{String, Any}("requestType" => string(REPLY), "call" => get(request, "call", nothing))
    try
        obj = _exported(svc, request["var"])
        op = get(request, "op", nothing)
        result = if op == "get"
            _get_attribute(obj, request["name"])
        elseif op == "call"
            args = decode(get(request, "args", Any[]), svc)
            Base.invokelatest(obj, args...)
        elseif op == "dir"
            _attribute_names(obj)
        else
            error("Invalid call operation: $op")
        end
        reply["result"] = result
        _send(svc, reply)
    catch e
        delete!(reply, "result")
        reply["error"] = sprint(showerror, e, catch_backtrace())
        try
            _send(svc, reply)
        catch e2
            # The worker is unreachable; there is nobody left to tell.
            _debug_service(svc, sprint(showerror, e2))
        end
    end
    return nothing
end

function _handle_response(svc::Service, line::AbstractString)
    response = JSON.parse(line; dicttype=Dict{String, Any})
    response isa AbstractDict || throw(ArgumentError("response is not a JSON object"))
    _debug_service(svc, line) # Echo the line to the debug listener.
    rtype = parse_response_type(get(response, "responseType", nothing))
    if rtype == HELLO
        _handle_hello(svc, response)
        return
    end
    if svc.worker_info === nothing && svc.incompatibility === nothing && svc.require_hello
        _reject_worker(svc, "Worker did not identify itself, so it probably predates " *
                            "Appose 0.13; this service requires Appose $APPOSE_VERSION.x.")
    end
    # Ignore anything further from a worker we have rejected.
    svc.incompatibility === nothing || return
    if rtype == CALL
        # The worker is calling into an exported object. Handle it on its own
        # task, so that this loop stays free to process other responses.
        errormonitor(Threads.@spawn _handle_call(svc, response))
        return
    end
    uuid = get(response, "task", nothing)
    if uuid === nothing
        _debug_service(svc, "Invalid service message: $line")
        return
    end
    task = lookup_task(svc, uuid)
    if task === nothing
        _debug_service(svc, "No such task: $uuid")
        return
    end
    handle_response!(task, response)
    return
end

function _monitor_loop(svc::Service, stdout_task, stderr_task)
    p = svc.process
    wait(p)
    # Let the readers drain the worker's output before reporting a crash.
    for t in (stdout_task, stderr_task)
        try
            wait(t)
        catch
        end
    end
    exit_code = p.exitcode
    exit_code == 0 || _debug_service(svc, "<worker process terminated with exit code $exit_code>")
    for f in svc.temp_files
        rm(f; force=true)
    end
    lock(_live_services_lock) do
        filter!(s -> s !== svc, _live_services)
    end
    pending = lock(svc.tasks_lock) do
        ts = collect(values(svc.tasks))
        empty!(svc.tasks)
        ts
    end
    isempty(pending) && return
    n = length(pending)
    _debug_service(svc, "<worker process terminated with $n pending task$(n == 1 ? "" : "s")>")
    nl = Sys.iswindows() ? "\r\n" : "\n"
    parts = String[]
    svc.incompatibility === nothing || append!(parts, [svc.incompatibility, ""])
    how = p.termsignal != 0 ? "was terminated by signal $(p.termsignal)" : "crashed with exit code $exit_code"
    push!(parts, "Worker $how.", "", "[stdout]")
    append!(parts, isempty(svc.invalid_lines) ? ["<none>"] : svc.invalid_lines)
    push!(parts, "", "[stderr]")
    append!(parts, isempty(svc.error_lines) ? ["<none>"] : svc.error_lines)
    error_text = join(parts, nl) * nl
    for t in pending
        crash!(t, error_text)
    end
    return
end

## Task operations

"""
    task(svc, script; queue=nothing, inputs=Dict(), name=value...) -> Appose.Task

Create a task that passes `script` to the worker for execution. Keyword
arguments are fed into the script as variables, so
`task(svc, "a + b"; a=2, b=3)` computes 5. Pass `queue="main"` to run the task
on the worker's main thread. The service is started if needed. Call
[`start!`](@ref) or [`wait_for`](@ref) to run it.

`queue` is the only keyword with a meaning of its own; all others are inputs. For
an input named `queue`, or whose name is not a valid Julia keyword, or to pass
inputs you already hold in a dictionary, give `inputs`, a dictionary of names
to values, which is merged in. Naming an input in both `inputs` and as a keyword
is an `ArgumentError`.
"""
function task(svc::Service, script::AbstractString;
              queue::Union{AbstractString, Nothing} = nothing,
              inputs::AbstractDict = Dict{String, Any}(),
              named_inputs...)
    all_inputs = Dict{String, Any}(string(k) => v for (k, v) in inputs)
    for (k, v) in named_inputs
        key = string(k)
        haskey(all_inputs, key) &&
            throw(ArgumentError("Input $key is given both in `inputs` and as a keyword"))
        all_inputs[key] = v
    end
    start!(svc)
    return Task(svc, script; inputs=all_inputs, queue)
end

function _request(t::Task, request_type::RequestType, args::AbstractDict)
    request = Dict{String, Any}("task" => t.uuid, "requestType" => string(request_type))
    merge!(request, args)
    _send(t.service, request)
end

function set_status!(t::Task, s::TaskStatus)
    lock(t.cv) do
        t.status = s
        if is_finished(s)
            notify(t.cv; all=true)
        end
    end
end

"""
    start!(t::Appose.Task) -> Appose.Task

Send the task to the worker for execution.
"""
function start!(t::Task)
    svc = t.service
    svc === nothing && error("Task has no service")
    lock(t.cv) do
        t.status == INITIAL || error("Task is not in the INITIAL state")
        svc.closing && error("Service is closing; no new task can start")
        t.status = QUEUED
    end
    if svc.incompatibility !== nothing
        crash!(t, svc.incompatibility)
        return t
    end
    # Note: A task joins the service's registry only once started, so that
    # tasks never started neither accumulate there nor crash with the worker.
    _register_task!(svc, t)
    try
        _request(t, EXECUTE, Dict{String, Any}("script" => t.script, "inputs" => t.inputs, "queue" => t.queue))
    catch
        # The request never reached the worker: leave the task as it was.
        _pop_task!(svc, t.uuid)
        lock(t.cv) do
            t.status = INITIAL
        end
        rethrow()
    end
    return t
end

"""
    listen!(t::Appose.Task, listener)

Register `listener(event::TaskEvent)` to be notified of task updates.
The task must not yet have started. Returns the task.
"""
function listen!(t::Task, listener::Function)
    lock(t.cv) do
        t.status == INITIAL ||
            error("In Appose.listen!: Attempting to add listener while Appose Task is not in INITIAL state")
        push!(t.listeners, listener)
    end
    return t
end

# Allows `listen!(t) do event ... end`.
listen!(listener::Function, t::Task) = listen!(t, listener)

function _raise_if_failed(t::Task)
    if t.status == FAILED
        throw(TaskException("Task failed: " * something(t.error, "Unknown error"), t))
    elseif t.status == CANCELED
        throw(TaskException("Task was canceled", t))
    elseif t.status == CRASHED
        throw(TaskException("Task crashed: " * something(t.error, "Worker process crashed"), t))
    end
    return
end

"""
    wait_for(t::Appose.Task) -> Appose.Task

Wait for the task to complete, starting it first if it has not started.
Returns the task. Throws a [`TaskException`](@ref) if it fails, is canceled
or crashes.
"""
function wait_for(t::Task)::Task
    lock(t.cv) do
        if t.status == INITIAL
            # Nothing else could ever start a task without a service, so do not wait for it.
            t.service === nothing && error("Task has no service")
            start!(t)
        end
        while !is_finished(t.status)
            wait(t.cv)
        end
    end
    _raise_if_failed(t)
    return t
end

"""
    result(t::Appose.Task)

The task's result: `outputs["result"]`, or `nothing`. For scripts ending in
an expression, this is the value of that expression.
"""
result(t::Task) = get(t.outputs, "result", nothing)

"""
    cancel!(t::Appose.Task)

Ask the worker to cancel the task. The task reports `CANCELED` once it has.
"""
function cancel!(t::Task)
    t.service === nothing && error("Task has no service")
    _request(t, CANCEL, Dict{String, Any}())
    return nothing
end

function _notify_listeners(t::Task, event::TaskEvent)
    for listener in t.listeners
        try
            Base.invokelatest(listener, event)
        catch e
            svc = t.service
            svc isa Service && _debug_service(svc, "<task listener failed: $e>")
        end
    end
end

_int_or_nothing(x) = x isa Integer ? Int(x) : (x isa Real && isinteger(x) ? Int(x) : nothing)

"""
    handle_response!(task, response)

Route one response from the worker to its task: update the task's state, and
notify its listeners with a [`TaskEvent`](@ref).
"""
function handle_response!(task::Task, response::AbstractDict)
    rtype = parse_response_type(get(response, "responseType", nothing))
    if rtype === nothing
        svc = task.service
        svc isa Service && _debug_service(svc, "Message type not specified or invalid")
        return
    end
    svc = task.service
    if rtype == LAUNCH
        set_status!(task, RUNNING)
    elseif rtype == UPDATE
        # No extra action needed.
    elseif rtype == COMPLETION
        svc isa Service && _pop_task!(svc, task.uuid)
        outputs = get(response, "outputs", nothing)
        decoded = nothing
        decode_error = nothing
        if outputs !== nothing
            try
                decoded = decode(outputs, svc isa Service ? svc : nothing)
            catch e
                decode_error = "Service could not decode the task's COMPLETION response:\n" *
                               sprint(showerror, e, catch_backtrace())
            end
        end
        if decode_error !== nothing
            rtype = FAILURE
            lock(task.cv) do
                task.error = decode_error
            end
            set_status!(task, FAILED)
        else
            if decoded !== nothing
                lock(task.cv) do
                    for (key, value) in decoded
                        task.outputs[String(key)] = value
                    end
                end
            end
            # Order matters: set_status! notifies waiters, so set all
            # task state other than the status first.
            set_status!(task, COMPLETE)
        end
    elseif rtype == CANCELATION
        svc isa Service && _pop_task!(svc, task.uuid)
        set_status!(task, CANCELED)
    elseif rtype == FAILURE
        svc isa Service && _pop_task!(svc, task.uuid)
        lock(task.cv) do
            err = get(response, "error", nothing)
            task.error = err === nothing ? nothing : String(err)
        end
        set_status!(task, FAILED)
    else
        svc isa Service && _debug_service(svc, "Invalid service message type: $rtype")
        return
    end
    info = get(response, "info", nothing)
    msg = get(response, "message", nothing)
    event = TaskEvent(task, rtype,
                      msg === nothing ? nothing : String(msg),
                      _int_or_nothing(get(response, "current", nothing)),
                      _int_or_nothing(get(response, "maximum", nothing)),
                      info isa AbstractDict ? Dict{String, Any}(info) : nothing)
    _notify_listeners(task, event)
    if is_finished(task.status)
        lock(task.cv) do
            notify(task.cv; all=true)
        end
        svc isa Service && _close_if_idle(svc)
    end
    return
end

"Mark a task as crashed with the given error, notifying listeners and waiters."
function crash!(t::Task, error_text::AbstractString)
    event = TaskEvent(t, CRASH)
    lock(t.cv) do
        t.error = String(error_text)
        t.status = CRASHED
    end
    _notify_listeners(t, event)
    lock(t.cv) do
        notify(t.cv; all=true)
    end
    return
end
