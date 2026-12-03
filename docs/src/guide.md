```@meta
CurrentModule = Appose
```

# Guide

## Environments

An [`Environment`](@ref) is where a worker runs: a directory, the places to
find executables, and the environment variables to give the worker. Get one
by building it, or by wrapping a directory you already have.

### Building with pixi

[`PixiBuilder`](@ref) builds with [pixi](https://pixi.sh), using the binary
from `pixi_jll`. Configure it with chainable `!` functions, then [`build`](@ref):

Appose exports only its everyday names. The rest, such as the builder functions, is
reached as `Appose.name`, or imported as in the examples here.

```julia
using Appose
using Appose: LazyEnvironment, PixiTool, array, build, call, channels!, conda!, debug!,
    environment, groovy, import_library!, init!, java, name!, pixi_tool!, pypi!,
    python, service, wrap

b = Appose.pixi()
name!(b, "my-env")                       # a directory under appose_envs_dir()
conda!(b, "python>=3.10", "numpy")       # conda packages
pypi!(b, "requests")                     # PyPI packages
channels!(b, "conda-forge")
env = build(b)
```

Programmatic builds add the `appose` conda package automatically, so the
environment can run Python workers.

By default pixi comes from `pixi_jll`, a fixed version that needs no network to install.
To have Appose download pixi and keep it up to date instead, as the other Appose
implementations do, give the builder a [`PixiTool`](@ref):

```julia
pixi_tool!(b)                            # pixi under appose_envs_dir()/.pixi/bin
pixi_tool!(b, PixiTool("/opt/tools"))    # or in a directory of your choosing
env = build(b)                           # the first build downloads pixi, if missing
```

The download reports progress to [`subscribe_progress!`](@ref) subscribers. At most once a day,
[`self_update!`](@ref) checks for a newer release (`pixi self-update`), and it always
brings pixi up to at least `Appose.PIXI_VERSION`. A failed update, such as when you are offline,
is a warning, and the build carries on with the installed pixi. Set `APPOSE_PIXI_AUTO_UPDATE=false`,
or `APPOSE_TOOL_AUTO_UPDATE=false` for all tools, to turn the daily check off. You can
also call [`install!`](@ref), [`tool_version`](@ref) and [`is_installed`](@ref) on a tool yourself.
Unpacking uses the system `tar`.

Alternatively, declare the environment in a configuration file (`pixi.toml`,
`pyproject.toml` or `environment.yml`) from a path, a URL, or text:

```julia
env = build(Appose.pixi("path/to/pixi.toml"))
env = build(Appose.pixi("https://example.org/pixi.toml"))
env = build(Appose.content(read("environment.yml", String)))
```

Environments live under [`appose_envs_dir`](@ref), which is
`~/.local/share/appose` unless `APPOSE_ENVS_DIR` is set.

Appose records how an environment was built in `appose.json`. [`status`](@ref)
compares that record with the builder's configuration and returns an
[`EnvStatus`](@ref):

| Status | Meaning |
|---|---|
| `MISSING` | No environment at the target location. |
| `INCOMPATIBLE` | An environment of a different type is there (say, conda for a pixi builder). |
| `EXTERNAL` | An environment exists, but Appose did not build it. |
| `STALE` | Built by Appose, but the configuration has changed since. |
| `CURRENT` | Built by Appose and up to date. |

[`build`](@ref) does no package management for a `CURRENT` environment, so
calling it every time is cheap. [`rebuild`](@ref) starts over, and
[`delete`](@ref) removes the directory.

### Wrapping an existing environment

[`wrap`](@ref) turns a directory into an environment, detecting a pixi
project or a plain conda or virtual environment:

```julia
env = wrap("/path/to/environment")
```

!!! note "Other environment managers"
    Appose.jl builds environments with pixi only. pixi installs both conda and
    PyPI packages (`conda!` and `pypi!`), so separate `uv` and `mamba` builders
    are not planned. An environment made by uv, mamba, conda or `venv` can still
    be used: `wrap` accepts its directory.

### Named sub-environments and lazy builds

A pixi project can declare several environments. [`activate`](@ref) targets
one of them: `activate(env, "gpu")`.

A [`LazyEnvironment`](@ref) builds on first use, once, and can report
progress to a [`BuildListener`](@ref).

## Services

A [`Service`](@ref) links your program to a worker process. Environments
create them:

```julia
svc = python(env)                      # a Python worker (needs the appose package)
svc = groovy(env; jvm_args=["-Xmx4g"]) # a Groovy worker
svc = java(env, "com.example.Worker")  # any JVM worker
svc = julia_worker(env)                # a Julia worker, running the environment's own julia
svc = service(env, ["myworker"], "--flag")  # anything speaking the Appose protocol
```

An environment can provide Julia itself, which pins its version and lets a service
use a different Julia from yours. Two conda channels have it: `conda-forge`, which
builds Julia mostly from source, and [`julia-forge`](https://prefix.dev/channels/julia-forge),
which repackages the official binaries for Linux, macOS and Windows:

```julia
b = Appose.pixi()
Appose.channels!(b, "julia-forge")     # or leave the default conda-forge
Appose.conda!(b, "julia")
env = Appose.build(b)
svc = julia_worker(env)                # needs Appose.jl in its project; see julia_worker
```

[`python(env, args...)`](@ref python) with arguments instead launches Python
with those arguments, for things like `python(env, "-m", "pip", "install", "x")`.

A service follows the usual open and close protocol: [`open`](@ref Base.open(::Appose.Service))
starts the worker, [`isopen`](@ref Base.isopen(::Appose.Service)) says whether it is running,
and [`close`](@ref Base.close(::Appose.Service)) shuts it down. With a function,
`open` closes the service for you, even if the function throws:

```julia
open(julia_worker(); timeout=30) do svc
    fetch(task(svc, "5 + 6"))     # 11
end                               # the worker is closed here
```

A service starts its worker when you create the first task. Call
[`start!`](@ref) to start earlier, after registering a [`debug!`](@ref)
callback so no event is missed:

```julia
svc = debug!(python(env), println)
start!(svc)
```

Other configuration, before starting: [`env!`](@ref) sets environment
variables for the worker (`nothing` unsets one), and [`init!`](@ref)
registers a script to run as the worker starts up.

### Shutting down

[`close`](@ref Base.close(::Appose.Service)) closes the worker's input: it finishes pending tasks and
exits, and no new task can start. With a `timeout` it also waits, and kills
the worker if it overstays. [`kill!`](@ref) stops the worker and everything
it started at once; pending tasks then report `CRASHED`. A service still
running when Julia exits is closed, and killed after `Appose.exit_timeout[]`
seconds.

```julia
close(svc; timeout=30)    # returns the worker's exit code
```

[`is_alive`](@ref), [`returncode`](@ref), [`wait_for(svc)`](@ref wait_for(::Service)),
[`error_lines`](@ref) (what the worker wrote to stderr) and
[`invalid_lines`](@ref) (stdout lines that were not Appose responses) help
when a worker misbehaves.

## Tasks

A task runs a script on the worker. Keyword arguments become variables in the
script; results come back in `outputs`:

```julia
t = task(svc, "task.outputs['sum'] = a + b"; a=2, b=3)
wait_for(t)
t.outputs["sum"]      # 5
```

`queue` is the only keyword with a meaning of its own (`queue="main"` runs the
task on the worker's main thread). For an input that is called `queue`, or whose
name is not a valid Julia keyword, or inputs you already hold in a dictionary,
pass `inputs=Dict("name" => value)`, which is merged with the keywords.

A script ending in an expression returns its value as [`result`](@ref):

```julia
result(wait_for(task(svc, "5 + 6")))    # 11
```

[`wait_for`](@ref) starts the task if needed and throws a
[`TaskException`](@ref) if the task failed, was canceled or crashed. The
exception carries the task, and `t.error` holds the worker's traceback.

### Like a `Base.Task`

An `Appose.Task` also answers to the `Base.Task` interface: `schedule`, `wait`,
`fetch`, `istaskdone`, `istaskstarted` and `istaskfailed`. [`@appose`](@ref) creates and
starts one in a single step, like `Threads.@spawn`, passing `$`-interpolated
values as inputs:

```julia
svc = julia_worker()
n = 10
fetch(@appose svc sum(1:$n))    # 55
```

### String macros for foreign code

`python"..."`, `groovy"..."` and `julia"..."` run a script written in another
language on a worker. Each starts a task and returns it, so the result is not
waited for until you [`fetch`](@ref) (or [`wait`](@ref)) the task, and you can
[`cancel!`](@ref) it or add [`listen!`](@ref) callbacks like any other task.

```julia
svc = Appose.python(env)      # a worker; see "Workers" above

# Name the worker with the suffix: the text right after the closing quote is
# the name of a variable in your code.
t = python"5 + 6"svc          # starts the task, returns at once
fetch(t)                      # 11: waits, then gives the script's final expression

# Julia values can be passed in with $. They travel as task inputs, so they are
# values in the worker, not text pasted into the script.
n = 3
fetch(python"sum(range($n))"svc)           # 3
fetch(python"[$n] * 2"svc)                 # [3, 3]: n is sent as a number, not as "3"

# A more complex Julia expression goes in $( ), and is evaluated in your code.
xs = [1, 2, 3]
fetch(python"sum($(xs .* 2))"svc)          # 12: the worker receives [2, 4, 6]

# $$ is a literal $, for scripts that need one.
fetch(python"'price: $$5'"svc)             # "price: $5"
```

`$` is replaced by the name of a variable that holds the value, so it belongs
where the script's language expects an expression. Inside a quoted string of
the script it is not interpolated as it would be in a Julia string: the
script's string would contain the variable's name, not the value. Build the
string in the script's own way instead:

```julia
python"'n is $n'"svc                       # wrong: the string is "n is _appose_in1"
fetch(python"f'n is {$n}'"svc)             # "n is 3": an f-string evaluates the variable
fetch(python"'n is ' + str($n)"svc)        # "n is 3"
fetch(julia"string(\"n is \", $n)"svc)     # "n is 3"
```

The script is in the worker's own language, and the macro name must agree: a
`python"..."` script given to a worker running Groovy throws an
`ArgumentError` instead of being sent. The macros do not parse the script, so
syntax errors in it surface as a failed task when you `fetch` it:

```julia
fetch(python"1 +"svc)          # throws TaskException; the worker's traceback is in t.error
python"1 + 1"groovy_service    # throws ArgumentError: a python script for a groovy worker
```

#### Multiline scripts

Use a triple-quoted string for more than one line. Julia strips the common
leading indentation, which matters for Python, so the script can be indented
to match your code. As in any script, the value of the last expression is the
result:

```julia
n = 3
t = python"""
    import math

    def hypotenuse(a, b):
        return math.sqrt(a**2 + b**2)

    hypotenuse($n, $(n + 1))        # the last expression is the result
    """svc
fetch(t)                            # 5.0
```

A script can also return several outputs, rather than one result, by writing
to `task.outputs`:

```julia
t = python"""
    task.outputs["total"] = $n * 10
    task.outputs["label"] = "tens"
    """svc
wait(t)                             # no result, so wait rather than fetch
t.outputs                           # Dict("total" => 30, "label" => "tens")
```

The macros start the task immediately, and [`listen!`](@ref) needs a task that
has not started. To follow progress updates, build the task with [`task`](@ref)
and give it the same script, then start it yourself:

```julia
t = task(svc, "for i in range(3): task.update(f'step {i}', i, 3)")
listen!(t) do event
    event.response_type == Appose.UPDATE && println(event.message)
end
fetch(start!(t))                    # prints step 0, step 1, step 2
```

#### Using a current worker

Naming the worker on every script gets repetitive. [`with_worker`](@ref) sets a
current worker for a block of code, and macros with no suffix use it. The
setting is scoped to the block, and to tasks started inside it. It is not global,
so another thread or later code is unaffected:

```julia
with_worker(svc) do
    a = fetch(python"$n + 1")             # no suffix: runs on svc
    b = fetch(python"$n * 2")
    (a, b)                                # (4, 6)
end

python"1 + 1"                             # outside the block: ArgumentError, no current worker
```

Blocks nest, and the innermost worker wins, which lets you mix workers:

```julia
with_worker(py_worker) do
    x = fetch(python"[1, 2, 3]")
    with_worker(jl_worker) do
        fetch(julia"sum($x)")              # 6: Python's list, summed by Julia
    end
end
```

#### Julia code for a Julia worker

For a [`julia_worker`](@ref), `julia"..."` takes Julia source, and
[`@appose`](@ref) takes a Julia expression directly, so it is highlighted and
checked as code in your editor. They do the same thing:

```julia
jl = julia_worker()
n = 10
fetch(julia"sum(1:$n)"jl)                  # 55: a script in a string
fetch(@appose jl sum(1:$n))                # 55: the same, as an expression
fetch(@appose jl begin                      # several lines, as a begin block
    squares = [i^2 for i in 1:$n]
    sum(squares)
end)                                        # 385
```

The code runs in the worker, not in your session: it sees the worker's
globals, not your variables, except the values you interpolate with `$`.
Both forms also work with [`with_worker`](@ref), and `@appose` with no worker
uses the current one:

```julia
with_worker(jl) do
    fetch(@appose $n * 2)                  # 20
end
```

### Events

[`listen!`](@ref) registers a callback, called with a [`TaskEvent`](@ref)
whenever the worker reports on the task. Add listeners before the task starts.
Scripts report progress with `task.update(message, current, maximum)`:

```julia
t = task(svc, "for i in range(3): task.update('step', i, 3)")
listen!(t) do event
    event.response_type == Appose.UPDATE && println(event.message, " ", event.current, "/", event.maximum)
end
wait_for(t)
```

### Cancelation

[`cancel!`](@ref) asks the worker to cancel. The script decides how to
respond, by checking `task.cancel_requested` and calling `task.cancel()`:

```julia
t = task(svc, """
import time
while not task.cancel_requested:
    time.sleep(0.01)
task.cancel()
""")
start!(t)
cancel!(t)
wait_for(t)    # throws TaskException; t.status == CANCELED
```

### Task status

`t.status` is a [`TaskStatus`](@ref): `INITIAL`, `QUEUED`, `RUNNING`, and the
finished states `COMPLETE`, `CANCELED`, `FAILED` and `CRASHED`.
[`is_finished`](@ref) and [`is_error`](@ref) classify them.

### The main thread

Some libraries insist on running on the worker's main thread. Pass
`queue="main"` to [`task`](@ref) to run there.

## Shared memory

[`SharedMemory`](@ref) is a block of memory shared by processes, and
[`ApposeArray`](@ref) is an array stored in one. Both work on Linux, macOS and
Windows, and both can be sent to and received from workers as task inputs
and outputs.

```julia
A = rand(Float32, 4, 3)
nd = ApposeArray(A)            # new shared memory, holding a copy of A
B = array(nd)              # a Julia Array viewing it: no copy
```

Shapes follow NumPy's C order, the reverse of Julia's `size`:
`nd.shape == [3, 4]` for a `(4, 3)` Julia array. This is what lets Julia and
NumPy share memory without transposing.

Arrays the worker creates arrive as `ApposeArray`s in `outputs`; use
[`array`](@ref) to view them. Call [`dispose!`](@ref) on blocks you created
when you are done: on Linux and macOS this removes them from the system,
while on Windows a block disappears when no process has it any more.

!!! note "Windows"
    A Windows shared memory block exists only while some process holds it
    open. A worker must therefore keep the blocks it creates alive until
    Julia has attached to them.

## Variables, calls and proxies

These need a [`ScriptSyntax`](@ref) on the service, which [`python`](@ref) and
[`groovy`](@ref) set up; use [`syntax!`](@ref) for custom workers.

[`put_var`](@ref) sets a variable in the worker and exports it so later tasks
see it. [`get_var`](@ref) reads one. [`call`](@ref) calls a function:

```julia
put_var(svc, "answer", 42)
get_var(svc, "answer")        # 42
call(svc, "max", 3, 9, 4)     # 9
```

### The service as a dictionary

A service is also an `AbstractDict{String, Any}` over the worker's exported
variables, so the usual dictionary syntax does the same as `put_var` and `get_var`:

```julia
svc["answer"] = 42                     # put_var(svc, "answer", 42)
svc["answer"]                          # get_var(svc, "answer"): 42
svc["missing"]                         # throws KeyError: the worker has no such variable

haskey(svc, "answer")                  # true
get(svc, "missing", 0)                 # 0: the default, when the worker has no such variable
get(() -> 0, svc, "missing")           # 0: or a function that makes the default, run only if needed
get!(svc, "counter", 0)                # 0: and now the worker has counter = 0
get(svc, "point.x", nothing)           # a dotted path reads an attribute of a variable

# A task sees exported variables as globals, so both sides share them:
fetch(task(svc, "answer + counter"))   # 42
svc["total"] = fetch(task(svc, "answer * 2"))
```

The variables can be listed and iterated, as with any dictionary:

```julia
keys(svc)                              # ["answer", "counter", "total"], sorted
length(svc)                            # 3
for (name, value) in svc               # fetches each value from the worker
    println(name, " = ", value)
end
Dict(svc)                              # a Julia Dict with all of them
```

Keep in mind how this differs from a `Dict` in your own process:

- Every operation is a task, so it takes a round trip to the worker, and
  iterating fetches every value. For one variable, index it rather than
  collecting the whole dictionary.
- Only *exported* variables are listed: those set with `svc[name] = value` or
  `put_var`, or exported by a script with `task.export`. A name that a script
  merely assigns lasts only for that task: it is not listed, and `svc[name]`,
  `haskey` and `get` do not see it. The same goes for the worker language's
  builtins: `haskey(svc, "len")` is false on a Python worker.
- Listing needs a script syntax that can do it. Python and Julia workers can;
  a Groovy worker cannot, so `keys(svc)` throws an `ArgumentError` there, though
  indexing, `haskey` and `get` still work.
- Only a variable or attribute that does not exist counts as missing. If a
  value exists but computing it fails, as when a property getter of an object
  in the worker raises an error, `svc[name]`, `get`, `haskey` and `get!` throw
  a `TaskException` with the worker's error, rather than reporting the name as
  missing. Crashes and cancelations are thrown in the same way.
- There is no `delete!`, and a service is never copied or compared by its
  contents: `==` and `hash` use identity, so putting a service in a `Set`
  or as a key does not contact the worker.

A [`proxy`](@ref) stands for an object in the worker, which must be exported
with `task.export`. Method calls and attribute reads run as tasks:

```julia
wait_for(task(svc, """
    class Counter:
        total = 0
        def add(self, n):
            self.total += n
            return self.total
    task.export(counter=Counter())
    """))

counter = proxy(svc, "counter")
counter.add(5)             # calls the method
fetch(counter.total)       # reads the attribute
propertynames(counter)     # lists the attributes
```

Arguments and results must be JSON-serializable, an `ApposeArray` or a
`SharedMemory`; a proxy cannot return live references to other worker objects.

## Kernels in a Julia worker

A Julia worker can run compute kernels on data it shares with the caller, with no
copy through the pipe. The caller allocates [`ApposeArray`](@ref)s, which are shared
memory; the worker views them with `array`, computes, and writes the result in place.
The caller can be in any language. This Python caller runs the kernel script
`kernel.jl` on a Julia worker:

```python
import numpy as np
import appose
from appose.service import TaskStatus

# A Julia worker is any process that speaks the Appose protocol, so this runs
# Julia with a project that has Appose.jl and the packages the kernel loads.
service = appose.system(".").service(["julia"], "--threads=auto,1", "--project=examples",
                                     "-e", "using Appose; Appose.run_worker()")

# NumPy arrays that live in shared memory.
with appose.NDArray("float32", [1_000_003]) as x, appose.NDArray("float32", [1_000_003]) as y:
    x.ndarray()[:] = np.random.rand(1_000_003)
    y.ndarray()[:] = 0
    task = service.task(open("kernel.jl").read(), inputs={"a": 2.0, "x": x, "y": y})
    task.wait_for()                    # does not raise: check the status
    assert task.status == TaskStatus.COMPLETE, task.error
    print(y.ndarray()[:3])             # the worker wrote into y: no copy came back
service.close()
```

From Julia, the same is a few lines. The kernel script is a task script, so it is
sent as text, and the worker runs it with `a`, `x` and `y` as globals:

```julia
using Appose
using Appose: array

x = ApposeArray(rand(Float32, 1_000_003))      # shared memory, filled from a Julia array
y = ApposeArray(zeros(Float32, 1_000_003))

open(julia_worker(project="examples")) do svc  # a Julia worker with the kernel packages
    wait_for(task(svc, read("kernel.jl", String); a=2f0, x, y))
end
array(y)[1:3]                                  # the worker's result, already here
```

The kernel itself, in `kernel.jl`, is ordinary Julia. This one vectorizes with
[SIMD.jl](https://github.com/eschnett/SIMD.jl):

```julia
using SIMD

xs, ys, a = array(x), array(y), Float32(a)   # array: a Julia Array viewing the shared memory
n = length(xs)
@inbounds for i in 1:8:(n - 7)
    ys[VecRange{8}(i)] = a * xs[VecRange{8}(i)] + ys[VecRange{8}(i)]   # 8 floats at a time
end
@inbounds for i in (n - n % 8 + 1):n         # the remaining elements
    ys[i] += a * xs[i]
end
nothing                                       # the output is the shared memory itself
```

On a GPU, only the middle of the script changes: upload with `MtlArray(xs)` or
`CuArray(xs)`, compute, and `copyto!(ys, dy)` to put the result back into the shared
memory. A [KernelAbstractions.jl](https://github.com/JuliaGPU/KernelAbstractions.jl)
kernel does the same on the CPU or either GPU by changing its `backend`. The
[`examples/`](https://github.com/apposed/Appose.jl/tree/main/examples) folder has
complete, commented kernels for SIMD.jl, KernelAbstractions.jl, Metal.jl and
CUDA.jl, and both callers, with instructions.

To avoid paying the start-up and compile cost on every call, run the kernels in a
[`ResidentWorker`](@ref): the worker stays up, and the compiled kernels with it.

## Libraries

[`import_library!`](@ref) sends library code to the worker, so tasks can import it by
name. A library is a single file (a module) or a directory (a package), or source you
pass directly:

```julia
import_library!(svc, "models"; path="python/models")        # a directory: a package
import_library!(svc, "helpers"; source="def double(x): return 2 * x")

wait_for(task(svc, "import helpers; helpers.double(21)"))   # 42
```

Because an imported module stays in the worker, its module-level state, such as a loaded
model, is still there for later tasks, with no need for `task.export`. Registering
imports nothing, so the first task to import the library pays any start-up cost.
Registering unchanged source is a no-op; changed source evicts the old module and its
state. Before the service starts, libraries are registered at worker start-up, ahead of
the [`init!`](@ref) script. The source is read when you register it, so edits on disk need
another call. Needs a worker that supports libraries, such as appose-python 0.13.

## Resident workers

A [`ResidentWorker`](@ref) keeps one worker process alive across tasks, starting it on first
use and building its [`LazyEnvironment`](@ref) if needed. It is the way to keep expensive
state loaded between runs:

```julia
lazy = LazyEnvironment("demo", conda!(name!(Appose.pixi(), "demo"), "python>=3.10", "numpy"))
worker = ResidentWorker(lazy, env -> init!(python(env), "import numpy"))

wait_for(task(worker, "task.export(model=load_model())"))   # first use: builds, starts
wait_for(task(worker, "model.predict(x)"; x=1))   # reuses the worker

release!(worker)    # ends the process and frees its memory; the environment stays built
```

If the worker dies, or you call [`kill!`](@ref), the next task starts a new process, without
the old one's state. Use `lock(exclusive(worker)) do ... end` when you need the worker to
yourself, for example to attribute its output to one task.

## A Julia worker

Appose.jl can also be the worker. [`julia_worker`](@ref) starts a Julia process that runs
task scripts written in Julia, with the same tasks, shared memory, proxies and exports as
the Python worker:

```julia
svc = julia_worker()
result(wait_for(task(svc, "sum(1:n)"; n=10)))   # 55

wait_for(task(svc, """
    total = 0
    for i in 1:n
        task.update("adding", i, n)
        total += i
    end
    task.outputs["total"] = total
    """; n=100))
```

A script runs in a fresh module that has its inputs, the objects earlier tasks exported, and
`task` as globals. `task` has `outputs`, `update(message, current, maximum)`, `cancel()`,
`cancel_requested`, `fail(message)` and `export(name=value, ...)`. The value of the
script's last expression becomes the `result` output, or the outputs if it is a `Dict`;
an assignment or definition at the end gives no result. Loops at the top level may assign to
globals, as in the REPL. Anything the script prints goes to stderr, since stdout carries the
protocol; see [`error_lines`](@ref).

Julia objects that JSON cannot represent stay in the worker, and the service gets a
[`proxy`](@ref) of them. Functions and structs you pass as inputs reach the worker as
callable proxies, as described under *Letting the worker call Julia*. An
[`ApposeArray`](@ref) input arrives as an `ApposeArray`; call `array` on it for a Julia
`Array` viewing the same shared memory, with the same `size` as in the service.
`array`, `ApposeArray`, `SharedMemory`, `bytes` and `dispose!` are in scope.

The worker process needs Appose.jl in its project, which is the active project unless you pass
`project=`. It runs with `--threads=auto,1`: the extra, interactive thread reads requests, so a task busy in a loop can still be canceled.
Libraries are not supported by Julia workers.

## Letting the worker call Julia

A value that JSON cannot represent, such as a function, a module or a struct,
is *exported* when you pass it as a task input. The worker receives a proxy
for it, and each call or attribute read on the proxy runs in Julia and waits for
the answer:

```julia
tiles = (x, y) -> render_tile(x, y)       # any Julia function
t = wait_for(task(svc, """
    pixels = tiles(3, 4)                  # runs render_tile(3, 4) in Julia
    task.outputs["n"] = len(pixels)
    """; tiles=tiles))
```

A struct is reached through its fields (`obj.field`), and a function-valued field
is exported in turn, so `obj.method(args)` works. Numbers, strings, arrays, dicts and
tuples are sent as data, as before. If the call throws, the worker raises a
`RuntimeError` with the Julia error. Passing an exported object back, as a call
argument or a task output, gives you the original object again.

Exports are kept for the life of the service. Needs a worker that supports
`CALL`, such as appose-python 0.13.

## Version compatibility

Appose.jl implements Appose `0.13` ([`Appose.APPOSE_VERSION`](@ref)). Newer
workers announce their implementation and version in a `HELLO` response, and
Appose.jl kills a worker whose major.minor version differs, crashing its tasks
with an explanatory message. Released workers that send no `HELLO` are accepted,
unless the service was created with `require_hello=true`. Set the environment
variable `APPOSE_SKIP_VERSION_CHECK=1` to skip the check.

## Differences from appose-python

Appose.jl follows [appose-python](https://github.com/apposed/appose-python)
closely, with Julia conventions: functions that change their argument end in `!`;
`task(svc, script; queue, inputs...)` creates a task from a service; and
results are read with [`result`](@ref) rather than a method. The
[README](https://github.com/apposed/Appose.jl#status) has a table of what is
and is not covered yet.
