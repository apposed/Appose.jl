# Run one of the kernels in kernels/ on a Julia worker, from Julia.
#
#     julia --project=examples examples/call_julia.jl simd
#
# The kernel is one of: simd, kernelabstractions, metal, cuda.
using Appose
using Appose: array, dispose!       # public, but not exported

kernel = get(ARGS, 1, "simd")
script = read(joinpath(@__DIR__, "kernels", kernel * ".jl"), String)
n = 1_000_003                       # not a multiple of the vector width, on purpose
a = 2f0

x = ApposeArray(rand(Float32, n))   # shared memory, copied from a Julia Array
y = ApposeArray(rand(Float32, n))
y0 = copy(array(y))

# The worker is another Julia process, using this folder's project so that it can
# load the GPU packages.
open(julia_worker(project=@__DIR__)) do svc
    wait_for(task(svc, script; a, x, y))   # waits, and throws if the kernel fails
end

# The worker wrote into y's shared memory, so the result is already here.
expected = kernel in ("metal", "cuda") ? y0 .+ 2a .* array(x) : y0 .+ a .* array(x)
println(kernel, ": ", isapprox(array(y), expected; rtol=1e-5) ? "ok" : "WRONG")
dispose!(x); dispose!(y)
