using Test

const juliaparser = Core._parse             # what reads Julia code before the package is loaded
using Awkaline
const parserafterloading = Core._parse

# `@awk` lines that Julia cannot read by itself have to be in a file that is included
# after `Awkaline.install()`. The first set of tests calls it.

@testset "Awkaline" begin
    @testset "install" begin include("install.jl") end
    @testset "source" begin include("source.jl") end
    @testset "cases" begin include("cases.jl") end
    @testset "regular expressions" begin include("regex.jl") end
    @testset "numbers" begin include("numbers.jl") end
    @testset "time zones" begin include("zones.jl") end
    @testset "network" begin include("network.jl") end
    @testset "function" begin include("function.jl") end
    @testset "line ends of Windows" begin include("crlf.jl") end
    @testset "macro" begin include("macro.jl") end
    @testset "hooks" begin include("hooks.jl") end
    include("manual.jl")
end
