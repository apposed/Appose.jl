# Kernel examples

Each script in `kernels/` computes `y .= a .* x .+ y` (a SAXPY) on a Julia worker,
with a different tool:

| Kernel | Runs on | Tool |
| --- | --- | --- |
| `kernels/simd.jl` | CPU | [SIMD.jl](https://github.com/eschnett/SIMD.jl), explicit vector registers |
| `kernels/kernelabstractions.jl` | CPU here; any backend | [KernelAbstractions.jl](https://github.com/JuliaGPU/KernelAbstractions.jl), one kernel for CPU and GPUs |
| `kernels/metal.jl` | Apple GPU | [Metal.jl](https://github.com/JuliaGPU/Metal.jl) |
| `kernels/cuda.jl` | NVIDIA GPU | [CUDA.jl](https://github.com/JuliaGPU/CUDA.jl) |

`x` and `y` are **shared memory**: the caller creates them, the worker's kernel
reads `x` and writes `y` in place, and the caller sees the result without any
copy through the pipe. The caller can be Python or Julia, and the kernel is
the same either way:

```
python examples/call_python.py simd              # a Python caller (needs appose and numpy)
julia --project=examples examples/call_julia.jl simd   # a Julia caller
```

Replace `simd` with `kernelabstractions`, `metal` or `cuda`. Each prints `ok` when
the worker's result matches the expected one.

## Setup

```
julia --project=examples -e 'using Pkg; Pkg.instantiate()'
```

The environment includes every kernel package, since the worker loads only
the one its script names. `Metal.jl` and `CUDA.jl` install everywhere but only
work with the matching GPU.

## Status

`simd`, `kernelabstractions` and `metal` were run, from both callers, on an
Apple M1 Max. `cuda.jl` has not been run, since it needs an NVIDIA GPU; it
parses, and follows CUDA.jl's documented API.
