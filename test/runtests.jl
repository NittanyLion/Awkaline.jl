using Test
using Awkaline

# `@awk` lines that Julia cannot read by itself have to be in a file that is included
# after `using Awkaline`.

@testset "Awkaline" begin
    @testset "source" begin include("source.jl") end
    @testset "cases" begin include("cases.jl") end
    @testset "regular expressions" begin include("regex.jl") end
    @testset "numbers" begin include("numbers.jl") end
    @testset "time zones" begin include("zones.jl") end
    @testset "network" begin include("network.jl") end
    @testset "function" begin include("function.jl") end
    @testset "macro" begin include("macro.jl") end
    @testset "hooks" begin include("hooks.jl") end
    include("manual.jl")
end
