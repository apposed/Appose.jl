"""Run one of the kernels in kernels/ on a Julia worker, from Python.

    python examples/call_python.py simd

The kernel is one of: simd, kernelabstractions, metal, cuda. Needs the `appose`
and `numpy` packages, and `julia` on the PATH with this folder's project
instantiated (julia --project=examples -e 'using Pkg; Pkg.instantiate()').
"""
import shutil
import sys
from pathlib import Path

import appose
from appose.service import Service, TaskStatus
import numpy as np

here = Path(__file__).parent
kernel = sys.argv[1] if len(sys.argv) > 1 else "simd"
script = (here / "kernels" / f"{kernel}.jl").read_text()
n, a = 1_000_003, 2.0               # n is not a multiple of the vector width, on purpose

# A Julia worker is a process that speaks the Appose protocol. `appose.Service` runs
# any such command, so this starts Julia with this folder's project, which has the
# GPU packages and Appose.jl.
julia = shutil.which("julia")
service = Service(
    here,
    [julia, "--threads=auto,1", f"--project={here}", "-e", "using Appose; Appose.run_worker()"],
)

try:
    # NumPy arrays that live in shared memory, for Julia to see without a copy.
    with appose.NDArray("float32", [n]) as x, appose.NDArray("float32", [n]) as y:
        xs, ys = x.ndarray(), y.ndarray()
        xs[:] = np.random.rand(n).astype("float32")
        ys[:] = np.random.rand(n).astype("float32")
        y0 = ys.copy()

        task = service.task(script, inputs={"a": a, "x": x, "y": y})
        task.wait_for()
        if task.status != TaskStatus.COMPLETE:   # wait_for does not raise on failure
            raise RuntimeError(f"kernel {kernel} failed: {task.error}")

        # The Julia worker wrote into y's shared memory, so the result is already here.
        gain = 2 * a if kernel in ("metal", "cuda") else a
        ok = np.allclose(ys, y0 + gain * xs, rtol=1e-5)
        print(f"{kernel}: {'ok' if ok else 'WRONG'}")
finally:
    service.close()
