## Protocol types shared by tasks and services.
## These mirror TaskStatus, RequestType, ResponseType, TaskEvent and
## TaskException in appose-python's service.py.

"""
    TaskStatus

The state of a task: `INITIAL`, `QUEUED`, `RUNNING`, or one of the finished
states `COMPLETE`, `CANCELED`, `FAILED` and `CRASHED`.
See [`is_finished`](@ref) and [`is_error`](@ref).
"""
@enum TaskStatus begin
    # Order / Int value is used for status priority sorting.
    INITIAL
    QUEUED
    RUNNING
    COMPLETE
    CANCELED
    FAILED
    CRASHED
end

"True iff the status is `CANCELED`, `FAILED`, or `CRASHED`."
is_error(s::TaskStatus)::Bool = s in (CANCELED, FAILED, CRASHED)

"True iff the status is `COMPLETE`, `CANCELED`, `FAILED`, or `CRASHED`."
is_finished(s::TaskStatus)::Bool = s == COMPLETE || is_error(s)

status_priority(s::TaskStatus)::Int = is_error(s) ? 4 : Int(s)

"""
    RequestType

The kinds of request a service sends to a worker: `EXECUTE` a script,
`CANCEL` a running task, or `REPLY` to a call made by the worker.
"""
@enum RequestType begin
    EXECUTE
    REPLY
    CANCEL
end

"""
    ResponseType

The kinds of response a worker sends to its service.
`HELLO` identifies the worker, `LAUNCH` confirms an `EXECUTE` request,
`UPDATE` reports progress, `CALL` is a call into the service,
and `COMPLETION`, `CANCELATION`, `FAILURE` and `CRASH` are terminal.
"""
@enum ResponseType begin
    HELLO
    LAUNCH
    UPDATE
    CALL
    COMPLETION
    CANCELATION
    FAILURE
    CRASH
end

"True iff the response type ends a task: `COMPLETION`, `CANCELATION`, `FAILURE` or `CRASH`."
is_terminal(r::ResponseType)::Bool = r in (COMPLETION, CANCELATION, FAILURE, CRASH)

"""
    parse_response_type(s) -> Union{ResponseType, Nothing}

Look up a `ResponseType` by its wire name (e.g. `"COMPLETION"`).
Returns `nothing` for unknown names.
"""
function parse_response_type(s)::Union{ResponseType, Nothing}
    s isa AbstractString || return nothing
    for r in instances(ResponseType)
        string(r) == s && return r
    end
    return nothing
end

"""
    AbstractService

A connection to a worker. It is an `AbstractDict{String, Any}` over the worker's
exported variables; see [`Service`](@ref).
"""
abstract type AbstractService <: AbstractDict{String, Any} end

# A service is a connection, not a collection: compare and hash it by identity,
# rather than by iterating over (and fetching) the worker's variables.
Base.:(==)(a::AbstractService, b::AbstractService) = a === b
Base.:(==)(a::AbstractService, b::AbstractDict) = a === b
Base.:(==)(a::AbstractDict, b::AbstractService) = a === b
Base.isequal(a::AbstractService, b::AbstractService) = a === b
Base.isequal(a::AbstractService, b::AbstractDict) = a === b
Base.isequal(a::AbstractDict, b::AbstractService) = a === b
Base.hash(svc::AbstractService, h::UInt) = Base.hash_uint(3h - objectid(svc))

"""
    TaskEvent

Passed to task listeners whenever the worker reports on a task.
Fields: `task`, `response_type`, and the optional `message`, `current`,
`maximum` and `info` carried by `UPDATE` responses.
"""
struct TaskEvent
    task::Any # an Appose.Task; defined later
    response_type::ResponseType
    message::Union{String, Nothing}
    current::Union{Int, Nothing}
    maximum::Union{Int, Nothing}
    info::Union{Dict{String, Any}, Nothing}
end

TaskEvent(task, response_type::ResponseType) =
    TaskEvent(task, response_type, nothing, nothing, nothing, nothing)

Base.show(io::IO, e::TaskEvent) = print(io, "[", e.response_type, "] ", e.task)

"""
    TaskException(msg, task)

Thrown by [`wait_for`](@ref) when a task fails, is canceled, or crashes.
"""
struct TaskException <: Exception
    msg::String
    task::Any
end

Base.showerror(io::IO, e::TaskException) = print(io, "TaskException: ", e.msg)

"Thrown when waiting on a service's worker process times out."
struct TimeoutError <: Exception
    msg::String
end

Base.showerror(io::IO, e::TimeoutError) = print(io, "Appose.TimeoutError: ", e.msg)
