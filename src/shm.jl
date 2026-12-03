## Shared memory and N-dimensional arrays, mirroring shm.py in appose-python.
##
## Python's multiprocessing.shared_memory creates segments differently per
## platform, and neither form is a file that SharedArray(filename, ...) can
## open everywhere:
##
## - POSIX: shm_open("/<name>"). A file under /dev/shm on Linux, but with no
##   filesystem entry on macOS.
## - Windows: a named file mapping (CreateFileMapping with a tag name).
##
## We use the same approach as SharedArrays.jl does for its own segments.

@static if Sys.iswindows()
    # A named Windows file mapping disappears as soon as its last handle
    # closes, even while views of it exist. So, unlike on POSIX, we keep the
    # handle open for as long as the mapping is in use, which lets other
    # processes attach to a block we created, and use Win32 directly rather
    # than Mmap.Anonymous (whose handle handling varies between Julia versions).
    mutable struct _WinMapping
        handle::Ptr{Cvoid}
        view::Ptr{Cvoid}
    end

    # Idempotent: unmaps the view and closes the handle once.
    function _release(m::_WinMapping)
        if m.view != C_NULL
            ccall((:UnmapViewOfFile, "kernel32"), stdcall, Cint, (Ptr{Cvoid},), m.view)
            m.view = C_NULL
        end
        if m.handle != C_NULL
            ccall((:CloseHandle, "kernel32"), stdcall, Cint, (Ptr{Cvoid},), m.handle)
            m.handle = C_NULL
        end
        return nothing
    end

    # Wrap a mapping's view as an Array. The mapping is released by a finalizer
    # on that very array, so it lives exactly as long as the array does.
    function _wrap_mapping(::Type{T}, mapping::_WinMapping, dims) where {T}
        A = unsafe_wrap(Array, Ptr{T}(mapping.view), dims)
        finalizer(_ -> _release(mapping), A)
        return A
    end

    function _win_map(name::AbstractString, nbytes::Integer, create::Bool)::_WinMapping
        FILE_MAP_WRITE = UInt32(0x0002)
        PAGE_READWRITE = UInt32(0x04)
        handle = if create
            invalid_handle = reinterpret(Ptr{Cvoid}, typemax(UInt))
            # Detect an existing block by trying to open it. (CreateFileMapping's
            # ERROR_ALREADY_EXISTS is unreliable here: Julia's own Win32 calls can
            # overwrite the thread's last error before we get to read it.)
            existing = ccall((:OpenFileMappingW, "kernel32"), stdcall, Ptr{Cvoid},
                             (UInt32, Cint, Cwstring), FILE_MAP_WRITE, 0, name)
            if existing != C_NULL
                ccall((:CloseHandle, "kernel32"), stdcall, Cint, (Ptr{Cvoid},), existing)
                error("Shared memory already exists: $name")
            end
            h = ccall((:CreateFileMappingW, "kernel32"), stdcall, Ptr{Cvoid},
                      (Ptr{Cvoid}, Ptr{Cvoid}, UInt32, UInt32, UInt32, Cwstring),
                      invalid_handle, C_NULL, PAGE_READWRITE,
                      UInt32(UInt64(nbytes) >> 32), UInt32(UInt64(nbytes) & 0xffffffff), name)
            h == C_NULL && Base.windowserror("CreateFileMappingW")
            h
        else
            h = ccall((:OpenFileMappingW, "kernel32"), stdcall, Ptr{Cvoid},
                      (UInt32, Cint, Cwstring), FILE_MAP_WRITE, 0, name)
            h == C_NULL && Base.windowserror("OpenFileMappingW")
            h
        end
        view = ccall((:MapViewOfFile, "kernel32"), stdcall, Ptr{Cvoid},
                     (Ptr{Cvoid}, UInt32, UInt32, UInt32, Csize_t),
                     handle, FILE_MAP_WRITE, 0, 0, nbytes)
        if view == C_NULL
            code = Libc.GetLastError()
            ccall((:CloseHandle, "kernel32"), stdcall, Cint, (Ptr{Cvoid},), handle)
            Base.windowserror("MapViewOfFile", code)
        end
        return _WinMapping(handle, view)
    end
end

"""
    attach_shared_memory(T, name, dims)

Map the existing shared memory segment `name` (as reported by Python's
`SharedMemory.name`) as an `Array{T}` of size `dims`. The mapping is released
when the array is garbage collected.
"""
function attach_shared_memory(::Type{T}, name::AbstractString, dims::Dims{N}) where {T,N}
    @static if Sys.iswindows()
        mapping = _win_map(name, sizeof(T) * prod(dims), false)
        return _wrap_mapping(T, mapping, dims)
    else
        fd = _shm_open(name, Base.Filesystem.JL_O_RDWR)
        io = Base.fdio(fd, true) # owns fd; closed on GC
        return Mmap.mmap(io, Array{T,N}, dims, Int64(0); grow=false)
    end
end

@static if !Sys.iswindows()
    function _shm_open(name::AbstractString, flags::Integer)
        posix_name = "/" * name # Python's .name drops the leading slash
        mode = Base.Cmode_t(0o600)
        fd = @static if Sys.isapple()
            # shm_open is variadic on macOS; the ABI requires declaring it so.
            ccall(:shm_open, Cint, (Cstring, Cint, Base.Cmode_t...), posix_name, flags, mode)
        else
            ccall(:shm_open, Cint, (Cstring, Cint, Base.Cmode_t), posix_name, flags, mode)
        end
        systemerror("shm_open() failed for $posix_name", fd < 0)
        return fd
    end

    function _shm_unlink(name::AbstractString)
        ccall(:shm_unlink, Cint, (Cstring,), "/" * name)
    end
end

function _create_shared_memory(name::AbstractString, nbytes::Integer)::Vector{UInt8}
    @static if Sys.iswindows()
        mapping = _win_map(name, nbytes, true)
        return _wrap_mapping(UInt8, mapping, (Int(nbytes),))
    else
        F = Base.Filesystem
        fd = _shm_open(name, F.JL_O_CREAT | F.JL_O_RDWR | F.JL_O_EXCL)
        io = Base.fdio(fd, true)
        # On macOS, ftruncate (not lseek) must be used to size the segment.
        rc = ccall(:jl_ftruncate, Cint, (Cint, Int64), fd, nbytes)
        systemerror("ftruncate() failed for shared memory segment $name", rc != 0)
        return Mmap.mmap(io, Vector{UInt8}, (Int(nbytes),), Int64(0); grow=false)
    end
end

# Names must be unique across processes and must not come from the global RNG:
# @testset (and users calling seed!) reset it, which repeats names, and on
# Windows a name stays taken until its mapping is released.
const _SHM_COUNTER = Threads.Atomic{Int}(0)
function _new_shm_name()
    n = Threads.atomic_add!(_SHM_COUNTER, 1)
    id = string(getpid(), base=16) * string(time_ns() & 0xffffffffff, base=16) * string(n, base=16)
    return (Sys.iswindows() ? "wnsm_" : "psm_") * id
end

"""
    SharedMemory(; name=nothing, create=false, rsize=0)

A block of memory shared between processes, compatible with Appose's
`SharedMemory` in other languages.

With `create=true` a new block of `rsize` bytes is made, under a generated
name if none is given, and it is unlinked when [`dispose!`](@ref) is called.
Otherwise, the existing block `name` is attached to.
Use [`bytes`](@ref) to access the memory.
"""
mutable struct SharedMemory
    name::String
    rsize::Int
    data::Vector{UInt8}
    unlink_on_dispose::Bool
end

function SharedMemory(; name::Union{AbstractString, Nothing}=nothing,
                      create::Bool=false, rsize::Integer=0)
    if create
        rsize > 0 || throw(ArgumentError("rsize must be positive when creating shared memory"))
        nm = name === nothing ? _new_shm_name() : String(name)
        data = _create_shared_memory(nm, rsize)
        return SharedMemory(nm, Int(rsize), data, true)
    else
        name === nothing && throw(ArgumentError("name is required to attach to shared memory"))
        data = attach_shared_memory(UInt8, name, (Int(rsize),))
        return SharedMemory(String(name), Int(rsize), data, false)
    end
end

"The memory of a [`SharedMemory`](@ref) as a `Vector{UInt8}`. No data is copied."
bytes(shm::SharedMemory) = shm.data

"""
    dispose!(shm::SharedMemory)

Release a [`SharedMemory`](@ref). If it was created by this process (or
`unlink_on_dispose` was set), also destroy the underlying block on POSIX
systems. On Windows, a block disappears once every process has released it.
"""
function dispose!(shm::SharedMemory)
    @static if !Sys.iswindows()
        shm.unlink_on_dispose && _shm_unlink(shm.name)
    end
    shm.unlink_on_dispose = false
    return nothing
end

Base.show(io::IO, shm::SharedMemory) = print(io, "SharedMemory(\"", shm.name, "\", ", shm.rsize, " bytes)")

const _DTYPES = Dict{String, DataType}(
    "int8" => Int8, "int16" => Int16, "int32" => Int32, "int64" => Int64,
    "uint8" => UInt8, "uint16" => UInt16, "uint32" => UInt32, "uint64" => UInt64,
    "float16" => Float16, "float32" => Float32, "float64" => Float64,
    "complex64" => ComplexF32, "complex128" => ComplexF64,
    "bool" => Bool,
)
const _DTYPE_NAMES = Dict{DataType, String}(v => k for (k, v) in _DTYPES)

function _julia_type(dtype::AbstractString)
    haskey(_DTYPES, dtype) || throw(ArgumentError("Unsupported dtype: $dtype"))
    return _DTYPES[dtype]
end

function _dtype_name(::Type{T}) where {T}
    haskey(_DTYPE_NAMES, T) || throw(ArgumentError("Unsupported element type: $T"))
    return _DTYPE_NAMES[T]
end

"""
    ApposeArray(dtype, shape; shm=nothing)
    ApposeArray(A::AbstractArray)

A multi-dimensional array of `dtype` elements flattened into
[`SharedMemory`](@ref), compatible with `NDArray` in the other Appose languages.
The Julia type is named `ApposeArray`; `NDArray` is an alias for it.

`shape` is in C order as in NumPy, so the slowest-varying dimension comes
first. A Julia array of size `(a, b, c)` therefore has shape `[c, b, a]`, and
sharing memory with Python involves no copying or transposition.

Use [`array`](@ref) to get a Julia `Array` viewing the shared memory.
Passing an `AbstractArray` creates new shared memory and copies the data in.
"""
struct ApposeArray
    dtype::String
    shape::Vector{Int}
    shm::SharedMemory
end

function ApposeArray(dtype::AbstractString, shape::AbstractVector{<:Integer};
                 shm::Union{SharedMemory, Nothing}=nothing)
    T = _julia_type(dtype)
    if shm === nothing
        nbytes = max(1, sizeof(T) * prod(shape))
        shm = SharedMemory(create=true, rsize=nbytes)
    end
    return ApposeArray(String(dtype), collect(Int, shape), shm)
end

function ApposeArray(A::AbstractArray{T}) where {T}
    nd = ApposeArray(_dtype_name(T), collect(reverse(size(A))))
    copyto!(array(nd), A)
    return nd
end

# Keeps each ApposeArray (and so its shared memory mapping) alive for as long as
# any Array created from it by array() is alive: a token per array is rooted
# here and removed by that array's finalizer.
# Note: Holding nd in the finalizer closure alone is not enough, because the
# mapping's own finalizer runs as soon as nothing but finalizers reach it. And a
# WeakKeyDict keyed on the array would not work either: it hashes arrays by
# content, so arrays with equal contents would evict each other's owners.
const _ARRAY_OWNERS = Base.IdSet{Any}()
# Note: A SpinLock (unlike a ReentrantLock) defers finalizers while held, and
# trylock fails rather than reentering when a finalizer runs on another thread.
const _ARRAY_OWNERS_LOCK = Threads.SpinLock()

struct _OwnerRelease
    token::Any
end

function (r::_OwnerRelease)(A)
    if trylock(_ARRAY_OWNERS_LOCK)
        try
            delete!(_ARRAY_OWNERS, r.token)
        finally
            unlock(_ARRAY_OWNERS_LOCK)
        end
    else
        finalizer(r, A) # Lock is busy; try again at a later collection.
    end
    return nothing
end

"""
    array(nd::ApposeArray) -> Array

An `Array` of size `reverse(nd.shape)` viewing the memory of `nd`.
No data is copied. The array keeps the shared memory mapped for as long
as it is reachable.
"""
function array(nd::ApposeArray)
    T = _julia_type(nd.dtype)
    dims = Tuple(reverse(nd.shape))
    n = prod(dims) * sizeof(T)
    n <= length(nd.shm.data) ||
        throw(ArgumentError("Shared memory ($(length(nd.shm.data)) bytes) too small for $(nd.dtype) array of shape $(nd.shape)"))
    A = unsafe_wrap(Array, Ptr{T}(pointer(nd.shm.data)), dims)
    token = Ref(nd)
    lock(() -> push!(_ARRAY_OWNERS, token), _ARRAY_OWNERS_LOCK)
    finalizer(_OwnerRelease(token), A)
    return A
end

dispose!(nd::ApposeArray) = dispose!(nd.shm)

"The name the other Appose languages give [`ApposeArray`](@ref)."
const NDArray = ApposeArray

Base.show(io::IO, nd::ApposeArray) =
    print(io, "ApposeArray(dtype=\"", nd.dtype, "\", shape=", nd.shape, ", shm=\"", nd.shm.name, "\" (", nd.shm.rsize, "))")

## Wire encoding and decoding of values passed between service and worker.

"""
    encode(value, exporter=nothing)

Convert a value into something `JSON.json` can write, representing
[`SharedMemory`](@ref) and [`ApposeArray`](@ref) as Appose objects. A value that
JSON cannot represent natively (a function, a module, an arbitrary struct) is
passed to `exporter`, if there is one, which returns a reference to it.
"""
encode(x, exporter=nothing) = (exporter === nothing || _json_native(x)) ? x : exporter(x)
# A service is an AbstractDict of the worker's variables, but passed to the other side it is
# a connection: export it as a reference, rather than copying the worker's variables.
encode(x::AbstractService, exporter=nothing) = exporter === nothing ? x : exporter(x)
encode(x::AbstractDict, exporter=nothing) =
    Dict{String, Any}(string(k) => encode(v, exporter) for (k, v) in x)
encode(x::Union{AbstractVector, Tuple}, exporter=nothing) = Any[encode(v, exporter) for v in x]
encode(shm::SharedMemory, exporter=nothing) =
    Dict{String, Any}("appose_type" => "shm", "name" => shm.name, "rsize" => shm.rsize)
encode(nd::ApposeArray, exporter=nothing) =
    Dict{String, Any}("appose_type" => "ndarray", "dtype" => nd.dtype,
                      "shape" => nd.shape, "shm" => encode(nd.shm))

# Values JSON writes as themselves, rather than needing to be exported.
_json_native(x) = x isa Union{Nothing, Missing, Bool, Number, AbstractString, Symbol, Char, Enum,
                              AbstractDict, AbstractArray, Tuple, NamedTuple}

"""
    decode(value, context=nothing)

Inverse of [`encode`](@ref): replace Appose objects in parsed JSON with
[`SharedMemory`](@ref) and [`ApposeArray`](@ref). With a `context`, a reference to
an object that the other side exported is resolved too: for a [`Service`](@ref),
a reference to one of its exports becomes that object again, and a reference to
an object in the worker becomes a [`proxy`](@ref) of it (when the service has a
[`ScriptSyntax`](@ref); otherwise the reference is left as it is).
"""
decode(x, context=nothing) = x
decode(x::AbstractVector, context=nothing) = Any[decode(v, context) for v in x]
function decode(x::AbstractDict, context=nothing)
    atype = get(x, "appose_type", nothing)
    if atype == "shm"
        return SharedMemory(name=x["name"], rsize=x["rsize"])
    elseif atype == "ndarray"
        return ApposeArray(x["dtype"], collect(Int, x["shape"]); shm=decode(x["shm"]))
    elseif atype == "service_object" && _resolves_service_objects(context)
        return _service_object(context, x["var_name"])
    elseif atype == "worker_object" && _resolves_worker_objects(context)
        return _worker_object(context, x["var_name"])
    end
    return Dict{String, Any}(String(k) => decode(v, context) for (k, v) in x)
end

# What a decoding context can resolve. Services and workers add methods.
_resolves_service_objects(::Any) = false
_resolves_worker_objects(::Any) = false
