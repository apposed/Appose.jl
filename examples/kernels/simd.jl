# y .= a .* x .+ y, vectorized on the CPU with SIMD.jl.
#
# The worker runs this script as a task. `a`, `x` and `y` are its inputs:
# `x` and `y` arrive as ApposeArrays, handles on memory shared with the caller,
# and `array` makes a Julia Array that views that memory without copying. So
# writing into `ys` below changes the caller's `y` directly.
using SIMD

xs, ys, a = array(x), array(y), Float32(a)

const N = 8                         # lanes per vector: 8 x Float32 is one 256-bit register
n = length(xs)
@inbounds for i in 1:N:(n - N + 1)
    vx = xs[VecRange{N}(i)]         # load N consecutive elements as one Vec{8, Float32}
    vy = ys[VecRange{N}(i)]
    ys[VecRange{N}(i)] = a * vx + vy
end
@inbounds for i in (n - n % N + 1):n   # the last n % N elements, one at a time
    ys[i] += a * xs[i]
end
nothing                             # no result: the output is the shared memory itself
