# y .= a .* x .+ y as a KernelAbstractions.jl kernel.
#
# The same kernel runs on any backend. Here it uses the CPU; to use a GPU, change
# `backend` to MetalBackend() (after `using Metal`) or CUDABackend() (after
# `using CUDA`), as in metal.jl and cuda.jl. `x`, `y` and `a` are task inputs, and
# `array` views the shared memory of an ApposeArray as a Julia Array.
using KernelAbstractions

@kernel function saxpy!(y, @Const(x), a)
    i = @index(Global)
    @inbounds y[i] += a * x[i]
end

xs, ys, a = array(x), array(y), Float32(a)
backend = CPU()

# allocate + copyto! moves data to wherever the backend computes: a no-op copy on the
# CPU, an upload on a GPU.
dx = KernelAbstractions.allocate(backend, Float32, length(xs)); copyto!(dx, xs)
dy = KernelAbstractions.allocate(backend, Float32, length(ys)); copyto!(dy, ys)

saxpy!(backend, 256)(dy, dx, a; ndrange=length(dy))
KernelAbstractions.synchronize(backend)

copyto!(ys, dy)                     # write the result back into the caller's shared memory
nothing
