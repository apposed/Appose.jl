# y .= a .* x .+ y on an Apple GPU with Metal.jl.
using Metal

xs, ys, a = array(x), array(y), Float32(a)

dx = MtlArray(xs)                   # upload to the GPU
dy = MtlArray(ys)

# A broadcast compiles to a GPU kernel...
dy .= a .* dx .+ dy

# ...or write the kernel yourself. This one does the same again, so the final
# y is y0 + 2a x.
function saxpy!(y, x, a)
    i = thread_position_in_grid_1d()
    if i <= length(y)
        @inbounds y[i] += a * x[i]
    end
    return
end
@metal threads=256 groups=cld(length(dy), 256) saxpy!(dy, dx, a)

copyto!(ys, dy)                     # download into the caller's shared memory
nothing
