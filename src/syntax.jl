## Language-specific script generation, mirroring syntax.py in appose-python.
##
## Different scripting languages have different syntax for exporting
## variables, calling functions and accessing attributes. A ScriptSyntax
## lets a Service generate correct scripts for the worker's language.

"""
    ScriptSyntax

Strategy type for generating the scripts a [`Service`](@ref) sends to a worker.
Subtypes implement [`syntax_name`](@ref), [`get_var_script`](@ref),
[`put_var_script`](@ref), [`call_script`](@ref), [`get_attribute_script`](@ref)
and [`get_attributes_script`](@ref).
"""
abstract type ScriptSyntax end

"The name of a script syntax, e.g. `\"python\"` or `\"groovy\"`."
function syntax_name end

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

"Script syntax for Python workers. Used by [`python`](@ref) services."
struct PythonSyntax <: ScriptSyntax end

"Script syntax for Groovy workers. Used by [`groovy`](@ref) services."
struct GroovySyntax <: ScriptSyntax end

syntax_name(::PythonSyntax) = "python"
get_var_script(::PythonSyntax, name) = String(name)
put_var_script(::PythonSyntax, name, value_var_name) =
    "$name = $value_var_name\ntask.export($name=$name)"
call_script(::PythonSyntax, fn, arg_var_names) = "$fn($(join(arg_var_names, ", ")))"
get_attribute_script(::PythonSyntax, obj, attr) = "$obj.$attr"
get_attributes_script(::PythonSyntax, obj) = "dir($obj)"

syntax_name(::GroovySyntax) = "groovy"
get_var_script(::GroovySyntax, name) = String(name)
put_var_script(::GroovySyntax, name, value_var_name) =
    "$name = $value_var_name\ntask.export([$name: $name])"
call_script(::GroovySyntax, fn, arg_var_names) = "$fn($(join(arg_var_names, ", ")))"
get_attribute_script(::GroovySyntax, obj, attr) =
    "try { $obj.$attr } catch (groovy.lang.MissingPropertyException e) { $obj.&$attr }"
get_attributes_script(::GroovySyntax, obj) =
    "($obj.metaClass.methods*.name + $obj.metaClass.properties*.name).unique()"

const SYNTAXES = ScriptSyntax[PythonSyntax(), GroovySyntax()]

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
    return result(wait_for(task(svc, get_var_script(syn, name))))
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
    return result(wait_for(task(svc, call_script(syn, fn, names); inputs)))
end
