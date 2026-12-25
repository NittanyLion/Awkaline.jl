# Loading the package leaves Julia's parser alone; `Awkaline.install()` and the environment
# variable `AWKALINE_SYNTAX` are what put the package in front of it.

using Awkaline: installed, syntaxasked, callsinstall, installstatement, statements, unread

# the variable is read when the package is loaded
for value ∈ ("1", "true", "TRUE", "yes", "on", " 1 ")
    @test syntaxasked(Dict("AWKALINE_SYNTAX" => value))
end
for value ∈ ("", "0", "false", "no", "off", "2", "install")
    @test !syntaxasked(Dict("AWKALINE_SYNTAX" => value))
end
@test !syntaxasked(Dict{String,String}())
@test withenv(syntaxasked, "AWKALINE_SYNTAX" => "1") && !withenv(syntaxasked, "AWKALINE_SYNTAX" => nothing)

# loading by itself: the parser is Julia's own, unless the environment of these tests asks otherwise
@test (parserafterloading ≢ juliaparser) == syntaxasked()
@test installed() == syntaxasked()
if !installed()
    @test Meta.parse("@awk '{ print \$1 }' file"; raise = false).head ≡ :error
    # a line that is Julia by chance reaches the macro, which then says what is missing
    @test_throws "Awkaline.install()" Awkaline.commandtext(('1', :file), LineNumberNode(1, :none))
end
# what is plain Julia needs no hook
@test awk(String, "BEGIN { print 1 }") == "1\n"
@test (@eval @awk raw"'BEGIN { exit 2 }'") == 2
@test (@eval @awk `'BEGIN { exit 3 }'`) == 3

@test Awkaline.install() ≡ nothing
@test installed() && Core._parse ≢ juliaparser
@test Meta.parse("@awk '{ print \$1 }' file").head ≡ :macrocall
@test Meta.parse("x = 1 + 2") == :(x = 1 + 2)
# a second call changes nothing
let parser = Core._parse
    @test Awkaline.install() ≡ nothing && Core._parse ≡ parser
end

# the statement of a script that calls `install`, from which the script goes on before Julia 1.13
@test callsinstall(:(Awkaline.install())) && callsinstall(:(install())) && callsinstall(:(A.B.install()))
@test !callsinstall(:(Awkaline.install)) && !callsinstall(:(Awkaline.install(1))) && !callsinstall(:(Pkg.add()))
@test !callsinstall(:(x = Awkaline.install())) && !callsinstall(:(true && Awkaline.install())) && !callsinstall(:install)
let text = "using Awkaline; Awkaline.install()\nx = 1\ninstall()\n@awk '{ print }' f\nprintln(2)\n"
    list, first = unread(text, "script.jl")
    @test length(list) == 6 && first == 5
    @test installstatement(list, 1) == 2 && installstatement(list, 2) == 2 && installstatement(list, 3) == 4
    @test installstatement(statements(Meta.parseall("x = 1\ny = 2\n")), 2) ≡ nothing
    @test installstatement(statements(Meta.parseall("x = 1\nif x == 1\n    Awkaline.install()\nend\n")), 3) ≡ nothing
end
