## Making an Appose.Task behave like a Base.Task, and the @appose macro.

## The Base.Task interface

"""
    schedule(t::Appose.Task)

Start the task, as [`start!`](@ref) does, and return it.
"""
Base.schedule(t::Task) = start!(t)

"""
    wait(t::Appose.Task)

Wait for the task to finish, starting it first if it has not started, as
[`wait_for`](@ref) does. Throws a [`TaskException`](@ref) if it fails, is canceled
or crashes. Returns `nothing`.
"""
Base.wait(t::Task) = (wait_for(t); nothing)

"""
    fetch(t::Appose.Task)

Wait for the task, and return its [`result`](@ref). Throws a
[`TaskException`](@ref) if it fails, is canceled or crashes.
"""
Base.fetch(t::Task) = result(wait_for(t))

"True once the task has finished, whether or not it succeeded."
Base.istaskdone(t::Task) = is_finished(t.status)

"True once the task has been started."
Base.istaskstarted(t::Task) = t.status != INITIAL

"True if the task failed, was canceled, or crashed."
Base.istaskfailed(t::Task) = is_error(t.status)

## @appose

const _INPUT_PREFIX = "_appose_in"

# Replace each `$x` in an expression with a variable name, collecting the
# name => expression pairs.
function _extract_inputs!(inputs::Vector{Pair{String, Any}}, ex)
    if ex isa Expr && ex.head === :$ && length(ex.args) == 1
        name = _INPUT_PREFIX * string(length(inputs) + 1)
        push!(inputs, name => ex.args[1])
        return Symbol(name)
    elseif ex isa Expr
        return Expr(ex.head, Any[_extract_inputs!(inputs, a) for a in ex.args]...)
    end
    return ex
end

# A node of a parsed expression as source text. A bare string or character is a literal in
# the source, so it needs its quotes, which `string` would drop; a symbol is a variable.
_source(a::Union{AbstractString, AbstractChar}) = repr(a)
_source(a) = string(a)

# The script and inputs (name => expression) a macro argument stands for.
function _appose_script(ex)
    inputs = Pair{String, Any}[]
    if ex isa AbstractString
        return String(ex), inputs
    elseif ex isa Expr && ex.head === :string
        # "x + $y": the interpolated values are passed as inputs, not pasted in.
        parts = String[]
        for a in ex.args
            if a isa AbstractString
                push!(parts, a)
            else
                name = _INPUT_PREFIX * string(length(inputs) + 1)
                push!(inputs, name => a)
                push!(parts, name)
            end
        end
        return join(parts), inputs
    end
    # Julia code, for a Julia worker.
    code = _extract_inputs!(inputs, ex)
    code isa Expr && Base.remove_linenums!(code)
    if code isa Expr && code.head === :block
        script = join((_source(a) for a in code.args), "\n")
    else
        script = _source(code)
    end
    return script, inputs
end

"""
    @appose worker expr
    @appose worker "script"
    @appose expr

Run `expr` on a worker as an [`Appose.Task`](@ref), start it, and return it, in
the way `Threads.@spawn` returns a `Base.Task`. Use [`fetch`](@ref) to wait for
its result, or [`wait`](@ref), [`istaskdone`](@ref) and [`cancel!`](@ref) as you
would with a `Base.Task`. `worker` is a [`Service`](@ref) or a
[`ResidentWorker`](@ref); leave it out to use the one set by [`with_worker`](@ref).

Values from the calling code are passed to the worker as task inputs, not pasted
into the script, by interpolating them with `\$`:

```julia
svc = julia_worker()
n = 10
t = @appose svc begin
    sum(1:\$n)
end
fetch(t)    # 55
```

With a string, the script is in the worker's own language, so it works with any
worker; interpolated values are inputs here too:

```julia
fetch(@appose pyservice "x + \$n * 2")   # a Python worker
```

With anything else, `expr` is Julia code, sent as source text, so it is only for
a Julia worker such as [`julia_worker`](@ref). It runs there, not here: it sees
the worker's globals, not the caller's variables, except where interpolated
with `\$`.
"""
macro appose(worker, ex)
    return _appose_expansion(esc(worker), ex)
end

# `@appose expr` runs on the current worker; see with_worker.
macro appose(ex)
    return _appose_expansion(:($(Appose.current_worker)()), ex)
end

# `worker` is an expression already escaped, or one that needs no escaping.
function _appose_expansion(worker, ex)
    script, inputs = _appose_script(ex)
    pairs = [:($name => $(esc(v))) for (name, v) in inputs]
    return :($start!($task($worker, $script; inputs=Dict{String, Any}($(pairs...)))))
end

## The current worker

# The worker in use for the current dynamic scope; see with_worker.
const CURRENT_WORKER = ScopedValue{Any}(nothing)

"""
    current_worker()

The worker set by the innermost enclosing [`with_worker`](@ref). Throws if there
is none.
"""
function current_worker()
    w = CURRENT_WORKER[]
    w === nothing && throw(ArgumentError(
        "No current worker: use `with_worker(worker) do ... end`, or name the worker explicitly"))
    return w
end

"""
    with_worker(f, worker)

Call `f()` with `worker` as the current worker, for the string macros such as
`python"..."` and for [`@appose`](@ref) without a worker. The setting is
scoped, not global: it holds for the dynamic extent of the call and for tasks
spawned inside it, and does not leak elsewhere or into other threads.
`f` may take no argument, or one, which is `worker`, so
`with_worker(julia_worker()) do w ... end` works.

```julia
with_worker(svc) do
    t = python"x * 2"    # no worker named
end
```
"""
function with_worker(f, worker)
    body = hasmethod(f, Tuple{}) ? f : () -> f(worker)
    return with(body, CURRENT_WORKER => worker)
end

## String macros for foreign code

# The index of the last character of the Julia identifier starting at `j`, or nothing if
# none starts there. Follows Julia's identifier rules, so Unicode names such as `α` work;
# as in Julia's own parser, a `!` followed by `=` is not part of the name, so `\$x!=0`
# compares `x` with 0.
function _identifier_end(str::AbstractString, j)
    Base.is_id_start_char(str[j]) || return nothing
    k = j
    while true
        n = nextind(str, k)
        n > lastindex(str) && return k
        c = str[n]
        Base.is_id_char(c) || return k
        c == '!' && nextind(str, n) <= lastindex(str) && str[nextind(str, n)] == '=' && return k
        k = n
    end
end

# Split a string macro's raw text into a script and its inputs. `\$name` and
# `\$(expr)` become inputs, so the values are passed, not pasted into the code;
# `\$\$` is a literal `\$`.
function _interpolate(str::AbstractString)
    script = IOBuffer()
    inputs = Pair{String, Any}[]
    i = firstindex(str)
    while i <= lastindex(str)
        c = str[i]
        if c != '$'
            print(script, c)
            i = nextind(str, i)
            continue
        end
        j = nextind(str, i)
        j > lastindex(str) && throw(ArgumentError("Dangling \$ at the end of the script; write \$\$ for a literal \$"))
        if str[j] == '$'
            print(script, '$')
            i = nextind(str, j)
        elseif str[j] == '('
            ex, next = Meta.parse(str, j; greedy=false)
            name = _INPUT_PREFIX * string(length(inputs) + 1)
            push!(inputs, name => ex)
            print(script, name)
            i = next
        else
            k = _identifier_end(str, j)
            k === nothing && throw(ArgumentError(
                "Expected a name or (expression) after \$ at position $i; write \$\$ for a literal \$"))
            name = _INPUT_PREFIX * string(length(inputs) + 1)
            push!(inputs, name => Symbol(str[j:k]))
            print(script, name)
            i = nextind(str, k)
        end
    end
    return String(take!(script)), inputs
end

function _foreign(lang::AbstractString, str, flags)
    script, inputs = _interpolate(str)
    worker = isempty(flags) ? :($(Appose.current_worker)()) : esc(Symbol(flags))
    pairs = [:($name => $(esc(v))) for (name, v) in inputs]
    return :($(Appose._foreign_task)($worker, $lang, $script, Dict{String, Any}($(pairs...))))
end

function _foreign_task(worker, lang::AbstractString, script::AbstractString, inputs)
    svc = worker isa ResidentWorker ? service(worker) : worker
    syn = svc isa Service ? svc.syntax : nothing
    syn !== nothing && syntax_name(syn) != lang && throw(ArgumentError(
        "A $lang script was given to a worker whose language is $(syntax_name(syn))"))
    return start!(task(worker, script; inputs))
end

"""
    python"script"
    python"script"worker
    groovy"script"
    groovy"script"worker
    julia"script"
    julia"script"worker

Run a script written in another language on a worker, and return the started
[`Appose.Task`](@ref); [`fetch`](@ref) it for the result. A worker whose language
differs is refused.

The worker is named by the suffix, which is the name of a variable in the
calling code, as in `python"x + 1"svc`. Without a suffix, it is the current
worker set by [`with_worker`](@ref), so no global state is involved.

`\$name` and `\$(expression)` pass the value of Julia code from the caller to the
worker as a task input; use `\$\$` for a literal `\$`. The `\$` is replaced by the name
of a variable holding the value, so use it where the script expects an expression: inside
a quoted string of the script it leaves that name, not the value.

```julia
svc = Appose.python(env)
n = 3
fetch(python"sum(range(\$n))"svc)      # 3

with_worker(svc) do
    fetch(python"import math; math.sqrt(\$(n + 1))")    # 2.0
end
```
"""
macro python_str(str, flags="")
    return _foreign("python", str, flags)
end

@doc (@doc var"@python_str") var"@groovy_str"
macro groovy_str(str, flags="")
    return _foreign("groovy", str, flags)
end

@doc (@doc var"@python_str") var"@julia_str"
macro julia_str(str, flags="")
    return _foreign("julia", str, flags)
end
