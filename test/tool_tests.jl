using Sockets

# Serve fixed bytes at fixed paths on a local port. Returns the server and its port.
function serve(routes::Dict{String, Vector{UInt8}})
    server = listen(IPv4(127, 0, 0, 1), 0)
    port = Int(getsockname(server)[2])
    @async while isopen(server)
        sock = try accept(server) catch; break end
        @async try
            request = readline(sock)
            while !isempty(strip(readline(sock))) end # skip the headers
            body = get(routes, String(split(request)[2]), nothing)
            if body === nothing
                write(sock, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            else
                write(sock, "HTTP/1.1 200 OK\r\nContent-Length: $(length(body))\r\nConnection: close\r\n\r\n")
                write(sock, body)
            end
        finally
            close(sock)
        end
    end
    return server, port
end

# A tar.gz holding a fake `pixi`: a shell script that reports a version kept in a
# file beside it, and records `self-update` calls.
function fake_pixi_archive(dir; update_fails=false)
    mkpath(dir)
    script = joinpath(dir, "pixi")
    write(script, """
        #!/bin/sh
        here="\$(dirname "\$0")"
        version=\$(cat "\$here/version" 2>/dev/null || echo 0.70.0)
        if [ "\$1" = "--version" ]; then echo "pixi \$version"; exit 0; fi
        if [ "\$1" = "self-update" ]; then
            echo "\$@" >> "\$here/calls"
            $(update_fails ? "exit 1" : "")
            shift
            while [ \$# -gt 0 ]; do
                if [ "\$1" = "--version" ]; then echo "\$2" > "\$here/version"; fi
                shift
            done
            exit 0
        fi
        exit 1
        """)
    chmod(script, 0o755)
    archive = joinpath(dir, "pixi.tar.gz")
    run(`tar -czf $archive -C $dir pixi`)
    return read(archive)
end

@testset "Pixi tool: pure helpers" begin
    archive = Appose._pixi_archive()
    @test archive !== nothing # CI platforms all have a pixi release
    @test occursin(r"^pixi-(aarch64|x86_64)-.*\.(tar\.gz|zip)$", archive)
    @test Appose._pixi_url("v1.2.3", "x.zip") == "https://github.com/prefix-dev/pixi/releases/download/v1.2.3/x.zip"

    @test Appose._version_tuple("v0.81.0") == (0, 81, 0)
    @test Appose._version_tuple("pixi 0.58.0") == (0, 58, 0)
    @test Appose._version_tuple("1.2") == (1, 2, 0)
    @test Appose._version_tuple("0.81.0") < Appose._version_tuple("0.84.2")
    @test !(Appose._version_tuple("0.100.0") < Appose._version_tuple("0.81.0"))

    t = PixiTool("/some/root")
    @test t.rootdir == "/some/root"
    @test t.command == joinpath("/some/root", ".pixi", "bin", Sys.iswindows() ? "pixi.exe" : "pixi")
    @test t.url == Appose._pixi_url(Appose.PIXI_VERSION, archive)
    @test PixiTool("/r"; url="http://example.test/p.tar.gz").url == "http://example.test/p.tar.gz"
    @test PixiTool("/r"; version="v0.90.0").url == Appose._pixi_url("v0.90.0", archive)
    @test !is_installed(t)

    @testset "auto-update settings" begin
        enabled() = Appose._auto_update_enabled()
        withenv("APPOSE_PIXI_AUTO_UPDATE" => nothing, "APPOSE_TOOL_AUTO_UPDATE" => nothing) do
            @test enabled()
        end
        withenv("APPOSE_PIXI_AUTO_UPDATE" => nothing, "APPOSE_TOOL_AUTO_UPDATE" => "false") do
            @test !enabled()
        end
        withenv("APPOSE_PIXI_AUTO_UPDATE" => "OFF", "APPOSE_TOOL_AUTO_UPDATE" => nothing) do
            @test !enabled()
        end
        # The tool's own variable wins over the blanket one.
        withenv("APPOSE_PIXI_AUTO_UPDATE" => "true", "APPOSE_TOOL_AUTO_UPDATE" => "false") do
            @test enabled()
        end
        withenv("APPOSE_PIXI_AUTO_UPDATE" => "no", "APPOSE_TOOL_AUTO_UPDATE" => "true") do
            @test !enabled()
        end
    end

    @testset "update checks happen at most once per interval" begin
        mktempdir() do root
            t = PixiTool(root)
            mkpath(dirname(t.command))
            @test Appose._update_check_due!(t)      # never checked
            @test !Appose._update_check_due!(t)     # just checked
            old = Appose.UPDATE_INTERVAL[]
            try
                Appose.UPDATE_INTERVAL[] = 0.0
                @test Appose._update_check_due!(t)  # the interval has passed
            finally
                Appose.UPDATE_INTERVAL[] = old
            end
        end
    end
end

if Sys.iswindows()
    @info "Skipping the Pixi tool download tests, which use a Unix shell script as pixi"
else
    @testset "Pixi tool: download, install, update" begin
        mktempdir() do work
            routes = Dict("/pixi.tar.gz" => fake_pixi_archive(joinpath(work, "good")),
                          "/failing.tar.gz" => fake_pixi_archive(joinpath(work, "failing"); update_fails=true))
            server, port = serve(routes)
            try
                url(path) = "http://127.0.0.1:$port$path"
                calls(t) = (f = joinpath(dirname(t.command), "calls"); isfile(f) ? readlines(f) : String[])
                set_version(t, v) = write(joinpath(dirname(t.command), "version"), v)

                @testset "install!" begin
                    root = joinpath(work, "root1")
                    t = PixiTool(root; url=url("/pixi.tar.gz"))
                    @test !is_installed(t)
                    seen = Tuple{Int, Int}[]
                    @test install!(t; progress=(cur, total) -> push!(seen, (cur, total))) === t
                    @test is_installed(t)
                    @test isfile(t.command)
                    @test tool_version(t) == "0.70.0"
                    @test !isempty(seen) && last(seen)[1] == last(seen)[2] # progress reached the total
                    # Installing again changes nothing: it is installed.
                    mtime_before = mtime(t.command)
                    install!(t)
                    @test mtime(t.command) == mtime_before
                end

                @testset "download failures" begin
                    t = PixiTool(joinpath(work, "root2"); url=url("/missing.tar.gz"))
                    e = try install!(t); nothing catch e; e end
                    @test e isa ErrorException
                    @test occursin("Could not download pixi from", e.msg)
                    @test !is_installed(t)
                    t = PixiTool(joinpath(work, "root3"); url="http://127.0.0.1:1/x.tar.gz") # nothing listens
                    @test_throws ErrorException install!(t)
                    # An archive that does not hold pixi.
                    server2, port2 = serve(Dict("/empty.tar.gz" => let d = mkpath(joinpath(work, "empty"))
                        write(joinpath(d, "other"), "x"); a = joinpath(d, "e.tar.gz")
                        run(`tar -czf $a -C $d other`); read(a) end))
                    try
                        t = PixiTool(joinpath(work, "root4"); url="http://127.0.0.1:$port2/empty.tar.gz")
                        e = try install!(t); nothing catch e; e end
                        @test e isa ErrorException && occursin("binary is missing", e.msg)
                    finally
                        close(server2)
                    end
                end

                @testset "self_update! upgrades to the minimum version" begin
                    t = install!(PixiTool(joinpath(work, "root5"); url=url("/pixi.tar.gz"), version="v0.81.0"))
                    withenv("APPOSE_PIXI_AUTO_UPDATE" => "false") do
                        @test tool_version(t) == "0.70.0" # older than the minimum
                        self_update!(t)
                    end
                    @test calls(t) == ["self-update --no-release-note --version 0.81.0"]
                    @test tool_version(t) == "0.81.0"
                    # Now current: nothing more to do.
                    withenv("APPOSE_PIXI_AUTO_UPDATE" => "false") do
                        self_update!(t)
                    end
                    @test length(calls(t)) == 1
                end

                @testset "self_update! checks for newer releases once per interval" begin
                    t = install!(PixiTool(joinpath(work, "root6"); url=url("/pixi.tar.gz"), version="v0.81.0"))
                    set_version(t, "0.82.0")
                    withenv("APPOSE_PIXI_AUTO_UPDATE" => nothing, "APPOSE_TOOL_AUTO_UPDATE" => nothing) do
                        self_update!(t)
                        @test calls(t) == ["self-update --no-release-note"]   # the latest release
                        self_update!(t)
                        @test length(calls(t)) == 1                           # not due again yet
                    end
                end

                @testset "a failed update is a warning, not an error" begin
                    t = install!(PixiTool(joinpath(work, "root7"); url=url("/failing.tar.gz"), version="v0.81.0"))
                    withenv("APPOSE_PIXI_AUTO_UPDATE" => "false") do
                        @test_logs (:warn, r"Could not update pixi") match_mode=:any self_update!(t)
                    end
                    @test tool_version(t) == "0.70.0" # still usable
                end

                @testset "PixiBuilder uses the tool" begin
                    t = install!(PixiTool(joinpath(work, "root8"); url=url("/pixi.tar.gz"), version="v0.70.0"))
                    set_version(t, "0.81.0")
                    b = Appose.pixi()
                    @test b.tool === nothing
                    @test Appose._pixi_path(b) == Appose.pixi_jll.pixi_path
                    @test pixi_tool!(b, t) === b
                    @test Appose._pixi_path(b) == t.command
                    @test Appose._pixi_command(b) == ([t.command], nothing)
                    @test pixi_tool!(Appose.pixi()).tool isa PixiTool # defaults to a PixiTool()

                    # A tool that cannot be installed fails the build, with a BuildException.
                    envs = mktempdir()
                    withenv("APPOSE_ENVS_DIR" => envs) do
                        broken = PixiTool(joinpath(work, "root9"); url=url("/missing.tar.gz"))
                        b = pixi_tool!(name!(conda!(Appose.pixi(), "python"), "no-tool"), broken)
                        events = Tuple[]
                        subscribe_progress!(b, (title, cur, total) -> push!(events, (title, cur, total)))
                        e = try build(b); nothing catch e; e end
                        @test e isa BuildException
                        @test occursin("Could not set up pixi", e.msg)
                    end
                end
            finally
                close(server)
            end
        end
    end
end

if get(ENV, "APPOSE_TEST_PIXI_DOWNLOAD", "0") == "1"
    @testset "Pixi tool: the real download" begin
        mktempdir() do root
            t = install!(PixiTool(root))
            @test is_installed(t)
            @test Appose._version_tuple(tool_version(t)) >= Appose._version_tuple(Appose.PIXI_VERSION)
        end
    end
else
    @info "Skipping the real pixi download test (set APPOSE_TEST_PIXI_DOWNLOAD=1 to run it)"
end
