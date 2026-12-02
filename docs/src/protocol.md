```@meta
CurrentModule = Appose
```

# Worker protocol

Appose is compatible with any program that follows the *Appose worker process
contract*:

1. The worker accepts requests, in Appose's request format, on its standard
   input stream.
2. The worker issues responses, in Appose's response format, on its standard
   output stream.

Appose.jl is the service side of this contract.

## Requests

A request is one line of JSON sent to the worker. It has a `task` key holding a
UUID, and a `requestType` key, which is one of the [`RequestType`](@ref)s.

**`EXECUTE`** asynchronously runs a script:

```json
{
   "task" : "87427f91-d193-4b25-8d35-e1292a34b5c4",
   "requestType" : "EXECUTE",
   "script" : "task.outputs[\"result\"] = computeResult(gamma)\n",
   "inputs" : {"gamma": 2.2}
}
```

An optional `queue` key of `"main"` asks for the script to run on the worker's
main thread.

**`CANCEL`** asks a running script to stop:

```json
{
   "task" : "87427f91-d193-4b25-8d35-e1292a34b5c4",
   "requestType" : "CANCEL"
}
```

**`REPLY`** answers a `CALL` from the worker with the `result` of the
operation, or with an `error`. A `CALL` names an exported object (`var`) and an
operation (`op`): `get` an attribute (`name`), `call` the object (`args`), or
`dir` to list its attributes. Appose.jl runs each `CALL` on its own task, so a
call may block, or call back into the worker, without stalling other messages.

Values that JSON cannot represent are exported: a task input that is a function,
module or struct is sent as `{"appose_type": "service_object", "var_name": ...}`,
and a `service_object` that comes back from the worker, as an argument or an
output, is replaced by the original object. Likewise a `worker_object` in a task's
outputs becomes a [`proxy`](@ref) of that object.

## Responses

A response is one line of JSON with a `task` key and a `responseType` key, which
is one of the [`ResponseType`](@ref)s.

`LAUNCH` confirms an `EXECUTE` request:

```json
{ "task" : "87427f91-d193-4b25-8d35-e1292a34b5c4", "responseType" : "LAUNCH" }
```

`UPDATE` reports progress, with a `message`, `current` and `maximum`, or any of them:

```json
{
   "task" : "87427f91-d193-4b25-8d35-e1292a34b5c4",
   "responseType" : "UPDATE",
   "message" : "Processing step 0 of 91",
   "current" : 0,
   "maximum" : 91
}
```

`COMPLETION` reports success and the task's `outputs`:

```json
{
   "task" : "87427f91-d193-4b25-8d35-e1292a34b5c4",
   "responseType" : "COMPLETION",
   "outputs" : {"result" : 91}
}
```

`CANCELATION` confirms a `CANCEL` request. `FAILURE` reports that a task did not
run to completion, with an `error` message:

```json
{
   "task" : "87427f91-d193-4b25-8d35-e1292a34b5c4",
   "responseType" : "FAILURE",
   "error" : "Invalid gamma value"
}
```

`HELLO`, which newer workers send first, identifies the worker. Appose.jl keeps it in
[`worker_info`](@ref), and kills a worker whose `version` has a different
major.minor than [`Appose.APPOSE_VERSION`](@ref). `CRASH` is not sent by workers: a service reports it
itself when a worker dies with tasks pending.

## Shared memory in messages

Inputs and outputs may contain shared memory objects, which carry no data
themselves, only where to find it:

```json
{"appose_type": "shm", "name": "psm_c1a2b3d4", "rsize": 4096}
```

```json
{
   "appose_type": "ndarray",
   "dtype": "float32",
   "shape": [3, 4],
   "shm": {"appose_type": "shm", "name": "psm_c1a2b3d4", "rsize": 48}
}
```

[`SharedMemory`](@ref) and [`ApposeArray`](@ref) encode to and decode from these.
