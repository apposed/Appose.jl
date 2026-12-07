## Language-specific script generation, mirroring syntax.py in appose-python.
##
## Different scripting languages have different syntax for exporting
## variables, calling functions and accessing attributes. A ScriptSyntax
## lets a Service generate correct scripts for the worker's language.

"""
    ScriptSyntax

Strategy type for generating the scripts a [`Service`](@ref) sends to a worker.
Subtypes implement [`syntax_name`](@ref), [`get_var_script`](@ref),
[`put_var_script`](@ref), [`list_vars_script`](@ref), [`call_script`](@ref), [`get_attribute_script`](@ref)
[`get_attributes_script`](@ref), [`library_suffix`](@ref) and
[`import_library_script`](@ref).
"""
abstract type ScriptSyntax end

"The name of a script syntax, e.g. `\"python\"` or `\"groovy\"`."
function syntax_name end

"""
A script expression evaluating to a list of the names of the variables exported
by the worker (not including Appose's own internal ones). Throws `ArgumentError`
if the syntax cannot list them.
"""
function list_vars_script end

"""
    result_script(syntax, expression)

A script that evaluates `expression` and returns its value as the task's `result`, however
the worker treats values of that kind. The default returns the value as it is; the Python and
Julia workers would take a dictionary as the task's outputs, so their syntaxes wrap the value.
Applied to the scripts of [`get_var_script`](@ref), [`call_script`](@ref) and
[`get_attribute_script`](@ref) where their results are read.
"""
result_script(::ScriptSyntax, expr) = expr

"""
    lookup_script(syntax, name, fetch=true)

A script that looks up the exported variable or dotted path `name` (such as
`"counter.total"`) in the worker's exports (the names [`list_vars_script`](@ref) lists,
not builtins or other names a script could see), and reports what it found through the task's outputs:
the value as `result` (or `true` if `fetch` is false, so that the value is not sent back),
or `_appose_missing => true` if the variable, or an attribute along the path, does not
exist. Any other error, such as one raised by a property getter that does exist, fails the
task. The names are passed as string literals, not code. Used by `get`, `haskey`, `get!`
and `getindex` on a service; a syntax defines the three-argument method, and without it
they throw `ArgumentError`.
"""
lookup_script(syn::ScriptSyntax, name) = lookup_script(syn, name, true)
lookup_script(syn::ScriptSyntax, name, fetch::Bool) =
    throw(ArgumentError("Looking up variables is not supported for $(syntax_name(syn)) workers"))

# The components of a dotted path such as "counter.total".
_path(name) = String.(split(name, '.'))

"A script expression retrieving the value of an exported variable."
function get_var_script end

"""
A script that assigns the task input `value_var_name` to the variable `name`
and exports it with `task.export` for use by later tasks.
"""
function put_var_script end

"A script expression calling `function` with arguments held in the task inputs `arg_var_names`."
function call_script end

"A script expression retrieving one attribute (field or method) of an object."
function get_attribute_script end

"A script expression listing the attribute names of an object."
function get_attributes_script end

"The file suffix of library source files in the worker's language, e.g. `\".py\"`."
function library_suffix end

"""
A script that registers library code with the worker: `name` is the module name,
`files` maps relative POSIX paths to source code, `origin` is where the library
lives on the service side, and `package` says whether it is a directory of files
rather than a single module.
"""
function import_library_script end

"Script syntax for Python workers. Used by [`python`](@ref) services."
struct PythonSyntax <: ScriptSyntax end

"Script syntax for Groovy workers. Used by [`groovy`](@ref) services."
struct GroovySyntax <: ScriptSyntax end

syntax_name(::PythonSyntax) = "python"
get_var_script(::PythonSyntax, name) = String(name)
# The final dict literal keeps a value that is itself a dict whole, since the Python worker
# takes a final dict as the task's outputs.
result_script(::PythonSyntax, expr) = "{'result': $expr}"
# An AttributeError says the attribute is missing only if it is about this attribute of this
# object (Python 3.10+ sets name and obj), and dir() does not list the attribute. Python
# fills in name and obj from the outer lookup when a getter raises a bare AttributeError, so
# the dir() check is what tells a failing property from a missing one. Anything else, such
# as an error inside a property getter, propagates.
function lookup_script(::PythonSyntax, name, fetch::Bool)
    root, attrs = Iterators.peel(_path(name))
    return """
        _appose_x = $_PY_EXPORTS
        _appose_found = $(_quote(root)) in _appose_x
        if _appose_found:
            _appose_v = _appose_x[$(_quote(root))]
        for _appose_a in [$(join(_quote.(attrs), ", "))]:
            if not _appose_found:
                break
            try:
                _appose_v = getattr(_appose_v, _appose_a)
            except AttributeError as _appose_e:
                _appose_n = getattr(_appose_e, 'name', None)
                if _appose_n is not None and (_appose_n != _appose_a or _appose_e.obj is not _appose_v):
                    raise
                if _appose_a in dir(_appose_v):
                    raise
                _appose_found = False
        if _appose_found:
            task.outputs['result'] = $(fetch ? "_appose_v" : "True")
        else:
            task.outputs['_appose_missing'] = True
        """
end
put_var_script(::PythonSyntax, name, value_var_name) =
    "$name = $value_var_name\ntask.export($name=$name)"
# The worker's exports: `exports` in appose-python up to 0.12, `_exports` after. Chosen by
# hasattr, since an empty dict is falsy.
const _PY_EXPORTS = "(task._worker.exports if hasattr(task._worker, 'exports') else task._worker._exports)"

# list() snapshots the exports in one C-level copy (atomic under the GIL, and done under the
# dict's lock in free-threaded builds), so a task exporting concurrently cannot change the
# mapping while the comprehension filters it.
list_vars_script(::PythonSyntax) =
    "[k for k in list($_PY_EXPORTS) if not k.startswith('_appose_')]"
call_script(::PythonSyntax, fn, arg_var_names) = "$fn($(join(arg_var_names, ", ")))"
get_attribute_script(::PythonSyntax, obj, attr) = "$obj.$attr"
get_attributes_script(::PythonSyntax, obj) = "dir($obj)"

syntax_name(::GroovySyntax) = "groovy"
get_var_script(::GroovySyntax, name) = String(name)
# Untested: written against Groovy's Binding and MissingPropertyException APIs. The binding
# also holds the task's inputs and `task` itself, so unlike the Python and Julia lookups this
# one is not limited to exported variables.
function lookup_script(::GroovySyntax, name, fetch::Bool)
    root, attrs = Iterators.peel(_path(name))
    return """
        def _apposeFound = binding.hasVariable($(_quote(root)))
        def _apposeV = _apposeFound ? binding.getVariable($(_quote(root))) : null
        for (_apposeA in [$(join(_quote.(attrs), ", "))]) {
            if (!_apposeFound) break
            try {
                _apposeV = _apposeV."\${_apposeA}"
            } catch (groovy.lang.MissingPropertyException e) {
                if (e.property != _apposeA || (_apposeV != null && e.type != _apposeV.getClass())) throw e
                _apposeFound = false
            }
        }
        if (_apposeFound) task.outputs['result'] = $(fetch ? "_apposeV" : "true")
        else task.outputs['_appose_missing'] = true
        null
        """
end
put_var_script(::GroovySyntax, name, value_var_name) =
    "$name = $value_var_name\ntask.export([$name: $name])"
list_vars_script(::GroovySyntax) =
    throw(ArgumentError("Listing variables is not supported for Groovy workers"))
call_script(::GroovySyntax, fn, arg_var_names) = "$fn($(join(arg_var_names, ", ")))"
get_attribute_script(::GroovySyntax, obj, attr) =
    "try { $obj.$attr } catch (groovy.lang.MissingPropertyException e) { $obj.&$attr }"
get_attributes_script(::GroovySyntax, obj) =
    "($obj.metaClass.methods*.name + $obj.metaClass.properties*.name).unique()"

library_suffix(::PythonSyntax) = ".py"
library_suffix(::GroovySyntax) = ".groovy"

# A single-quoted string literal valid in both Python and Groovy (where it does
# not interpolate), keeping non-ASCII text as it is.
function _quote(s::AbstractString)
    io = IOBuffer()
    print(io, '\'')
    for c in s
        if c == '\\'; print(io, "\\\\")
        elseif c == '\''; print(io, "\\'")
        elseif c == '\n'; print(io, "\\n")
        elseif c == '\r'; print(io, "\\r")
        elseif c == '\t'; print(io, "\\t")
        elseif iscntrl(c); print(io, "\\x", string(UInt32(c), base=16, pad=2))
        else print(io, c)
        end
    end
    print(io, '\'')
    return String(take!(io))
end

function import_library_script(::PythonSyntax, name, files, origin, package)
    entries = join(("$(_quote(k)): $(_quote(v))" for (k, v) in files), ", ")
    return "from appose.library import register as _appose_register\n" *
           "_appose_register($(_quote(name)), {$entries}, $(_quote(origin)), $(package ? "True" : "False"))\n"
end

function import_library_script(::GroovySyntax, name, files, origin, package)
    entries = isempty(files) ? ":" : join(("$(_quote(k)): $(_quote(v))" for (k, v) in files), ", ")
    return "org.apposed.appose.GroovyLibraries.register($(_quote(name)), [$entries], " *
           "$(_quote(origin)), $package)\n"
end

"Script syntax for Julia workers. Used by [`julia_worker`](@ref) services."
struct JuliaSyntax <: ScriptSyntax end

syntax_name(::JuliaSyntax) = "julia"
# A Julia worker takes a final Dict as the task's outputs, so a value that is a Dict is
# returned under "result", which keeps it whole.
result_script(::JuliaSyntax, expr) = "Dict(\"result\" => $expr)"
# A failed getproperty says the property is missing only if hasproperty agrees; otherwise
# the error came from computing a property that exists, and propagates.
function lookup_script(::JuliaSyntax, name, fetch::Bool)
    root, attrs = Iterators.peel(_path(name))
    syms = join(("Symbol($(repr(a)))" for a in attrs), ", ")
    return """
        let w = task.worker
            found, v = lock(w.lock) do
                haskey(w.exports, $(repr(root))) ? (true, w.exports[$(repr(root))]) : (false, nothing)
            end
            for a in Symbol[$syms]
                found || break
                try
                    v = getproperty(v, a)
                catch
                    hasproperty(v, a) && rethrow()
                    found = false
                end
            end
            found ? (task.outputs["result"] = $(fetch ? "v" : "true")) : (task.outputs["_appose_missing"] = true)
            nothing
        end
        """
end

get_var_script(::JuliaSyntax, name) = String(name)
put_var_script(::JuliaSyntax, name, value_var_name) =
    "$name = $value_var_name\ntask.export($name=$name)"
list_vars_script(::JuliaSyntax) =
    "lock(task.worker.lock) do\n" *
    "    String[k for k in keys(task.worker.exports) if !startswith(k, \"_appose_\")]\n" *
    "end"
call_script(::JuliaSyntax, fn, arg_var_names) = "$fn($(join(arg_var_names, ", ")))"
get_attribute_script(::JuliaSyntax, obj, attr) = "$obj.$attr"
get_attributes_script(::JuliaSyntax, obj) = "String[string(n) for n in propertynames($obj)]"
library_suffix(::JuliaSyntax) = ".jl"
import_library_script(::JuliaSyntax, name, files, origin, package) =
    throw(ArgumentError("Libraries are not supported for Julia workers"))

const SYNTAXES = ScriptSyntax[PythonSyntax(), GroovySyntax(), JuliaSyntax()]

"""
    script_syntax(name) -> Union{ScriptSyntax, Nothing}

Look up a script syntax by name; `nothing` if there is none.
"""
function script_syntax(name::AbstractString)::Union{ScriptSyntax, Nothing}
    for s in SYNTAXES
        syntax_name(s) == name && return s
    end
    return nothing
end

## Service configuration

"""
    syntax!(svc, syntax)

Set the [`ScriptSyntax`](@ref) (or its name, e.g. `"python"`) the service uses
to generate scripts for [`get_var`](@ref), [`put_var`](@ref), [`call`](@ref)
and [`proxy`](@ref). Returns `svc`.
"""
function syntax!(svc::Service, syntax::ScriptSyntax)
    svc.syntax = syntax
    return svc
end
function syntax!(svc::Service, name::AbstractString)
    s = script_syntax(name)
    s === nothing && throw(ArgumentError("Unknown script syntax: $name"))
    return syntax!(svc, s)
end

## Script-level conveniences built on tasks

function _require_syntax(svc::Service)
    svc.syntax === nothing && throw(ArgumentError("No script syntax configured for this service"))
    return svc.syntax
end

"""
    get_var(svc, name)

Retrieve the value of a variable from the worker's global scope. The variable
must have been exported with `task.export`, or set with [`put_var`](@ref).
"""
function get_var(svc::Service, name::AbstractString)
    syn = _require_syntax(svc)
    return result(wait_for(task(svc, result_script(syn, get_var_script(syn, name)))))
end

"""
    put_var(svc, name, value)

Set a variable in the worker's global scope, and export it for use by
later tasks.
"""
function put_var(svc::Service, name::AbstractString, value)
    syn = _require_syntax(svc)
    wait_for(task(svc, put_var_script(syn, name, "_value"); inputs=Dict("_value" => value)))
    return nothing
end

## Dictionary interface to the worker's exported variables

"""
    svc[name]
    svc[name] = value
    haskey(svc, name)
    get(svc, name, default)
    get!(svc, name, default)
    keys(svc), length(svc), iterate(svc)

A service is an `AbstractDict{String, Any}` over the variables exported by the
worker: those set with [`put_var`](@ref) or `svc[name] = value`, or exported by
tasks with `task.export`. Reading and writing are [`get_var`](@ref) and
[`put_var`](@ref). Each operation is a task, so it takes a round trip to the
worker, and iterating fetches every value.

`svc[name]` throws a `KeyError` if the worker has no such variable. `name` may be a
dotted path such as `"counter.total"`: `get`, `haskey`, `get!` and `svc[name]` treat it as
missing only when the variable, or an attribute along the path, does not exist. An error
raised while computing a value that does exist, such as from a property getter, is
rethrown as a [`TaskException`](@ref), as are crashes and cancelations. Listing the
variables needs a syntax that supports it (Python and Julia do, Groovy does not), and a
name is only listed if it was exported rather than just assigned in a script. There is no
`delete!`.
"""
function Base.getindex(svc::Service, name::AbstractString)
    found, v = _lookup(svc, name)
    found || throw(KeyError(name))
    return v
end
Base.setindex!(svc::Service, value, name::AbstractString) = (put_var(svc, name, value); svc)

# (found, value) for the variable or dotted path `name`; see lookup_script. With
# fetch=false the value is not sent back, and is `true` when found.
function _lookup(svc::Service, name::AbstractString; fetch::Bool=true)
    syn = _require_syntax(svc)
    t = wait_for(task(svc, lookup_script(syn, name, fetch)))
    get(t.outputs, "_appose_missing", false) === true && return (false, nothing)
    return (true, result(t))
end

function Base.get(svc::Service, name::AbstractString, default)
    found, v = _lookup(svc, name)
    return found ? v : default
end
function Base.get(f::Base.Callable, svc::Service, name::AbstractString)
    found, v = _lookup(svc, name)
    return found ? v : f()
end
# Does not send the value back, though a property at the end of a dotted path is still
# computed, so that a failing getter propagates as it does from get.
Base.haskey(svc::Service, name::AbstractString) = first(_lookup(svc, name; fetch=false))
function Base.get!(svc::Service, name::AbstractString, default)
    found, v = _lookup(svc, name)
    found && return v
    svc[name] = default
    return default
end
function Base.get!(f::Base.Callable, svc::Service, name::AbstractString)
    found, v = _lookup(svc, name)
    found && return v
    return svc[name] = f()
end

function Base.keys(svc::Service)
    syn = _require_syntax(svc)
    names = result(wait_for(task(svc, list_vars_script(syn))))
    return sort!(String[string(n) for n in names])
end
Base.length(svc::Service) = length(keys(svc))
Base.isempty(svc::Service) = isempty(keys(svc))

function Base.iterate(svc::Service, state=(keys(svc), 1))
    names, i = state
    i > length(names) && return nothing
    return (names[i] => get_var(svc, names[i]), (names, i + 1))
end

"""
    call(svc, function, args...)

Call a function in the worker with the given arguments, and return its
result. The function must be in the worker's global scope.
"""
function call(svc::Service, fn::AbstractString, args...)
    syn = _require_syntax(svc)
    inputs = Dict{String, Any}()
    names = String[]
    for (i, arg) in enumerate(args)
        name = "arg$(i - 1)"
        inputs[name] = arg
        push!(names, name)
    end
    return result(wait_for(task(svc, result_script(syn, call_script(syn, fn, names)); inputs)))
end

## Libraries

"""
    import_library!(svc, name; path=nothing, source=nothing) -> svc

Register library code with the worker, so that tasks can import it by `name`
with the worker language's usual import (`import name` in Python).

Give the library either as a `path`, or directly as `source`, but not both:

- `path`: a single source file (a module), or a directory of source files
  (a package, with subdirectories as subpackages);
- `source`: a string of source code (a module), or a `Dict` mapping relative
  POSIX paths such as `"__init__.py"` and `"sub/mod.py"` to source code (a
  package).

The source is read now and sent to the worker, so later changes on disk are not
seen unless the library is registered again. Registering changed source evicts
the previously imported module and its state; registering unchanged source does
nothing. Registration alone imports nothing: the first task to import the library
does. A module stays imported in the worker, so its module-level state, such as a
loaded model, persists across tasks without `task.export`.

Before the service starts, registration happens during worker startup, before the
[`init!`](@ref) script runs. Afterwards it runs as a task, and this function waits
for it. Needs a [`ScriptSyntax`](@ref) on the service, and a worker that supports
libraries, such as appose-python 0.13.
"""
function import_library!(svc::Service, name::AbstractString;
                         path::Union{AbstractString, Nothing}=nothing,
                         source::Union{AbstractString, AbstractDict, Nothing}=nothing)
    occursin(r"^[A-Za-z_][A-Za-z0-9_]*$", name) ||
        throw(ArgumentError("Invalid library name: $name"))
    syn = _require_syntax(svc)
    (path === nothing) == (source === nothing) &&
        throw(ArgumentError("Exactly one of path or source must be given"))
    suffix = library_suffix(syn)
    if source !== nothing
        origin = "<appose>/$name"
        if source isa AbstractString
            files = Dict(name * suffix => String(source))
            origin *= suffix
            package = false
        else
            files = Dict{String, String}(String(k) => String(v) for (k, v) in source)
            package = true
        end
    else
        full = abspath(path)
        if isfile(full)
            files = Dict(basename(full) => read(full, String))
            package = false
        elseif isdir(full)
            files = Dict{String, String}()
            for (root, _, names) in walkdir(full)
                for n in names
                    endswith(n, suffix) || continue
                    f = joinpath(root, n)
                    "__pycache__" in splitpath(f) && continue
                    files[replace(relpath(f, full), '\\' => '/')] = read(f, String)
                end
            end
            package = true
        else
            throw(ArgumentError("No such file or directory: $full"))
        end
        origin = replace(full, '\\' => '/')
    end
    # Sort for a stable script, so that re-registering unchanged source is a no-op.
    sorted = Pair{String, String}[k => files[k] for k in sort!(collect(keys(files)))]
    script = import_library_script(syn, name, sorted, origin, package)
    if svc.process === nothing
        push!(svc.libraries, script)
    else
        wait_for(task(svc, script))
    end
    return svc
end
