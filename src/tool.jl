## Downloading and updating build tools, mirroring tool/pixi.py in appose-python.
##
## By default a PixiBuilder runs the pixi binary provided by pixi_jll. A PixiTool
## is the alternative: it downloads pixi from its GitHub releases into a directory
## of your choosing, and keeps it up to date.

"The pixi release that a [`PixiTool`](@ref) downloads, and the oldest it accepts."
const PIXI_VERSION = "v0.81.0"

# The release archive for this platform, or nothing if pixi has none.
function _pixi_archive()::Union{String, Nothing}
    arch = Sys.ARCH in (:aarch64, :arm64) ? "aarch64" : Sys.ARCH === :x86_64 ? "x86_64" : return nothing
    if Sys.isapple()
        return "pixi-$arch-apple-darwin.tar.gz"
    elseif Sys.iswindows()
        return "pixi-$arch-pc-windows-msvc.zip"
    elseif Sys.islinux()
        return "pixi-$arch-unknown-linux-musl.tar.gz"
    end
    return nothing
end

_pixi_url(version::AbstractString, archive::AbstractString) =
    "https://github.com/prefix-dev/pixi/releases/download/$version/$archive"

# Environment variables that disable checking for newer releases when set to a
# false value. The tool's own takes precedence over the blanket one.
const PIXI_AUTO_UPDATE_VAR = "APPOSE_PIXI_AUTO_UPDATE"
const TOOL_AUTO_UPDATE_VAR = "APPOSE_TOOL_AUTO_UPDATE"

"Minimum number of seconds between checks for a newer release."
const UPDATE_INTERVAL = Ref(24 * 60 * 60.0)

"""
    PixiTool(rootdir=appose_envs_dir(); url=nothing, version=PIXI_VERSION)

[pixi](https://pixi.sh) downloaded and kept up to date by Appose, rather than the
binary from `pixi_jll`. It lives at `<rootdir>/.pixi/bin/pixi`. Use it for a build
with [`pixi_tool!`](@ref), or manage it yourself with [`install!`](@ref),
[`self_update!`](@ref), [`tool_version`](@ref) and [`is_installed`](@ref).

`url` is where to download pixi from; by default, the release `version` for this
platform, from pixi's GitHub releases. Unpacking uses the system `tar`, which
reads `.tar.gz` everywhere and `.zip` on Windows and macOS.
"""
mutable struct PixiTool
    rootdir::String
    command::String
    url::Union{String, Nothing}
    version::String
    ready::Bool
    lock::ReentrantLock
end

function PixiTool(rootdir::AbstractString=appose_envs_dir();
                  url::Union{AbstractString, Nothing}=nothing, version::AbstractString=PIXI_VERSION)
    archive = _pixi_archive()
    command = joinpath(rootdir, ".pixi", "bin", Sys.iswindows() ? "pixi.exe" : "pixi")
    if url === nothing && archive !== nothing
        url = _pixi_url(version, archive)
    end
    return PixiTool(String(rootdir), command, url === nothing ? nothing : String(url),
                    String(version), false, ReentrantLock())
end

Base.show(io::IO, t::PixiTool) = print(io, "PixiTool(", repr(t.command), ")")

function _version_tuple(version::AbstractString)
    nums = [parse(Int, m.match) for m in eachmatch(r"\d+", version)]
    return Tuple(vcat(nums[1:min(3, end)], zeros(Int, max(0, 3 - length(nums)))))
end

"""
    tool_version(tool::PixiTool) -> String

The version of the installed tool, e.g. `"0.81.0"`. Throws if it is not installed.
"""
function tool_version(t::PixiTool)::String
    output = read(`$(t.command) --version`, String)
    for token in split(output)
        isempty(token) || isdigit(first(token)) && return String(token)
    end
    return strip(output)
end

"Whether the tool is installed, and runs."
is_installed(t::PixiTool) = try
    tool_version(t)
    true
catch
    false
end

"""
    install!(tool::PixiTool; progress=nothing) -> tool

Download and install the tool, unless it is already installed. `progress`, if given,
is called as `progress(current, total)` bytes while downloading.
"""
function install!(t::PixiTool; progress::Union{Function, Nothing}=nothing)
    is_installed(t) && return t
    t.url === nothing &&
        error("pixi is not available for this platform ($(Sys.MACHINE)). Please install it manually.")
    archive = _download(t, t.url, progress)
    try
        _decompress(t, archive)
    finally
        rm(dirname(archive); recursive=true, force=true)
    end
    return t
end

function _download(t::PixiTool, url::AbstractString, progress)
    dir = mktempdir()
    archive = joinpath(dir, basename(first(split(url, '?'))))
    callback = progress === nothing ? nothing :
        (total, now) -> (total > 0 && progress(Int(now), Int(total)); nothing)
    try
        Downloads.download(url, archive; progress=callback === nothing ? (_, _) -> nothing : callback)
    catch e
        rm(dir; recursive=true, force=true)
        error("Could not download pixi from $url: ", sprint(showerror, e))
    end
    return archive
end

function _decompress(t::PixiTool, archive::AbstractString)
    bin = dirname(t.command)
    mkpath(bin)
    try
        run(`tar -xf $archive -C $bin`)
    catch e
        error("Could not unpack $archive: ", sprint(showerror, e))
    end
    isfile(t.command) || error("Expected pixi binary is missing: $(t.command)")
    Sys.iswindows() || chmod(t.command, 0o755)
    return nothing
end

function _auto_update_enabled()
    for var in (PIXI_AUTO_UPDATE_VAR, TOOL_AUTO_UPDATE_VAR)
        value = lowercase(strip(get(ENV, var, "")))
        isempty(value) || return !(value in ("0", "false", "no", "off"))
    end
    return true
end

# Has UPDATE_INTERVAL passed since the last check? If so, record this one. The time
# is kept in the stamp file's content, not its modification time, which the file
# system can set ahead of time() (e.g. on Windows).
function _update_check_due!(t::PixiTool)
    stamp = joinpath(dirname(t.command), "last-update-check")
    now = time()
    last = try parse(Float64, strip(read(stamp, String))) catch; nothing end
    last !== nothing && 0 <= now - last < UPDATE_INTERVAL[] && return false
    # Record the check even if it fails, so being offline does not cause a failed
    # check every time.
    try write(stamp, string(now)) catch end
    return true
end

function _upgrade(t::PixiTool, version::Union{AbstractString, Nothing})
    args = String["self-update", "--no-release-note"]
    version === nothing || push!(args, "--version", lstrip(version, 'v'))
    run(`$(t.command) $args`)
    return nothing
end

function _try_upgrade(t::PixiTool, version)
    try
        _upgrade(t, version)
    catch e
        @warn "Could not update pixi; continuing with the installed version" exception=e
    end
    return nothing
end

"""
    self_update!(tool::PixiTool) -> tool

Upgrade the installed tool, if warranted. It is upgraded to the latest release, at
most once a day, unless auto-updating is off: set `APPOSE_PIXI_AUTO_UPDATE`, or else
`APPOSE_TOOL_AUTO_UPDATE`, to `false`. Whatever those say, it is upgraded to at least
`PIXI_VERSION`, so that it understands environments newer installations wrote.

A failed update (say, offline) is warned about, not thrown, so builds go on with the
installed tool. Throws if the tool is not installed.
"""
function self_update!(t::PixiTool)
    if _auto_update_enabled() && _update_check_due!(t)
        _try_upgrade(t, nothing)
    end
    if _version_tuple(tool_version(t)) < _version_tuple(t.version)
        _try_upgrade(t, t.version)
    end
    return t
end

# Make sure the tool is installed and current, once per tool object.
function _ensure_tool(t::PixiTool, progress::Union{Function, Nothing}=nothing)
    lock(t.lock) do
        t.ready && return t
        install!(t; progress)
        self_update!(t)
        t.ready = true
        return t
    end
end
