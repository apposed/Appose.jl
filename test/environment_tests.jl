using CondaPkg

@testset "Schemes" begin
    pixi_toml = """
        [project]
        name = "my-env"
        [dependencies]
        python = "*"
        """
    @test Appose.scheme_from_content(pixi_toml) isa Appose.PixiTomlScheme
    @test Appose.scheme_env_name(Appose.PixiTomlScheme(), pixi_toml) == "my-env"

    pyproject = """
        [project]
        name = "pkg"
        dependencies = ["numpy"]
        """
    @test Appose.scheme_from_content(pyproject) isa Appose.PyProjectTomlScheme
    @test Appose.scheme_env_name(Appose.PyProjectTomlScheme(), pyproject) == "pkg"

    yml = "name: envy\nchannels:\n  - conda-forge\ndependencies:\n  - python\n"
    @test Appose.scheme_from_content(yml) isa Appose.EnvironmentYmlScheme
    @test Appose.scheme_env_name(Appose.EnvironmentYmlScheme(), yml) == "envy"

    @test Appose.scheme_from_content("numpy==1.2\nscipy\n") isa Appose.RequirementsTxtScheme
    @test_throws ArgumentError Appose.scheme_from_content("")
    @test Appose.scheme_name(Appose.scheme_from_name("pixi.toml")) == "pixi.toml"
    @test_throws ArgumentError Appose.scheme_from_name("nope.toml")
end

@testset "Builder configuration and status" begin
    mktempdir() do envs
        withenv("APPOSE_ENVS_DIR" => envs) do
            @test appose_envs_dir() == envs

            b = Appose.pixi()
            @test b isa PixiBuilder
            @test Appose.env_type(b) == "pixi"
            @test status(b) == Appose.MISSING # nowhere to build yet
            @test_throws BuildException build(b) # no name, no content
            name!(b, "cfg")
            conda!(b, "numpy"); pypi!(b, "requests")
            channels!(b, "conda-forge"); flags!(b, "--quiet"); env!(b; FOO="bar")
            @test status(b) == Appose.MISSING
            @test Appose._resolve_env_dir(b) == joinpath(envs, "cfg")

            # Without a built environment there is nothing to wrap or reuse.
            @test_throws BuildException build(Appose.pixi())

            # Status of existing directories.
            dir = joinpath(envs, "cfg")
            mkpath(joinpath(dir, "conda-meta"))
            @test status(b) == Appose.INCOMPATIBLE
            @test_throws BuildException build(b)
            rm(dir; recursive=true)
            mkpath(joinpath(dir, ".pixi", "envs", "default"))
            @test status(b) == Appose.EXTERNAL
            write(joinpath(dir, "appose.json"), "stale")
            @test status(b) == Appose.STALE
            write(joinpath(dir, "appose.json"), Appose._state_string(b))
            @test status(b) == Appose.CURRENT
            conda!(b, "scipy") # changes the configuration
            @test status(b) == Appose.STALE

            delete(b)
            @test !isdir(dir)
        end
    end

    # Content-based builders take the name from the configuration.
    toml = "[project]\nname = \"fromfile\"\n[dependencies]\npython = \"*\"\n"
    b = Appose.content(toml)
    @test Appose._resolve_env_dir(b) == joinpath(appose_envs_dir(), "fromfile")
    @test Appose.scheme_name(Appose._resolve_scheme(b)) == "pixi.toml"
    mktempdir() do d
        path = joinpath(d, "pixi.toml")
        write(path, toml)
        @test Appose.file(path).cfg.content == toml
        @test Appose.pixi(path).cfg.content == toml
        @test_throws ArgumentError build(scheme!(content!(Appose.pixi(), "x = 1"), "requirements.txt"))
        @test_throws ArgumentError scheme!(Appose.pixi(), "nope.toml")
    end

    # Lock files need a manifest.
    mktempdir() do envs
        withenv("APPOSE_ENVS_DIR" => envs) do
            @test_throws ArgumentError build(lock_content!(name!(conda!(Appose.pixi(), "numpy"), "x"), "lock"))
        end
    end
end

@testset "Environment" begin
    mktempdir() do dir
        bin = joinpath(dir, "bin")
        mkpath(bin)
        exe = joinpath(bin, Sys.iswindows() ? "tool.exe" : "tool")
        write(exe, "")
        chmod(exe, 0o755)
        @test Appose.find_exe([bin], ["nothing", basename(exe)]) == abspath(exe)
        @test Appose.find_exe([bin], ["nothing"]) === nothing

        env = Environment(dir; env_vars=Dict("A" => "b"))
        @test env.base == dir
        @test env.bin_paths == [bin]
        @test Appose.env_type(env) == "unknown"
        @test_throws ErrorException status(env) # no builder
        @test_throws ArgumentError activate(env, "gpu")

        svc = service(env, ["tool", basename(exe)], "--flag")
        @test svc.cwd == dir
        @test svc.args == [abspath(exe), "--flag"]
        @test svc.env_vars["A"] == "b"
        @test_throws ArgumentError service(env, ["missing"])
        @test_throws ArgumentError service(env, String[])

        # launch_args replace executable lookup
        env2 = Environment(dir; launch_args=["launcher", "run"])
        @test service(env2, ["python"], "-c", "1").args == ["launcher", "run", "python", "-c", "1"]

        # python() uses the python syntax and unsets conda variables.
        write(joinpath(bin, Sys.iswindows() ? "python.exe" : "python"), "")
        chmod(joinpath(bin, Sys.iswindows() ? "python.exe" : "python"), 0o755)
        py = python(env)
        @test py.syntax isa PythonSyntax
        @test haskey(py.env_vars, "CONDA_PREFIX") && py.env_vars["CONDA_PREFIX"] === nothing
        @test py.args[end - 1:end] == ["-c", "import appose.python_worker; appose.python_worker.main()"]
        @test python(env, "-V").args[end] == "-V"

        java_env = Environment(dir)
        write(joinpath(bin, Sys.iswindows() ? "java.exe" : "java"), "")
        chmod(joinpath(bin, Sys.iswindows() ? "java.exe" : "java"), 0o755)
        g = groovy(java_env; class_path=["a.jar", "b.jar"], jvm_args=["-Xmx1g"])
        @test g.syntax isa GroovySyntax
        @test g.args[end] == "org.apposed.appose.GroovyWorker"
        @test "-Xmx1g" in g.args
        @test occursin("a.jar", g.args[findfirst(==("-cp"), g.args) + 1])
    end
end

@testset "wrap an existing environment" begin
    # CondaPkg's environment is a conda-style environment directory.
    dir = CondaPkg.envdir()
    env = wrap(dir)
    @test Appose.env_type(env) == "simple"
    @test env.env_vars["CONDA_PREFIX"] == abspath(dir)
    @test status(env) == Appose.EXTERNAL
    svc = python(env)
    t = wait_for(task(svc, "import sys; sys.prefix"))
    @test realpath(result(t)) == realpath(dir)
    close!(svc; timeout=30)

    @test_throws BuildException wrap(joinpath(dir, "does-not-exist"))
    mktempdir() do d
        # An empty directory wraps as a simple environment without executables.
        e = wrap(d)
        @test Appose.env_type(e) == "simple"
        @test status(e) == Appose.EXTERNAL
        @test_throws ArgumentError python(e)
    end
end

@testset "LazyEnvironment" begin
    struct Recorder <: BuildListener
        events::Vector{Any}
    end
    Appose.build_started(r::Recorder, name) = push!(r.events, (:started, name))
    Appose.build_finished(r::Recorder, name, err) = push!(r.events, (:finished, name, err))

    mktempdir() do d
        lazy = LazyEnvironment("lazy-test", base!(SimpleBuilder(), d))
        rec = Recorder([])
        add_build_listener!(lazy, rec)
        @test !is_built(lazy)
        env = get(lazy)
        @test is_built(lazy)
        @test get(lazy) === env # built once
        @test rec.events == [(:started, "lazy-test"), (:finished, "lazy-test", nothing)]
    end

    failing = LazyEnvironment("lazy-fail", base!(SimpleBuilder(), joinpath(tempdir(), "no-such-dir-appose")))
    rec = Recorder([])
    add_build_listener!(failing, rec)
    @test_throws BuildException get(failing)
    @test rec.events[end][1] == :finished
    @test rec.events[end][3] isa BuildException
end

@testset "PixiBuilder builds a working environment" begin
    if get(ENV, "APPOSE_TEST_PIXI_BUILD", "1") == "0"
        @info "Skipping the pixi build test (APPOSE_TEST_PIXI_BUILD=0)"
    else
        mktempdir() do envs
            withenv("APPOSE_ENVS_DIR" => envs) do
                b = name!(conda!(Appose.pixi(), "python>=3.10", "numpy"), "built")
                output = String[]
                subscribe_output!(b, l -> push!(output, l))
                @test status(b) == Appose.MISSING
                env = build(b)
                @test Appose.env_type(env) == "pixi"
                @test status(b) == Appose.CURRENT
                @test status(env) == Appose.CURRENT
                @test isfile(joinpath(envs, "built", "appose.json"))
                @test build(b).base == env.base # reuses a current environment

                svc = python(env)
                t = wait_for(task(svc, "import numpy as np; int(np.arange(5).sum())"))
                @test result(t) == 10
                close!(svc; timeout=60)

                @test status(conda!(name!(Appose.pixi(), "built"), "python>=3.10", "numpy", "scipy")) == Appose.STALE
                delete(env)
                @test status(b) == Appose.MISSING
            end
        end
    end
end
