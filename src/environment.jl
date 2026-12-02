## Environments, mirroring environment.py in appose-python.

"""
    Builder

Creates or wraps an [`Environment`](@ref). Concrete builders are
[`PixiBuilder`](@ref) and [`SimpleBuilder`](@ref).
"""
abstract type Builder end

"""
    BuildException(builder, msg)

Thrown when an environment cannot be built.
"""
struct BuildException <: Exception
    builder::Any
    msg::String
end

Base.showerror(io::IO, e::BuildException) = print(io, "BuildException: ", e.msg)

"""
    EnvStatus

The state of the environment targeted by a [`Builder`](@ref), as reported by
[`status`](@ref):

- `MISSING`: no environment exists at the target location.
- `INCOMPATIBLE`: an environment of a different type exists there; `build`
  fails, while `rebuild` replaces it.
- `EXTERNAL`: an environment exists, but was not built by Appose (no recorded
  build state). `build` uses it as is if the builder has nothing to build from.
- `STALE`: built by Appose, but its recorded state differs from the
  builder's current configuration. `build` updates it.
- `CURRENT`: built by Appose and matching the current configuration.
"""
@enum EnvStatus begin
    MISSING
    INCOMPATIBLE
    EXTERNAL
    STALE
    CURRENT
end

"""
    appose_envs_dir() -> String

The top-level directory for Appose-managed environments. Defaults to
`~/.local/share/appose`; set `APPOSE_ENVS_DIR` to override.
"""
function appose_envs_dir()
    d = get(ENV, "APPOSE_ENVS_DIR", "")
    return isempty(d) ? joinpath(homedir(), ".local", "share", "appose") : d
end

"""
    Environment(base; bin_paths, launch_args, env_vars, builder, use_system_path)

An environment in which Appose workers run: a base directory, the
directories to search for executables (`bin_paths`), arguments to prepend when
launching workers (`launch_args`, e.g. `pixi run ...`), and environment
variables for workers. Usually obtained from a [`Builder`](@ref) or
[`wrap`](@ref).

Create services with [`python`](@ref), [`groovy`](@ref), [`java`](@ref) or
[`service`](@ref).
"""
mutable struct Environment
    base::String
    bin_paths::Vector{String}
    launch_args::Vector{String}
    env_vars::Dict{String, String}
    builder::Union{Builder, Nothing}
    use_system_path::Bool
    activator::Union{Function, Nothing}
end

function Environment(base::AbstractString;
                     bin_paths::AbstractVector{<:AbstractString} = [joinpath(base, "bin")],
                     launch_args::AbstractVector{<:AbstractString} = String[],
                     env_vars::AbstractDict = Dict{String, String}(),
                     builder::Union{Builder, Nothing} = nothing,
                     use_system_path::Bool = false,
                     activator::Union{Function, Nothing} = nothing)
    Environment(String(base), String.(bin_paths), String.(launch_args),
                Dict{String, String}(string(k) => string(v) for (k, v) in env_vars),
                builder, use_system_path, activator)
end

Base.show(io::IO, env::Environment) =
    print(io, "Appose.Environment(", repr(env.base), ", type=", env_type(env), ")")

"The type of an environment: `\"pixi\"`, `\"simple\"`, or `\"unknown\"` if it has no builder."
env_type(env::Environment) = env.builder === nothing ? "unknown" : env_type(env.builder)

"""
    activate(env, name) -> Environment

An environment targeting the named sub-environment, e.g. a pixi environment
(`pixi run --environment name`), installed first if needed.
"""
function activate(env::Environment, name::AbstractString)
    env.activator === nothing &&
        throw(ArgumentError("This environment does not support named sub-environments"))
    return env.activator(String(name))
end

function _require_builder(env::Environment)
    env.builder === nothing && error("This environment was not created by a builder")
    return env.builder
end

"Rebuild an environment from scratch, using its builder's configuration."
rebuild(env::Environment) = rebuild(_require_builder(env))

"The [`EnvStatus`](@ref) of an environment on disk."
status(env::Environment) = status(_require_builder(env))

"Delete the environment directory, if any. Returns the environment."
function delete(env::Environment)
    delete(_require_builder(env))
    return env
end

"""
    find_exe(dirs, exes) -> Union{String, Nothing}

Find the first executable of `exes` that exists in one of `dirs`. Entries of
`exes` may include subdirectories, like `\"bin/python\"`.
"""
function find_exe(dirs::AbstractVector{<:AbstractString}, exes::AbstractVector{<:AbstractString})
    for dir in dirs, exe in exes
        path = joinpath(dir, exe)
        if isfile(path) && (Sys.iswindows() || Sys.isexecutable(path))
            return abspath(path)
        end
    end
    return nothing
end

"""
    service(env, exes, args...) -> Service

A service running the first of the executables `exes` found in the
environment, with the given command line `args`. This is the low-level
way to create a service: the executable must follow the Appose worker
process contract, accepting requests on stdin and producing responses on
stdout.
"""
function service(env::Environment, exes::AbstractVector{<:AbstractString}, args::AbstractString...)
    isempty(exes) && throw(ArgumentError("No executable given"))
    exe_path = if !isempty(env.launch_args)
        String(exes[1])
    else
        dirs = copy(env.bin_paths)
        env.use_system_path && append!(dirs, split(get(ENV, "PATH", ""), Sys.iswindows() ? ';' : ':'))
        isempty(dirs) && push!(dirs, env.base)
        found = find_exe(dirs, exes)
        found === nothing && throw(ArgumentError("No executables found amongst candidates: $exes"))
        found
    end
    cmd = String[env.launch_args; exe_path; collect(String, args)]
    return Service(env.base, cmd; env=env.env_vars)
end

"""
    python(env, args...) -> Service

A service running a Python worker, which needs the `appose` Python package
in the environment. With `args`, instead launches Python with those
arguments, e.g. `python(env, "-m", "pip", "install", "wheel")`; the service's
worker then does not speak Appose.
"""
function python(env::Environment, args::AbstractString...)
    exes = ["python", "python3", "python.exe", "bin/python", "bin/python.exe"]
    python_args = isempty(args) ?
        ["-c", "import appose.python_worker; appose.python_worker.main()"] : collect(String, args)
    svc = service(env, exes, python_args...)
    syntax!(svc, "python")
    conda_vars = ("CONDA_PREFIX", "CONDA_DEFAULT_ENV", "CONDA_SHLVL", "PYTHONEXECUTABLE")
    env!(svc, Dict{String, Union{String, Nothing}}(v => nothing for v in conda_vars if !haskey(env.env_vars, v)))
    return svc
end

"""
    java(env, main_class; class_path=String[], jvm_args=String[]) -> Service

A service running a JVM worker whose main class is `main_class`.
"""
function java(env::Environment, main_class::AbstractString;
              class_path::AbstractVector{<:AbstractString}=String[],
              jvm_args::AbstractVector{<:AbstractString}=String[])
    args = String["-cp", join(unique(class_path), Sys.iswindows() ? ';' : ':')]
    append!(args, jvm_args)
    push!(args, main_class)
    exes = ["java", "java.exe", "bin/java", "bin/java.exe", "jre/bin/java", "jre/bin/java.exe"]
    return service(env, exes, args...)
end

"""
    groovy(env; class_path=String[], jvm_args=String[]) -> Service

A service running a Groovy script worker on the JVM.
"""
function groovy(env::Environment; kwargs...)
    svc = java(env, "org.apposed.appose.GroovyWorker"; kwargs...)
    syntax!(svc, "groovy")
    return svc
end

## Build listeners and lazily built environments

"""
    BuildListener

Receives events while a [`LazyEnvironment`](@ref) builds. Subtype it and
define any of `build_started(l, name)`, `build_progress(l, name, title, current, maximum)`,
`build_output(l, name, text)`, `build_error(l, name, text)` and
`build_finished(l, name, error)`; the defaults do nothing.
"""
abstract type BuildListener end

build_started(::BuildListener, name) = nothing
build_progress(::BuildListener, name, title, current, maximum) = nothing
build_output(::BuildListener, name, text) = nothing
build_error(::BuildListener, name, text) = nothing
build_finished(::BuildListener, name, error) = nothing

const _build_locks = Dict{String, ReentrantLock}()
const _build_locks_lock = ReentrantLock()

"""
    LazyEnvironment(name, builder; activate=nothing)

An environment built on first use, once. Builds of environments with the
same `name` are serialized, even across instances, because they typically
share a directory on disk. Get the environment with `get(lazy)`.
"""
mutable struct LazyEnvironment
    name::String
    builder::Builder
    activate::Union{String, Nothing}
    listeners::Vector{BuildListener}
    env::Union{Environment, Nothing}
end

function LazyEnvironment(name::AbstractString, builder::Builder;
                         activate::Union{AbstractString, Nothing}=nothing)
    lazy = LazyEnvironment(String(name), builder,
                           activate === nothing ? nothing : String(activate),
                           BuildListener[], nothing)
    subscribe_progress!(builder, (title, cur, max) -> _notify(lazy, build_progress, title, cur, max))
    subscribe_output!(builder, text -> _notify(lazy, build_output, text))
    subscribe_error!(builder, text -> _notify(lazy, build_error, text))
    return lazy
end

"Register a [`BuildListener`](@ref). Returns the lazy environment."
function add_build_listener!(lazy::LazyEnvironment, listener::BuildListener)
    push!(lazy.listeners, listener)
    return lazy
end

"Whether the environment has been built by this instance."
is_built(lazy::LazyEnvironment) = lazy.env !== nothing

function _notify(lazy::LazyEnvironment, f, args...)
    for l in copy(lazy.listeners)
        f(l, lazy.name, args...)
    end
end

"Get the environment, building it if this is its first use."
function Base.get(lazy::LazyEnvironment)::Environment
    lazy.env === nothing || return lazy.env
    lk = lock(_build_locks_lock) do
        get!(() -> ReentrantLock(), _build_locks, lazy.name)
    end
    lock(lk) do
        lazy.env === nothing || return lazy.env
        _notify(lazy, build_started)
        try
            built = build(lazy.builder)
            lazy.env = lazy.activate === nothing ? built : activate(built, lazy.activate)
        catch e
            _notify(lazy, build_finished, e)
            rethrow()
        end
        _notify(lazy, build_finished, nothing)
        return lazy.env
    end
end
