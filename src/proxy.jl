## Proxies for objects living in a worker process, mirroring util/proxy.py
## in appose-python.

"A proxy for an object in a worker process; create one with [`proxy`](@ref)."
struct WorkerProxy
    service::Service
    var::String
    queue::Union{String, Nothing}
end

"""
    proxy(svc, var; queue=nothing) -> WorkerProxy

A proxy for the object held in the worker's variable `var`. The variable must
have been exported (with `task.export` in the worker, or [`put_var`](@ref)),
since only exported variables are visible across tasks.

Members are reached with property syntax and run as tasks on the worker:

- `p.name(args...)` calls the method `name` with the given arguments;
- `fetch(p.name)` retrieves the value of the attribute `name`.

Pass `queue="main"` to run on the worker's main thread. Requires a
[`ScriptSyntax`](@ref) on the service.
"""
function proxy(svc::Service, var::AbstractString; queue::Union{AbstractString, Nothing}=nothing)
    _require_syntax(svc)
    return WorkerProxy(svc, String(var), queue === nothing ? nothing : String(queue))
end

"""
A member of a [`WorkerProxy`](@ref): call it with `member(args...)`, or
retrieve its value with `fetch(member)`.
"""
struct ProxyMember
    proxy::WorkerProxy
    name::String
end

Base.getproperty(p::WorkerProxy, name::Symbol) =
    name in fieldnames(WorkerProxy) ? getfield(p, name) : ProxyMember(p, String(name))

function (m::ProxyMember)(args...)
    p = getfield(m, :proxy)
    svc = p.service
    syn = _require_syntax(svc)
    inputs = Dict{String, Any}()
    names = String[]
    for (i, arg) in enumerate(args)
        name = "arg$(i - 1)"
        inputs[name] = arg
        push!(names, name)
    end
    script = result_script(syn, call_script(syn, get_attribute_script(syn, p.var, m.name), names))
    return result(wait_for(task(svc, script; inputs, queue=p.queue)))
end

function Base.fetch(m::ProxyMember)
    p = m.proxy
    syn = _require_syntax(p.service)
    script = result_script(syn, get_attribute_script(syn, p.var, m.name))
    return result(wait_for(task(p.service, script; queue=p.queue)))
end

"The names of the attributes of the proxied object."
function Base.propertynames(p::WorkerProxy, private::Bool=false)
    svc = getfield(p, :service)
    syn = _require_syntax(svc)
    script = get_attributes_script(syn, getfield(p, :var))
    names = result(wait_for(task(svc, script; queue=getfield(p, :queue))))
    return Symbol.(names)
end

Base.show(io::IO, p::WorkerProxy) = print(io, "WorkerProxy(", repr(p.var), ")")
Base.show(io::IO, m::ProxyMember) = print(io, "ProxyMember(", repr(m.proxy.var), ".", m.name, ")")
