```@meta
CurrentModule = Appose
```

# API reference

```@docs
Appose
```

## Environments

```@docs
Environment
Appose.env_type(::Environment)
activate
status
rebuild
delete
Appose.find_exe
service
python
groovy
java
appose_envs_dir
LazyEnvironment
Base.get(::LazyEnvironment)
BuildListener
Appose.add_build_listener!
Appose.is_built
EnvStatus
BuildException
wrap(::AbstractString)
```

## Builders

```@docs
Builder
build
PixiBuilder
SimpleBuilder
Appose.pixi
Appose.file
Appose.url
Appose.content
wrap(::PixiBuilder, ::AbstractString)
conda!
pypi!
name!
base!
channels!
flags!
content!
file!
url!
lock_content!
lock_file!
lock_url!
scheme!
bin_paths!
append_system_path!
subscribe_progress!
subscribe_output!
subscribe_error!
env!(::Builder, ::AbstractDict)
```

## Build tools

```@docs
PixiTool
pixi_tool!
install!
self_update!
tool_version
is_installed
Appose.PIXI_VERSION
Appose.UPDATE_INTERVAL
```

## Configuration schemes

```@docs
Appose.Scheme
Appose.scheme_from_content
Appose.scheme_from_name
Appose.scheme_name
Appose.scheme_env_name
Appose.scheme_supports
Appose.BuilderConfig
```

## Services

```@docs
Appose.AbstractService
Service
start!(::Service)
Base.open(::Service)
Base.isopen(::Service)
Base.close(::Service)
kill!
wait_for(::Service)
is_alive
returncode
worker_info
Appose.APPOSE_VERSION
invalid_lines
error_lines
debug!
init!
env!(::Service, ::AbstractDict)
Appose.exit_timeout
```

## Tasks

```@docs
Appose.Task
task
start!(::Appose.Task)
listen!
wait_for(::Appose.Task)
result
cancel!
@appose
@python_str
@groovy_str
@julia_str
with_worker
current_worker
schedule(::Appose.Task)
wait(::Appose.Task)
fetch(::Appose.Task)
istaskdone(::Appose.Task)
istaskstarted(::Appose.Task)
istaskfailed(::Appose.Task)
Appose.handle_response!
Appose.crash!
Appose.lookup_task
TaskEvent
TaskException
Appose.TimeoutError
TaskStatus
is_finished
is_error
```

## Script syntax, variables and proxies

```@docs
ScriptSyntax
PythonSyntax
GroovySyntax
script_syntax
syntax!
Appose.syntax_name
Appose.get_var_script
Appose.missing_var_error
Appose.result_script
Appose.put_var_script
Appose.list_vars_script
Appose.call_script
Appose.get_attribute_script
Appose.get_attributes_script
Appose.library_suffix
Appose.import_library_script
import_library!
get_var
put_var
Base.getindex(::Service, ::AbstractString)
call
proxy
WorkerProxy
Appose.ProxyMember
Base.propertynames(::WorkerProxy)
```

## Julia worker

```@docs
julia_worker
Appose.run_worker
Appose.JuliaSyntax
Appose.WorkerTask
```

## Resident workers

```@docs
ResidentWorker
environment
exclusive
release!
Base.open(::ResidentWorker)
Base.isopen(::ResidentWorker)
```

## Shared memory

```@docs
SharedMemory
ApposeArray
NDArray
bytes
array
dispose!
Appose.attach_shared_memory
Appose.encode
Appose.decode
```

## Protocol types

```@docs
RequestType
ResponseType
is_terminal
Appose.parse_response_type
```
