# How `@awk` lines are made readable for Julia.

using Awkaline: rewritelines, unread, statements

rewritten(text) = rewritelines(text)[1]
command(text) = Meta.parse(text).args[end].args[end]

@test rewritten("x = 1") == "x = 1"
@test rewritten("@awk '{ print \$1 }' file") == "@awk(raw\"'{ print \$1 }' file\")" || rewritten("@awk '1' f") == "@awk(raw\" '1' f\")"
@test command("@awk '{ print \$1 }' file") == " '{ print \$1 }' file"
@test command("@awk 'a\"b\\\\' \"c\"") == " 'a\"b\\\\' \"c\""
@test rewritten("@awk") == "@awk" && rewritten("using Awkaline: @awk, awk") == "using Awkaline: @awk, awk"
@test rewritten("# @awk '1' f") == "# @awk '1' f" && rewritten("\"@awk '1' f\"") == "\"@awk '1' f\""
@test rewritten("@awk raw\"'1' f\"") == "@awk raw\"'1' f\"" && rewritten("@awk(\"1\", \"f\")") == "@awk(\"1\", \"f\")"
@test rewritten("@awkward '1'") == "@awkward '1'" && rewritten("awk '1' f") == "awk '1' f"

# `@sed` and `@grep` by their names; the macros of the other commands with the name of the package only
@test rewritten("@sed 's/a/b/' f") == "@sed(raw\" 's/a/b/' f\")" && rewritten("@grep -c x f") == "@grep(raw\" -c x f\")"
@test rewritten("Awkaline.@diff -u a b") == "Awkaline.@diff(raw\" -u a b\")" && rewritten("@Awkaline.diff -u a b") == "@Awkaline.diff(raw\" -u a b\")"
@test rewritten("Awkaline.@printf '%d\\n' 3") == "Awkaline.@printf(raw\" '%d\\n' 3\")" && rewritten("(Awkaline.@test -f a)") == "(Awkaline.@test(raw\" -f a\"))"
for text ∈ ("@diff -u a b", "@printf \"%d\\n\" 3", "@test x == 1", "@sync begin end", "Other.@diff -u a b", "MyAwkaline.@diff -u a b",
            "Awkaline.@nosuch 'x'", "Awkaline.@cd dir", "@Awkaline.read x", "using Awkaline: @sed, @grep", "Awkaline.@diff", "@sedate 'x'")
    @test rewritten(text) == text
end
@test rewritten("X=1 Awkaline.@env | @grep X") == "Awkaline.@env(env = raw\"X=1 \", raw\" | @grep X\")"
@test rewritten("X=1 @sed -n p f") == "@sed(env = raw\"X=1 \", raw\" -n p f\")"
@test rewritten("x = @grep -c a f; y = Awkaline.@wc -l f") == "x = @grep(raw\" -c a f\"); y = Awkaline.@wc(raw\" -l f\")"

# every program of the shell is a macro, and the commands that are not are those of the shell itself
@test all(name -> haskey(Awkaline.COMMANDS, name) && Base.isidentifier(name) && isdefined(Awkaline, Symbol("@", name)), Awkaline.MACRONAMES)
@test setdiff(keys(Awkaline.COMMANDS), Awkaline.MACRONAMES) == Set([".", ":", "[", "@awk", "break", "cd", "chdir", "command", "continue", "eval", "exec",
    "exit", "export", "false", "getopts", "hash", "kill", "local", "read", "readonly", "return", "set", "shift", "source", "trap", "true", "type",
    "ulimit", "umask", "unset", "wait"])
@test Set(filter(name -> Symbol("@", name) ∈ names(Awkaline), collect(Awkaline.MACRONAMES))) == Set(Awkaline.BARENAMES)

# where commands end
for (text, rest) ∈ ("@awk '1;2' f; x" => "; x", "f(@awk '(' f)" => ")", "@awk '1' f # c" => "", "@awk '1\n2' f\nx" => "\nx",
                    "@awk '1' \\\n f\nx" => "\nx", "@awk '1' f |> x" => " |> x", "@awk '1' \$(f(1; b = 2)); x" => "; x")
    @test endswith(rewritten(text), "\")" * rest)
end

# what is not complete asks for more, so that the REPL lets one type on
for text ∈ ("@awk '{", "@awk '{ print }' f |", "@awk \"a", "@awk '1' \\\n", "@awk '1' <<E\ntext\n", "@awk '1' f &&")
    ex = Meta.parse(text; raise = false)
    @test ex isa Expr && ex.head ≡ :incomplete
end
@test !Meta.isexpr(Meta.parse("@awk '1' <<E\ntext\nE\n"; raise = false), :incomplete)

# one statement after the other, by their places in the text as it is written
let text = "a = 1\n@awk 'BEGIN { x = \"\\\\\" }' f; b = 2\nβ = 3; @awk '1' g\n@awk '2' h", pos = 1, seen = []
    while pos ≤ ncodeunits(text)
        ex, pos = Meta.parse(text, pos)
        push!(seen, ex)
    end
    seen = [Meta.isexpr(x, :toplevel) ? x.args : [x] for x ∈ seen]
    @test [x isa Expr ? x.head : x for x ∈ reduce(vcat, seen)] == [:(=), :macrocall, :(=), :(=), :macrocall, :macrocall]
end

# lines keep their numbers
let ex = Meta.parseall("@awk '\n\n' f\n\nx = 1")
    @test last(filter(a -> a isa LineNumberNode, ex.args)).line == 5
end

# a script that is read before the package is loaded
let text = "using Awkaline\nprintln(1)\n@awk '{ print }' f\nprintln(2)\n"
    all, first = unread(text, "script.jl")
    @test length(all) == 4 && first == 3 && all[first][1].line == 3 && all[4][2] == :(println(2))
    @test unread("using Awkaline\nprintln(1)\n", "script.jl") ≡ nothing
    @test unread("using Awkaline\nprintln(1\n@awk '1' f", "script.jl") ≡ nothing          # an error of another kind
end
