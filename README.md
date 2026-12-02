# Appose.jl

[![CI](https://github.com/apposed/Appose.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/apposed/Appose.jl/actions/workflows/CI.yml)
[![Documentation](https://img.shields.io/badge/docs-dev-blue.svg)](https://apposed.github.io/Appose.jl)

|   |   |
|---|---|
| 🔨 | **Build environments** based on community standards ([pixi](https://pixi.sh)) |
| 💻 | **Run scripts** in those environments as worker processes |
| 🧠 | **Share memory** between processes to avoid copying data |

## What is Appose?

Appose is a library for interprocess cooperation with shared memory.
The guiding principles are *simplicity* and *efficiency*.

Appose was written to enable **easy execution of Python-based deep learning
from other languages without copying tensors**, but its utility extends beyond
that. The steps for using Appose are:

* Build an Environment with the dependencies you need.
* Create a Service linked to a *worker*, which runs in its own process.
* Execute scripts on the worker by launching Tasks.
* Receive status updates from the task asynchronously via callbacks.

For more about Appose as a whole, see https://apposed.org.

## What is this project?

This is the **Julia implementation of Appose**. It is a client: it builds
environments and drives Appose workers, such as the Python worker provided by
the [`appose`](https://github.com/apposed/appose-python) package. It is also a
worker: `julia_worker()` runs Julia scripts as tasks, for services in any language.

## How do I use it?

Install the package, from the Julia package manager:

```julia-repl
pkg> add https://github.com/apposed/Appose.jl
```

Workers run in separate processes inside an *environment*. Appose.jl builds
environments with [pixi](https://pixi.sh) (a pixi binary is provided by
`pixi_jll`, so nothing else needs installing; or have Appose download and update
one with `pixi_tool!`), or uses one you already have.

## Examples

Here is a minimal example for calling into Python from Julia:

```julia
using Appose
using Appose: array, build, call, conda!, dispose!, is_finished, name!, python

b = Appose.pixi()
name!(b, "demo")                          # lives under ~/.local/share/appose/demo
conda!(b, "python>=3.10", "numpy")        # appose itself is added automatically
env = build(b)                            # builds once, then reuses the environment

svc = python(env)
t = wait_for(task(svc, "5 + 6"))
result(t)                                 # 11
close!(svc)
```

Here is an example using a few more of Appose's features, with progress
updates and cancelation:

```julia
using Appose
using Appose: array, build, call, conda!, dispose!, is_finished, name!, python

golden_ratio = """
# Approximate the golden ratio using the Fibonacci sequence.
previous, current = 0, 1
for i in range(iterations):
    if task.cancel_requested:
        task.cancel()
        break
    task.update(None, i, iterations)
    previous, current = current, current + previous
task.outputs["numer"] = current
task.outputs["denom"] = previous
"""

svc = python(env)
t = task(svc, golden_ratio; inputs=Dict("iterations" => 90))

listen!(t) do event
    if event.response_type == Appose.UPDATE
        println("Progress $(event.current)/$(event.maximum)")
    elseif event.response_type == Appose.COMPLETION
        numer, denom = t.outputs["numer"], t.outputs["denom"]
        println("Task complete. Result: $numer/$denom =~ $(numer / denom)")
    elseif event.response_type == Appose.CANCELATION
        println("Task canceled")
    elseif event.response_type == Appose.FAILURE
        println("Task failed: $(t.error)")
    end
end

start!(t)
sleep(1)
is_finished(t.status) || cancel!(t)   # taking too long; ask the worker to stop
wait_for(t)                           # throws TaskException on failure or cancelation
```

### Sharing memory

An `ApposeArray` lives in shared memory, so Julia and Python work on the same
bytes: nothing is copied in either direction. Shapes follow NumPy's C order,
which is the reverse of Julia's `size`, so a Julia `(4, 3)` array is a NumPy
`(3, 4)` array with no transposition.

```julia
A = rand(Float32, 4, 3)
nd = ApposeArray(A)                           # copies A into new shared memory

t = wait_for(task(svc, """
    a = image.ndarray()
    a *= 2                                # modifies the Julia array's memory in place
    task.outputs["mean"] = float(a.mean())
    """; inputs=Dict("image" => nd)))

array(nd) ≈ 2A                            # true: a Julia Array viewing the same memory
dispose!(nd)
```

Arrays created by the worker arrive the same way: `array(t.outputs["result"])`.

### Variables, calls and proxies

```julia
put_var(svc, "answer", 42)                # set and export a variable in the worker
get_var(svc, "answer")                    # 42
call(svc, "max", 3, 9, 4)                 # 9

wait_for(task(svc, """
    class Counter:
        total = 0
        def add(self, n):
            self.total += n
            return self.total
    task.export(counter=Counter())
    """))

counter = proxy(svc, "counter")
counter.add(5)                            # 5; runs as a task in the worker
fetch(counter.total)                      # 5
```

Of course, the above examples could have been done all in one language. But
hopefully they hint at the possibilities of easy cross-language integration.

## Status

This table compares Appose.jl with the reference [appose-python](https://github.com/apposed/appose-python).
CI runs the test suite against appose-python's `main` branch as well as the released `appose`,
so the features marked as needing a newer worker are checked against a real one.

| Feature | Status |
|---|---|
| Tasks: inputs, outputs, listeners, progress, cancel, `queue="main"` | ✅ |
| Services: start, `close!`, `kill!`, `wait_for`, exit codes, debug output, crash reports | ✅ |
| Shared memory: `SharedMemory`, `ApposeArray` on Linux, macOS and Windows | ✅ |
| `get_var`, `put_var`, `call`, proxies (Python and Groovy syntax) | ✅ |
| Environments: pixi builder, `wrap`, named sub-environments, lazy environments | ✅ |
| `python`, `groovy`, `java` and generic `service` launchers | ✅ |
| `uv` and `mamba` builders | 🚫 Non-goal: pixi installs both conda and PyPI packages, and `wrap` accepts existing conda, mamba, uv and venv environments |
| Downloading or updating build tools | ✅ `pixi_tool!(b)` downloads pixi and updates it daily; `pixi_jll` is the default |
| Service `init!` script | ✅ needs a worker that supports it, such as appose-python 0.13 |
| Handshake and version check (`HELLO`) | ✅ incompatible workers are rejected; `APPOSE_SKIP_VERSION_CHECK=1` skips the check |
| Calls from the worker into the service (exports, `CALL`/`REPLY`) | ✅ functions, modules and structs passed as inputs; needs a worker that supports `CALL` |
| Libraries (`import_library!`) and `ResidentWorker` | ✅ libraries need a worker that supports them |
| Julia worker (`julia_worker()` runs Julia scripts as the worker) | ✅ no libraries |

## Issue tracker

All implementations of Appose use the same issue tracker:

https://github.com/apposed/appose/issues
