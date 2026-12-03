## A worker that runs Julia scripts, mirroring python_worker.py in appose-python.
##
## A Service on the other end sends EXECUTE requests as JSON lines on stdin; this
## worker runs each script and answers on stdout. Start one with `julia_worker()`.
## The worker runs `run_worker()`.

mutable struct Worker
    out::IO # the real stdout, reserved for the protocol
    send_lock::ReentrantLock
    lock::ReentrantLock # guards tasks, exports, calls and counters
    exports::Dict{String, Any} # objects that persist across tasks
    tasks::Dict{String, Any}
    calls::Dict{String, Channel{Any}} # calls awaiting a REPLY from the service
    main_queue::Channel{Any}
    running::Bool
    auto_count::Int
end

Worker(out::IO) = Worker(out, ReentrantLock(), ReentrantLock(), Dict{String, Any}(),
                         Dict{String, Any}(), Dict{String, Channel{Any}}(),
                         Channel{Any}(Inf), true, 0)

"""
A task running in a Julia worker, seen from its script as `task`:
`task.outputs`, `task.update(message, current, maximum)`, `task.cancel()`,
`task.cancel_requested`, `task.fail(message)` and `task.export(name=value, ...)`.
"""
mutable struct WorkerTask
    worker::Worker
    uuid::String
    script::String
    inputs::Dict{String, Any}
    outputs::Dict{String, Any}
    cancel_requested::Bool
    finished::Bool
    jltask::Union{Base.Task, Nothing}
end

function Base.getproperty(t::WorkerTask, name::Symbol)
    name === :update && return (message=nothing, current=nothing, maximum=nothing; info=nothing) ->
        _update(t, message, current, maximum, info)
    name === :cancel && return () -> _cancel(t)
    name === :fail && return (error=nothing) -> _fail(t, error)
    name === :export && return (; vars...) -> _export_vars(t, vars)
    return getfield(t, name)
end

Base.propertynames(::WorkerTask, private::Bool=false) =
    (:outputs, :inputs, :cancel_requested, :update, :cancel, :fail, :export)

## Sending

function _send(w::Worker, response::AbstractDict)
    encoded = JSON.json(encode(response, obj -> _export_object!(w, obj)))
    lock(w.send_lock) do
        write(w.out, encoded, '\n')
        flush(w.out)
    end
    return nothing
end

# Objects JSON cannot represent stay in the worker, for the service to reach
# through a proxy.
function _export_object!(w::Worker, obj)
    lock(w.lock) do
        var_name = "_appose_auto_$(w.auto_count)"
        w.auto_count += 1
        w.exports[var_name] = obj
        return Dict{String, Any}("appose_type" => "worker_object", "var_name" => var_name)
    end
end

const _TERMINAL = ("COMPLETION", "CANCELATION", "FAILURE")

function _respond(t::WorkerTask, rtype::AbstractString, args=nothing)
    already_terminated = t.finished
    rtype in _TERMINAL && (t.finished = true)
    response = Dict{String, Any}()
    args === nothing || merge!(response, args)
    response["task"] = t.uuid
    response["responseType"] = rtype
    try
        _send(t.worker, response)
    catch e
        # Encoding can fail on values JSON cannot write. Tell the service, unless
        # that was already a terminal response, to avoid looping.
        already_terminated && return nothing
        _fail(t, sprint(showerror, e, catch_backtrace()))
    end
    return nothing
end

function _update(t::WorkerTask, message, current, maximum, info)
    args = Dict{String, Any}("info" => info)
    message === nothing || (args["message"] = string(message))
    current === nothing || (args["current"] = Int(current))
    maximum === nothing || (args["maximum"] = Int(maximum))
    _respond(t, "UPDATE", args)
end

function _cancel(t::WorkerTask)
    t.cancel_requested = true
    _respond(t, "CANCELATION")
end

_fail(t::WorkerTask, error) =
    _respond(t, "FAILURE", error === nothing ? nothing : Dict{String, Any}("error" => string(error)))

function _export_vars(t::WorkerTask, vars)
    w = t.worker
    lock(w.lock) do
        for (k, v) in vars
            w.exports[string(k)] = v
        end
    end
    return nothing
end

## Running scripts

# Bind a name as a global in the module a script runs in.
_bind!(m::Module, name::AbstractString, value) =
    Core.eval(m, Expr(:(=), Symbol(name), QuoteNode(value)))

# Is `ex` a statement whose value is not meant as the script's result?
_is_statement(ex) = ex isa Expr && (
    ex.head in (:function, :struct, :abstract, :primitive, :import, :using, :export, :const,
                :global, :local, :module, :macro, :for, :while) ||
    endswith(string(ex.head), "=") && ex.head != :(==))

# Give top-level code the REPL's "soft scope", so that a loop at the top level of a
# script can assign to a global defined earlier in the script, as users expect.
# (Julia's own scripts use hard scope, where that is an error.) Same as the REPL's.
function _softscope(ex)
    ex isa Expr || return ex
    h = ex.head
    if h === :toplevel
        return Expr(h, Any[_softscope(a) for a in ex.args]...)
    elseif h in (:meta, :import, :using, :export, :module, :error, :incomplete, :thunk)
        return ex
    elseif h === :global && all(a -> a isa Symbol, ex.args)
        return ex
    end
    return Expr(:block, Expr(:softscope, true), ex)
end

# Run a script in `m`, and return the value of its last expression. As in the
# Python worker, an assignment or definition ending the script has no result.
function _eval_script(m::Module, script::AbstractString)
    top = Meta.parseall(script)
    exprs = [e for e in top.args if !(e isa LineNumberNode)]
    result = nothing
    for (i, ex) in enumerate(exprs)
        value = Core.eval(m, _softscope(ex))
        i == length(exprs) && !_is_statement(ex) && (result = value)
    end
    return result
end

function _run(t::WorkerTask)
    w = t.worker
    try
        m = Module(:ApposeTask)
        Core.eval(m, :(import Appose: ApposeArray, NDArray, SharedMemory, array, bytes, dispose!))
        _bind!(m, "task", t)
        lock(w.lock) do
            for (k, v) in w.exports
                _bind!(m, k, v)
            end
        end
        for (k, v) in t.inputs
            _bind!(m, k, v)
        end
        _respond(t, "LAUNCH")
        result = Base.invokelatest(_eval_script, m, t.script)
        # A service is an AbstractDict, but is returned as an object reference, not
        # spread into outputs.
        if result isa AbstractDict && !(result isa AbstractService)
            for (k, v) in result
                t.outputs[string(k)] = v
            end
        elseif result !== nothing
            t.outputs["result"] = result
        end
        t.finished || _respond(t, "COMPLETION", Dict{String, Any}("outputs" => t.outputs))
    catch e
        t.finished || _fail(t, sprint(showerror, e, catch_backtrace()))
    finally
        lock(w.lock) do
            delete!(w.tasks, t.uuid)
        end
    end
    return nothing
end

## Calls into the service

# A stand-in, in the worker, for an object the service exported. Reading an
# attribute, or calling it, runs in the service and waits for the answer.
struct ServiceProxy
    _worker::Worker
    _var::String
end

Base.getproperty(p::ServiceProxy, name::Symbol) =
    _invoke(getfield(p, :_worker), getfield(p, :_var), "get"; name=String(name))
(p::ServiceProxy)(args...) =
    _invoke(getfield(p, :_worker), getfield(p, :_var), "call"; args=Any[args...])
Base.propertynames(p::ServiceProxy, private::Bool=false) =
    Symbol.(_invoke(getfield(p, :_worker), getfield(p, :_var), "dir"))
Base.show(io::IO, p::ServiceProxy) = print(io, "ServiceProxy(", repr(getfield(p, :_var)), ")")

# Passing a proxy back to the service gives the original object again.
encode(p::ServiceProxy, exporter=nothing) =
    Dict{String, Any}("appose_type" => "service_object", "var_name" => getfield(p, :_var))

function _invoke(w::Worker, var::String, op::String; name=nothing, args=nothing)
    call_id = string(UUIDs.uuid4())
    pending = Channel{Any}(1)
    lock(w.lock) do
        w.running || error("Service connection closed")
        w.calls[call_id] = pending
    end
    request = Dict{String, Any}("responseType" => "CALL", "call" => call_id, "var" => var, "op" => op)
    name === nothing || (request["name"] = name)
    args === nothing || (request["args"] = args)
    try
        _send(w, request)
    catch
        lock(w.lock) do
            delete!(w.calls, call_id)
        end
        rethrow()
    end
    reply = take!(pending)
    haskey(reply, "error") && error(reply["error"])
    return get(reply, "result", nothing)
end

# What a decoding context can resolve: the worker receives references to the
# service's objects as proxies, and to its own objects as the objects.
_resolves_service_objects(::Worker) = true
_resolves_worker_objects(::Worker) = true
_service_object(w::Worker, var_name) = ServiceProxy(w, var_name)
_worker_object(w::Worker, var_name) = lock(w.lock) do
    haskey(w.exports, var_name) || error("No such worker object: $var_name")
    w.exports[var_name]
end

## Requests from the service

function _handle_request(w::Worker, request::AbstractDict)
    rtype = get(request, "requestType", nothing)
    uuid = get(request, "task", nothing)
    if rtype == "EXECUTE"
        inputs = decode(get(request, "inputs", nothing) === nothing ? Dict{String, Any}() : request["inputs"], w)
        t = WorkerTask(w, uuid, string(get(request, "script", "")), inputs,
                       Dict{String, Any}(), false, false, nothing)
        lock(w.lock) do
            w.tasks[uuid] = t
        end
        if get(request, "queue", nothing) == "main"
            put!(w.main_queue, t)
        else
            t.jltask = Threads.@spawn _run(t)
        end
    elseif rtype == "REPLY"
        call_id = get(request, "call", nothing)
        pending = lock(w.lock) do
            pop!(w.calls, call_id, nothing)
        end
        if pending === nothing
            println(stderr, "No such call: $call_id")
        else
            # Decode, so that objects in the result arrive as proxies.
            put!(pending, decode(request, w))
        end
    elseif rtype == "CANCEL"
        t = lock(w.lock) do
            get(w.tasks, uuid, nothing)
        end
        t === nothing ? println(stderr, "No such task: $uuid") : (t.cancel_requested = true)
    else
        println(stderr, "Invalid request type: $rtype")
    end
    return nothing
end

function _receive(w::Worker, line::AbstractString)
    request = nothing
    try
        request = JSON.parse(line; dicttype=Dict{String, Any})
        request isa AbstractDict || error("request is not a JSON object")
        # NB: Decoding happens inside, so a bad EXECUTE fails its task, below.
        _handle_request(w, request)
    catch e
        error_text = sprint(showerror, e, catch_backtrace())
        println(stderr, "Invalid request: $line\n$error_text")
        # The service is waiting for a task it asked for, or a reply it was owed.
        if request isa AbstractDict
            uuid = get(request, "task", nothing)
            if get(request, "requestType", nothing) == "EXECUTE" && uuid isa AbstractString
                try
                    _send(w, Dict{String, Any}("task" => uuid, "responseType" => "FAILURE",
                                               "error" => "Worker could not decode the task request:\n$error_text"))
                catch
                end
            end
        end
    end
    return nothing
end

function _receive_loop(w::Worker)
    try
        while !eof(stdin)
            line = strip(readline(stdin))
            isempty(line) && break
            _receive(w, line)
        end
    finally
        # The service has gone. Release anyone still awaiting a reply.
        lock(w.lock) do
            w.running = false
            for (id, pending) in w.calls
                put!(pending, Dict{String, Any}("error" => "Service connection closed"))
            end
            empty!(w.calls)
        end
        close(w.main_queue)
    end
end

## Start-up

# Export every public name a start-up script defined. Run via invokelatest, since
# the names were created by eval after this code was compiled.
function _export_public!(w::Worker, m::Module)
    for sym in names(m; all=true)
        s = String(sym)
        (startswith(s, "_") || startswith(s, "#") || sym in (:eval, :include, nameof(m))) && continue
        isdefined(m, sym) || continue
        value = getglobal(m, sym)
        value isa Module && continue
        lock(w.lock) do
            w.exports[s] = value
        end
    end
    return nothing
end

function _run_startup_script(w::Worker, env_var::AbstractString, label::AbstractString)
    path = get(ENV, env_var, nothing)
    (path === nothing || !isfile(path)) && return
    try
        m = Module(:ApposeInit)
        Core.eval(m, :(import Appose: ApposeArray, NDArray, SharedMemory, array, bytes, dispose!))
        _eval_script(m, read(path, String))
        Base.invokelatest(_export_public!, w, m)
        rm(path; force=true)
    catch e
        println(stderr, "[WARNING] $label script failed: ", sprint(showerror, e))
    end
end

"""
    Appose.run_worker()

Run this process as an Appose worker: read requests from stdin, run each task's
Julia script, and answer on stdout, until stdin closes. [`julia_worker`](@ref)
starts a process that does this. Anything a script prints goes to stderr, since
stdout carries the protocol.

A script runs in a fresh module, with its inputs, the objects exported by earlier
tasks, and `task` (see `Appose.WorkerTask`) as globals. The value of its last
expression becomes the task's `result` output, or its outputs if that is a
`Dict`; an assignment or definition at the end gives no result. Values JSON cannot
represent stay in the worker, and the service gets a [`proxy`](@ref) of them.
Objects that the service exports arrive as callable proxies.
"""
function run_worker()
    out = stdout
    redirect_stdout(stderr) # scripts that print must not corrupt the protocol
    w = Worker(out)
    # Identify this worker to the service, before any slow start-up script.
    _send(w, Dict{String, Any}("responseType" => "HELLO", "implementation" => "appose-julia",
                               "version" => "$APPOSE_VERSION.0"))
    _run_startup_script(w, "APPOSE_LIBRARY_SCRIPT", "Library")
    _run_startup_script(w, "APPOSE_INIT_SCRIPT", "Init")

    # Read requests on an interactive thread when there is one, so that a task busy
    # in a loop on the default threads cannot keep a cancelation from arriving.
    reader = Threads.nthreads(:interactive) > 0 ? Threads.@spawn(:interactive, _receive_loop(w)) :
                                                  Threads.@spawn(_receive_loop(w))
    # Tasks with queue="main" run here, on the main thread, one at a time.
    for t in w.main_queue
        _run(t)
    end
    wait(reader)
    # Let tasks still running finish before exiting.
    pending = lock(w.lock) do
        Base.Task[t.jltask for t in values(w.tasks) if t.jltask !== nothing]
    end
    for jt in pending
        try
            wait(jt)
        catch
        end
    end
    return nothing
end

"""
    julia_worker(; project=Base.active_project(), julia=nothing, threads="auto", env=Dict()) -> Service

A [`Service`](@ref) whose worker is a Julia process running [`Appose.run_worker`](@ref),
with the [`JuliaSyntax`](@ref Appose.JuliaSyntax) for [`get_var`](@ref),
[`put_var`](@ref), [`call`](@ref) and [`proxy`](@ref). The worker needs Appose.jl
in its `project`, which is the active project by default. The worker also gets an interactive thread for reading requests, and the default
number of `threads` for tasks, so that a task busy in a loop does not stop it hearing
a cancelation.

```julia
svc = julia_worker()
wait_for(task(svc, "sum(1:10)")) |> result   # 55
close(svc)
```
"""
function julia_worker(; project::Union{AbstractString, Nothing}=Base.active_project(),
                      julia::Union{AbstractString, Nothing}=nothing,
                      threads::Union{AbstractString, Integer}="auto",
                      env::AbstractDict=Dict{String, Union{String, Nothing}}())
    exe = julia === nothing ? joinpath(Sys.BINDIR, Base.julia_exename()) : String(julia)
    return syntax!(Service(pwd(), String[exe; _julia_args(project, threads)]; env), "julia")
end

# The command line, after the executable, that starts a Julia worker.
function _julia_args(project, threads)
    # One interactive thread besides the `threads` default ones, for reading requests.
    args = String["--threads=$threads,1"]
    project === nothing || push!(args, "--project=$project")
    push!(args, "-e", "using Appose; Appose.run_worker()")
    return args
end

"""
    julia_worker(env::Environment; project=Base.active_project(), threads="auto") -> Service

A Julia worker that runs the `julia` found in the [`Environment`](@ref) `env`, as
[`python`](@ref) does for Python, rather than the Julia running now. Julia is a
package in the usual channels, so an environment can provide it, which also pins its
version:

```julia
b = Appose.pixi()
Appose.conda!(b, "julia")           # from conda-forge, which builds Julia mostly from source
env = Appose.build(b)
svc = julia_worker(env)
```

or from `julia-forge` on [prefix.dev](https://prefix.dev/channels/julia-forge),
which repackages the official Julia binaries, for Linux, macOS and Windows:

```julia
Appose.channels!(b, "julia-forge")
```

Whichever Julia runs the worker, Appose.jl must be loadable in its `project`, the
active project by default. A project resolved by a different Julia version may need
instantiating first.
"""
function julia_worker(env::Environment;
                      project::Union{AbstractString, Nothing}=Base.active_project(),
                      threads::Union{AbstractString, Integer}="auto")
    exes = ["julia", "julia.exe", "bin/julia", "bin/julia.exe"]
    return syntax!(service(env, exes, _julia_args(project, threads)...), "julia")
end
