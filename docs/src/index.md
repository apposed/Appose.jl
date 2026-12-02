```@meta
CurrentModule = Appose
```

# Appose.jl

Appose is a library for interprocess cooperation with shared memory. The
guiding principles are *simplicity* and *efficiency*. Appose.jl is the
[Julia implementation](https://github.com/apposed/Appose.jl); see
[apposed.org](https://apposed.org) for Appose as a whole.

The steps for using Appose are:

1. **Build an [`Environment`](@ref)** with the dependencies you need.
2. **Create a [`Service`](@ref)** linked to a *worker*, which runs in its own process.
3. **Execute scripts** on the worker by creating [`task`](@ref)s.
4. **Receive status updates** from the task asynchronously via callbacks ([`listen!`](@ref)).

```julia
using Appose
using Appose: build, conda!, name!, python      # not exported by default

b = Appose.pixi()
name!(b, "demo")
conda!(b, "python>=3.10", "numpy")
env = build(b)

svc = python(env)
t = wait_for(task(svc, "5 + 6"))
result(t)          # 11
close!(svc)
```

Continue with the [Guide](guide.md) for tasks, events, shared memory and
more, see the [Worker protocol](protocol.md) for what Appose workers speak, or
look things up in the [API reference](api.md).

Appose.jl is a client. It does not run Julia scripts as a worker; workers are
provided by other Appose implementations, such as the
[`appose`](https://github.com/apposed/appose-python) Python package.
