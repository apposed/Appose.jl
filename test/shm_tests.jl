using JSON

@testset "SharedMemory" begin
    shm = SharedMemory(create=true, rsize=64)
    @test shm.rsize == 64
    @test length(bytes(shm)) >= 64
    @test !isempty(shm.name)
    @test !startswith(shm.name, "/")

    # A second mapping of the same block sees writes made through the first.
    other = SharedMemory(name=shm.name, rsize=64)
    bytes(shm)[1:3] .= UInt8[1, 2, 3]
    @test bytes(other)[1:3] == UInt8[1, 2, 3]

    @test_throws ArgumentError SharedMemory(create=true) # needs a size
    @test_throws ArgumentError SharedMemory()            # needs a name
    dispose!(shm)
end

@testset "ApposeArray" begin
    @test NDArray === ApposeArray   # the other languages' name
    A = Float32[1 2 3; 4 5 6]
    nd = ApposeArray(A)
    @test nd.dtype == "float32"
    @test nd.shape == [3, 2] # C order: reverse of Julia's size
    B = array(nd)
    @test B isa Array{Float32, 2}
    @test B == A
    @test size(B) == size(A)

    # array() views the shared memory without copying.
    B[1, 1] = 100f0
    @test array(nd)[1, 1] == 100f0
    @test A[1, 1] == 1f0

    for T in (Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64,
              Float16, Float32, Float64, ComplexF32, ComplexF64, Bool)
        x = ApposeArray(zeros(T, 2, 3, 4))
        @test size(array(x)) == (2, 3, 4)
        @test eltype(array(x)) == T
        dispose!(x)
    end

    @test_throws ArgumentError ApposeArray("nonsense", [2])
    @test_throws ArgumentError ApposeArray(["a" "b"])

    nd2 = ApposeArray("int32", [2, 3])
    @test size(array(nd2)) == (3, 2)
    dispose!(nd); dispose!(nd2)
end

@testset "Wire encoding" begin
    nd = ApposeArray(Int16[1 2; 3 4])
    msg = Dict("a" => 1, "nd" => nd, "list" => [nd.shm, "x"])
    json = JSON.json(Appose.encode(msg))
    parsed = JSON.parse(json; dicttype=Dict{String, Any})
    @test parsed["nd"]["appose_type"] == "ndarray"
    @test parsed["nd"]["shm"]["appose_type"] == "shm"

    back = Appose.decode(parsed)
    @test back["a"] == 1
    @test back["nd"] isa ApposeArray
    @test back["nd"].dtype == "int16"
    @test back["nd"].shape == nd.shape
    @test array(back["nd"]) == array(nd)
    @test back["list"][1] isa SharedMemory
    @test back["list"][2] == "x"
    dispose!(nd)
end

@testset "Generated names are unique even when each testset starts with the same RNG state" begin
    # @testset restores the global RNG, so names derived from it would repeat.
    names = String[]
    for _ in 1:3
        @testset begin
            shm = SharedMemory(create=true, rsize=8)
            push!(names, shm.name)
            dispose!(shm)
        end
    end
    @test allunique(names)
end

function _fill_fresh_views(n)
    # Arrays with equal contents must each keep their own shared memory mapped.
    views = [array(ApposeArray("float64", [1000])) for _ in 1:n]
    GC.gc(); GC.gc()
    for (i, v) in enumerate(views)
        v .= i
    end
    GC.gc(); GC.gc()
    return all(all(==(i), v) for (i, v) in enumerate(views))
end

@testset "array() keeps its ApposeArray alive" begin
    owners_before = length(Appose._ARRAY_OWNERS)
    @test _fill_fresh_views(8)
    # Once the arrays are gone, their ApposeArrays are released.
    GC.gc(); GC.gc()
    @test length(Appose._ARRAY_OWNERS) <= owners_before
end
