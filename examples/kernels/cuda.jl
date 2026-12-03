# y .= a .* x .+ y on an NVIDIA GPU with CUDA.jl.
using CUDA

xs, ys, a = array(x), array(y), Float32(a)

dx = CuArray(xs)                    # upload to the GPU
dy = CuArray(ys)

# A broadcast compiles to a GPU kernel...
dy .= a .* dx .+ dy

# ...or write the kernel yourself. This one does the same again, so the final
# y is y0 + 2a x.
function saxpy!(y, x, a)
    i = threadIdx().x + (blockIdx().x - 1) * blockDim().x
    if i <= length(y)
        @inbounds y[i] += a * x[i]
    end
    return
end
@cuda threads=256 blocks=cld(length(dy), 256) saxpy!(dy, dx, a)

copyto!(ys, dy)                     # download into the caller's shared memory
CUDA.synchronize()
nothing
