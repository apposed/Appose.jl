## Environment builders, mirroring builder/ in appose-python.

"Configuration shared by all builders."
mutable struct BuilderConfig
    env_vars::Dict{String, String}
    channels::Vector{String}
    flags::Vector{String}
    env_name::Union{String, Nothing}
    env_dir::Union{String, Nothing}
    content::Union{String, Nothing}
    lock_content::Union{String, Nothing}
    scheme::Union{Scheme, Nothing}
    progress_subscribers::Vector{Function}
    output_subscribers::Vector{Function}
    error_subscribers::Vector{Function}
end

BuilderConfig() = BuilderConfig(Dict{String, String}(), String[], String[], nothing, nothing,
                                nothing, nothing, nothing, Function[], Function[], Function[])

_cfg(b::Builder) = b.cfg

## Configuration shared by all builders. Each returns the builder, for chaining.

"Set environment variables for the build and for workers: `env!(b; KEY=\"value\")`."
function env!(b::Builder, vars::AbstractDict)
    for (k, v) in vars
        _cfg(b).env_vars[string(k)] = string(v)
    end
    return b
end
env!(b::Builder; vars...) = env!(b, Dict(vars))

"Name the environment, which becomes its directory under [`appose_envs_dir`](@ref)."
name!(b::Builder, env_name::AbstractString) = (_cfg(b).env_name = String(env_name); b)

"Set the environment's base directory, instead of naming it."
base!(b::Builder, env_dir::AbstractString) = (_cfg(b).env_dir = String(env_dir); b)

"Add conda channels (e.g. `\"conda-forge\"`) to search for packages."
channels!(b::Builder, chans::AbstractString...) = (append!(_cfg(b).channels, chans); b)

"Add command line flags for the underlying package manager."
flags!(b::Builder, fl::AbstractString...) = (append!(_cfg(b).flags, fl); b)

"Declare the environment from configuration file `content`."
content!(b::Builder, text::AbstractString) = (_cfg(b).content = String(text); b)

"Declare the environment from a configuration file."
file!(b::Builder, path::AbstractString) = content!(b, read(path, String))

"Declare the environment from a configuration file at a URL."
url!(b::Builder, u::AbstractString) = content!(b, _read_url(u))

"Pin package versions with the lock file `content`."
lock_content!(b::Builder, text::AbstractString) = (_cfg(b).lock_content = String(text); b)
"Pin package versions with the lock file at `path`."
lock_file!(b::Builder, path::AbstractString) = lock_content!(b, read(path, String))
"Pin package versions with the lock file at a URL."
lock_url!(b::Builder, u::AbstractString) = lock_content!(b, _read_url(u))

"Set the configuration [`Scheme`](@ref), or its name, instead of detecting it from content."
scheme!(b::Builder, s::Scheme) = (_cfg(b).scheme = s; b)
scheme!(b::Builder, name::AbstractString) = scheme!(b, scheme_from_name(name))

"Receive `callback(title, current, maximum)` as the build progresses."
subscribe_progress!(b::Builder, f::Function) = (push!(_cfg(b).progress_subscribers, f); b)
"Receive `callback(text)` for the package manager's output."
subscribe_output!(b::Builder, f::Function) = (push!(_cfg(b).output_subscribers, f); b)
"Receive `callback(text)` for the package manager's error output."
subscribe_error!(b::Builder, f::Function) = (push!(_cfg(b).error_subscribers, f); b)

function _read_url(u::AbstractString)
    io = IOBuffer()
    Downloads.download(String(u), io)
    return String(take!(io))
end

function _resolve_scheme(b::Builder)::Scheme
    cfg = _cfg(b)
    cfg.scheme === nothing || return cfg.scheme
    cfg.content === nothing &&
        throw(ArgumentError("Cannot determine scheme: neither scheme nor content is set"))
    return scheme_from_content(cfg.content)
end

# The environment directory, or nothing if there is no name to derive one from.
function _resolve_env_dir(b::Builder)::Union{String, Nothing}
    cfg = _cfg(b)
    cfg.env_dir === nothing || return cfg.env_dir
    dir_name = cfg.env_name !== nothing ? cfg.env_name :
               scheme_env_name(_resolve_scheme(b), cfg.content)
    return dir_name === nothing ? nothing : joinpath(appose_envs_dir(), dir_name)
end

function _env_dir_or_throw(b::Builder)
    dir = try
        _resolve_env_dir(b)
    catch e
        e isa ArgumentError ? nothing : rethrow()
    end
    dir === nothing && throw(BuildException(b, "Cannot determine where to build: set name! or base!, or provide named configuration content"))
    return dir
end

"Delete the environment directory, if it exists."
function delete(b::Builder)
    dir = try _resolve_env_dir(b) catch e; e isa ArgumentError ? nothing : rethrow() end
    dir !== nothing && isdir(dir) && rm(dir; recursive=true, force=true)
    return nothing
end

## SimpleBuilder: use an existing environment directory as is

"""
    SimpleBuilder()

A builder that does no building: it presents an existing directory, such as
a conda environment or virtual environment, as an [`Environment`](@ref).
Set the directory with [`base!`](@ref), and optionally the executable search
path with [`bin_paths!`](@ref). [`wrap`](@ref) chooses it for non-pixi directories.
"""
mutable struct SimpleBuilder <: Builder
    cfg::BuilderConfig
    bin_paths::Vector{String}
    append_system_path::Bool
end

SimpleBuilder() = SimpleBuilder(BuilderConfig(), String[], false)

env_type(::SimpleBuilder) = "simple"

"Set the directories searched for executables, relative to the base directory."
bin_paths!(b::SimpleBuilder, paths::AbstractString...) = (append!(b.bin_paths, paths); b)

"Also search the system `PATH` for executables."
append_system_path!(b::SimpleBuilder) = (b.append_system_path = true; b)

function build(b::SimpleBuilder)::Environment
    dir = _env_dir_or_throw(b)
    isdir(dir) || throw(BuildException(b, "Directory does not exist: $dir"))
    dir = abspath(dir)
    paths = if !isempty(b.bin_paths)
        [isabspath(p) ? p : joinpath(dir, p) for p in b.bin_paths]
    elseif Sys.iswindows()
        [dir, joinpath(dir, "Scripts"), joinpath(dir, "Library", "bin"), joinpath(dir, "bin")]
    else
        [joinpath(dir, "bin")]
    end
    env_vars = copy(_cfg(b).env_vars)
    # A conda-style environment is identified by its prefix.
    isdir(joinpath(dir, "conda-meta")) && get!(env_vars, "CONDA_PREFIX", dir)
    return Environment(dir; bin_paths=paths, env_vars, builder=b, use_system_path=b.append_system_path)
end

function status(b::SimpleBuilder)::EnvStatus
    dir = try _resolve_env_dir(b) catch e; e isa ArgumentError ? nothing : rethrow() end
    return dir !== nothing && isdir(dir) ? EXTERNAL : MISSING
end

rebuild(b::SimpleBuilder) = (delete(b); build(b))

## PixiBuilder

"""
    PixiBuilder()

Builds environments with [pixi](https://pixi.sh), which manages conda and
PyPI packages. Declare the environment with [`conda!`](@ref) and
[`pypi!`](@ref) packages, or with a configuration file via [`file!`](@ref),
[`url!`](@ref) or [`content!`](@ref) (`pixi.toml`, `pyproject.toml` or
`environment.yml`). Then call [`build`](@ref).

For programmatic builds the `appose` conda package is added automatically,
so the environment can run Python workers. The pixi executable is the one
provided by `pixi_jll`, unless you ask for a downloaded one with [`pixi_tool!`](@ref).
"""
mutable struct PixiBuilder <: Builder
    cfg::BuilderConfig
    conda_packages::Vector{String}
    pypi_packages::Vector{String}
    tool::Union{PixiTool, Nothing} # a downloaded pixi, instead of pixi_jll's
end

PixiBuilder() = PixiBuilder(BuilderConfig(), String[], String[], nothing)

"""
    pixi_tool!(b::PixiBuilder, tool=PixiTool()) -> b

Build with a pixi that Appose downloads and keeps up to date (see [`PixiTool`](@ref)),
instead of the binary from `pixi_jll`. The first build downloads it if it is missing,
reporting progress to [`subscribe_progress!`](@ref) subscribers, and checks for a newer
release at most once a day (see [`self_update!`](@ref)).
"""
pixi_tool!(b::PixiBuilder, tool::PixiTool=PixiTool()) = (b.tool = tool; b)

# The pixi to run: its command line, and the environment to run it in.
function _pixi_command(b::PixiBuilder)
    if b.tool === nothing
        base = pixi_jll.pixi()
        return String[base.exec...], base.env
    end
    return String[b.tool.command], nothing
end

_pixi_path(b::PixiBuilder) = b.tool === nothing ? pixi_jll.pixi_path : b.tool.command

# Make sure a downloaded pixi is installed and current, throwing BuildException if not.
function _ensure_pixi(b::PixiBuilder)
    b.tool === nothing && return
    subscribers = _cfg(b).progress_subscribers
    progress = (cur, tot) -> foreach(f -> f("Downloading pixi", cur, tot), subscribers)
    try
        _ensure_tool(b.tool, progress)
    catch e
        e isa BuildException && rethrow()
        throw(BuildException(b, "Could not set up pixi: " * sprint(showerror, e)))
    end
    return
end

env_type(::PixiBuilder) = "pixi"

"Add conda packages, e.g. `conda!(b, \"numpy\", \"python>=3.10\")`."
conda!(b::PixiBuilder, pkgs::AbstractString...) = (append!(b.conda_packages, pkgs); b)

"Add PyPI packages, e.g. `pypi!(b, \"requests==2.28.0\")`."
pypi!(b::PixiBuilder, pkgs::AbstractString...) = (append!(b.pypi_packages, pkgs); b)

_mentions_appose(pkgs) = any(p -> occursin(r"^\s*appose($|[\s<>=!~\[])"i, p), pkgs)

_adds_appose(b::PixiBuilder) =
    _cfg(b).content === nothing && !_mentions_appose(vcat(b.conda_packages, b.pypi_packages))

function _incompatibility(::PixiBuilder, dir::AbstractString)
    if isdir(joinpath(dir, "conda-meta")) && !isdir(joinpath(dir, ".pixi"))
        return "environment already managed by Mamba/Conda"
    elseif isfile(joinpath(dir, "pyvenv.cfg"))
        return "environment already managed by uv/venv"
    end
    return nothing
end

_has_environment(::PixiBuilder, dir) = isdir(joinpath(dir, ".pixi", "envs", "default"))

# Deterministic JSON describing the builder configuration, recorded in
# appose.json so a later change makes the environment stale.
function _state_string(b::PixiBuilder)
    cfg = _cfg(b)
    scheme = cfg.scheme
    if scheme === nothing && cfg.content !== nothing
        scheme = try scheme_from_content(cfg.content) catch; nothing end
    end
    parts = Pair{String, String}[
        "builder" => JSON.json("pixi"),
        "content" => JSON.json(cfg.content),
        "scheme" => JSON.json(scheme === nothing ? nothing : scheme_name(scheme)),
        "channels" => JSON.json(cfg.channels),
        "flags" => JSON.json(cfg.flags),
        "envVars" => "{" * join(("$(JSON.json(k)):$(JSON.json(v))" for (k, v) in sort!(collect(cfg.env_vars))), ",") * "}",
    ]
    cfg.lock_content === nothing || push!(parts, "lockHash" => JSON.json(bytes2hex(sha256(cfg.lock_content))))
    push!(parts, "condaPackages" => JSON.json(b.conda_packages), "pypiPackages" => JSON.json(b.pypi_packages))
    _adds_appose(b) && push!(parts, "appose" => JSON.json("appose"))
    return "{" * join(("$(JSON.json(k)):$v" for (k, v) in parts), ",") * "}"
end

function status(b::PixiBuilder)::EnvStatus
    dir = try _resolve_env_dir(b) catch e; e isa ArgumentError ? nothing : rethrow() end
    dir === nothing && return MISSING
    _incompatibility(b, dir) === nothing || return INCOMPATIBLE
    _has_environment(b, dir) || return MISSING
    state_file = joinpath(dir, "appose.json")
    isfile(state_file) || return EXTERNAL
    return try
        read(state_file, String) == _state_string(b) ? CURRENT : STALE
    catch
        STALE
    end
end

# Run pixi with the given arguments, forwarding its output to subscribers.
function _pixi(b::PixiBuilder, args::AbstractString...)
    cfg = _cfg(b)
    _ensure_pixi(b)
    exec, env = _pixi_command(b)
    cmd = Cmd(Cmd(String[exec; collect(String, args); cfg.flags]); env=env, ignorestatus=true)
    isempty(cfg.env_vars) || (cmd = addenv(cmd, cfg.env_vars...))
    out = Pipe(); err = Pipe()
    proc = run(pipeline(cmd; stdout=out, stderr=err); wait=false)
    close(out.in); close(err.in)
    errors = String[]
    t1 = Threads.@spawn for line in eachline(out)
        for f in cfg.output_subscribers
            f(line)
        end
    end
    t2 = Threads.@spawn for line in eachline(err)
        push!(errors, line)
        for f in cfg.error_subscribers
            f(line)
        end
    end
    wait(proc); wait(t1); wait(t2)
    proc.exitcode == 0 ||
        throw(BuildException(b, "pixi $(join(args, " ")) failed with exit code $(proc.exitcode):\n" * join(errors, "\n")))
    return nothing
end

_manifest(dir) = isfile(joinpath(dir, "pyproject.toml")) ? joinpath(dir, "pyproject.toml") : joinpath(dir, "pixi.toml")

function _pixi_environment(b::PixiBuilder, dir::AbstractString)::Environment
    dir = abspath(dir)
    manifest = _manifest(dir)
    _ensure_pixi(b)
    run_args = [_pixi_path(b), "run", "--manifest-path", manifest]
    env_bin(name) = joinpath(dir, ".pixi", "envs", name, "bin")
    function activator(name)
        _pixi(b, "install", "--manifest-path", manifest, "--environment", name)
        return Environment(dir; bin_paths=[env_bin(name)], launch_args=[run_args; "--environment"; name],
                           env_vars=_cfg(b).env_vars, builder=b, activator=activator)
    end
    return Environment(dir; bin_paths=[env_bin("default")], launch_args=[run_args; "--environment"; "default"],
                       env_vars=_cfg(b).env_vars, builder=b, activator=activator)
end

"""
    build(b::Builder) -> Environment

Build the environment, or reuse it if it is already current.
Throws [`BuildException`](@ref) on failure.
"""
function build(b::PixiBuilder)::Environment
    cfg = _cfg(b)

    # Validate content and scheme before doing any work.
    if cfg.content !== nothing
        cfg.scheme === nothing && (cfg.scheme = scheme_from_content(cfg.content))
        scheme_name(cfg.scheme) in ("pixi.toml", "pyproject.toml", "environment.yml") ||
            throw(ArgumentError("PixiBuilder only supports pixi.toml, pyproject.toml, and environment.yml schemes, got: $(scheme_name(cfg.scheme))"))
    end
    if cfg.lock_content !== nothing
        cfg.content === nothing &&
            throw(ArgumentError("PixiBuilder lock files require a declaration file via file!/content!; programmatic builds cannot be locked."))
        scheme_name(cfg.scheme) in ("pixi.toml", "pyproject.toml") ||
            throw(ArgumentError("PixiBuilder lock files require a pixi.toml or pyproject.toml declaration"))
        isempty(cfg.channels) ||
            throw(ArgumentError("PixiBuilder lock files cannot be combined with programmatic channels; declare the channels in the manifest instead."))
    end

    dir = _env_dir_or_throw(b)
    reason = _incompatibility(b, dir)
    reason === nothing || throw(BuildException(b, "Cannot use PixiBuilder: $reason at $dir"))

    status(b) == CURRENT && return _pixi_environment(b, dir)
    if cfg.content === nothing && isempty(b.conda_packages) && isempty(b.pypi_packages)
        _has_environment(b, dir) && return _pixi_environment(b, dir)
        throw(BuildException(b, "Cannot build empty environment programmatically. Either provide a source file via Appose.pixi(source), or add packages via conda! or pypi!."))
    end

    try
        if cfg.content !== nothing
            mkpath(dir)
            sname = scheme_name(cfg.scheme)
            write(joinpath(dir, sname), cfg.content)
            if sname == "environment.yml" && !isfile(joinpath(dir, "pixi.toml"))
                _pixi(b, "init", "--import", abspath(joinpath(dir, "environment.yml")), abspath(dir))
            end
            cfg.lock_content === nothing || write(joinpath(dir, "pixi.lock"), cfg.lock_content)
            isempty(cfg.channels) || _pixi(b, "project", "channel", "add", "--manifest-path", _manifest(abspath(dir)), cfg.channels...)
        else
            isdir(dir) && rm(dir; recursive=true, force=true)
            mkpath(dir)
            _pixi(b, "init", abspath(dir))
            manifest = _manifest(abspath(dir))
            isempty(cfg.channels) || _pixi(b, "project", "channel", "add", "--manifest-path", manifest, cfg.channels...)
            isempty(b.conda_packages) || _pixi(b, "add", "--manifest-path", manifest, b.conda_packages...)
            isempty(b.pypi_packages) || _pixi(b, "add", "--pypi", "--manifest-path", manifest, b.pypi_packages...)
            _adds_appose(b) && _pixi(b, "add", "--manifest-path", manifest, "appose")
        end
        install_args = ["install", "--manifest-path", _manifest(abspath(dir))]
        cfg.lock_content === nothing || push!(install_args, "--locked")
        _pixi(b, install_args...)
        write(joinpath(dir, "appose.json"), _state_string(b))
    catch e
        e isa BuildException && rethrow()
        e isa Union{SystemError, Base.IOError} || rethrow()
        throw(BuildException(b, sprint(showerror, e)))
    end
    return _pixi_environment(b, dir)
end

function rebuild(b::Builder)
    delete(b)
    return build(b)
end

"""
    wrap(b::PixiBuilder, dir) -> Environment

Wrap an existing pixi project directory, building it if needed.
"""
function wrap(b::PixiBuilder, dir::AbstractString)::Environment
    isdir(dir) || throw(BuildException(b, "Directory does not exist: $dir"))
    cfg = _cfg(b)
    for sname in ("pixi.toml", "pyproject.toml")
        path = joinpath(dir, sname)
        if isfile(path)
            cfg.content = read(path, String)
            cfg.scheme = scheme_from_name(sname)
            break
        end
    end
    lock_path = joinpath(dir, "pixi.lock")
    if cfg.lock_content === nothing && isfile(lock_path) && isfile(joinpath(dir, "appose.json")) &&
       occursin("lockHash", read(joinpath(dir, "appose.json"), String))
        cfg.lock_content = read(lock_path, String)
    end
    base!(b, dir)
    return build(b)
end

function wrap(b::SimpleBuilder, dir::AbstractString)::Environment
    isdir(dir) || throw(BuildException(b, "Directory does not exist: $dir"))
    base!(b, dir)
    return build(b)
end

"""
    wrap(dir) -> Environment

Wrap an existing environment directory, detecting its type: a pixi project
becomes a [`PixiBuilder`](@ref) environment; anything else (conda, mamba,
uv or venv) a [`SimpleBuilder`](@ref) one.
"""
function wrap(dir::AbstractString)::Environment
    isdir(dir) || throw(BuildException(nothing, "Directory does not exist: $dir"))
    if isfile(joinpath(dir, "pixi.toml")) || isdir(joinpath(dir, ".pixi")) ||
       (isfile(joinpath(dir, "pyproject.toml")) && occursin("[tool.pixi", read(joinpath(dir, "pyproject.toml"), String)))
        return wrap(PixiBuilder(), dir)
    end
    return wrap(SimpleBuilder(), dir)
end

## Convenience constructors

function _from_source(source::Union{AbstractString, Nothing})
    b = PixiBuilder()
    source === nothing && return b
    return occursin(r"^[a-zA-Z][a-zA-Z0-9+.-]*://", source) ? url!(b, source) : file!(b, source)
end

"""
    pixi(source=nothing) -> PixiBuilder

A [`PixiBuilder`](@ref), optionally declared from a configuration file path or URL.
"""
pixi(source::Union{AbstractString, Nothing}=nothing) = _from_source(source)

"A [`PixiBuilder`](@ref) declared from the configuration file at `path`."
file(path::AbstractString) = file!(PixiBuilder(), path)

"A [`PixiBuilder`](@ref) declared from the configuration file at a URL."
url(u::AbstractString) = url!(PixiBuilder(), u)

"A [`PixiBuilder`](@ref) declared from configuration file `text`."
content(text::AbstractString) = content!(PixiBuilder(), text)
