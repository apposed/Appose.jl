## Detection of environment configuration file formats, mirroring scheme.py
## in appose-python.

"""
    Scheme

A configuration file format that describes an environment: `pixi.toml`,
`pyproject.toml`, `environment.yml` or `requirements.txt`.
"""
abstract type Scheme end

struct PixiTomlScheme <: Scheme end
struct PyProjectTomlScheme <: Scheme end
struct EnvironmentYmlScheme <: Scheme end
struct RequirementsTxtScheme <: Scheme end

"The file name of a scheme, e.g. `\"pixi.toml\"`."
scheme_name(::PixiTomlScheme) = "pixi.toml"
scheme_name(::PyProjectTomlScheme) = "pyproject.toml"
scheme_name(::EnvironmentYmlScheme) = "environment.yml"
scheme_name(::RequirementsTxtScheme) = "requirements.txt"

# More specific schemes are checked before less specific ones.
scheme_priority(::PyProjectTomlScheme) = 100.0
scheme_priority(::PixiTomlScheme) = 50.0
scheme_priority(::EnvironmentYmlScheme) = 20.0
scheme_priority(::RequirementsTxtScheme) = 0.0

const SCHEMES = sort(Scheme[PixiTomlScheme(), EnvironmentYmlScheme(),
                            PyProjectTomlScheme(), RequirementsTxtScheme()];
                     by=scheme_priority, rev=true)

function _toml_name(content::AbstractString, section::Union{String, Nothing}=nothing)
    in_section = section === nothing
    for line in split(content, '\n')
        trimmed = strip(line)
        if section !== nothing
            if trimmed == section
                in_section = true
                continue
            elseif startswith(trimmed, "[") && !startswith(trimmed, "[project")
                in_section = false
            end
        end
        if in_section && startswith(trimmed, "name") && occursin('=', trimmed)
            value = strip(split(trimmed, '='; limit=2)[2])
            value = replace(value, r"^[\"']|[\"']$" => "")
            isempty(value) || return String(value)
        end
    end
    return nothing
end

"The environment name declared in the configuration `content`, or `nothing`."
scheme_env_name(::PixiTomlScheme, content) = isempty(content) ? nothing : _toml_name(content)
scheme_env_name(::PyProjectTomlScheme, content) = isempty(content) ? nothing : _toml_name(content, "[project]")
function scheme_env_name(::EnvironmentYmlScheme, content)
    for line in split(content, '\n')
        trimmed = strip(line)
        if startswith(trimmed, "name:")
            value = strip(replace(trimmed[6:end], '"' => ""))
            isempty(value) || return String(value)
        end
    end
    return nothing
end
scheme_env_name(::RequirementsTxtScheme, content) = nothing

"Whether `content` looks like it is written in the given scheme."
function scheme_supports(::PixiTomlScheme, content)
    t = strip(content)
    isempty(t) && return false
    occursin(r"\[.*\]"s, t) || return false
    return occursin("[dependencies]", t) || occursin("[pypi-dependencies]", t)
end
function scheme_supports(::PyProjectTomlScheme, content)
    t = strip(content)
    isempty(t) && return false
    occursin(r"\[.*\]"s, t) || return false
    occursin("[project]", t) || return false
    return occursin("[tool.pixi.", t) || occursin("[project.dependencies]", t) ||
           occursin(r"\[project\].*dependencies\s*="s, t)
end
function scheme_supports(::EnvironmentYmlScheme, content)
    t = strip(content)
    isempty(t) && return false
    return startswith(t, "name:") || startswith(t, "channels:") || startswith(t, "dependencies:") ||
           occursin(r"^[a-z_]+:\s*.*"s, t)
end
function scheme_supports(::RequirementsTxtScheme, content)
    t = strip(content)
    isempty(t) && return false
    return occursin(r"^[a-zA-Z0-9_-]+(==|>=|<=|~=|!=)?"s, t)
end

"""
    scheme_from_content(content) -> Scheme

Infer the scheme of configuration `content`. Throws `ArgumentError` if none matches.
"""
function scheme_from_content(content::AbstractString)::Scheme
    for s in SCHEMES
        scheme_supports(s, content) && return s
    end
    throw(ArgumentError("Cannot infer scheme from content. Please specify explicitly with scheme!"))
end

"""
    scheme_from_name(name) -> Scheme

Look up a scheme by file name, e.g. `\"pixi.toml\"`. Throws `ArgumentError` if unknown.
"""
function scheme_from_name(name::AbstractString)::Scheme
    for s in SCHEMES
        scheme_name(s) == name && return s
    end
    throw(ArgumentError("Unknown scheme: $name"))
end
