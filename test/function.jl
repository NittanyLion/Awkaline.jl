# `awk` as a function.

@test awk(String, raw"{ print $1 }"; stdin = IOBuffer("a b\nc d\n")) == "a\nc\n"
@test awk(String, "-F:", raw"{ print $2 }"; stdin = IOBuffer("a:b\n")) == "b\n"
@test awk("BEGIN { exit 3 }") == 3
@test success(awk("BEGIN { }")) && !success(awk("BEGIN { exit 1 }"))
@test Int(awk("BEGIN { exit 4 }")) ≡ 4

let out = IOBuffer(), err = IOBuffer()
    s = awk("BEGIN { print \"out\"; print \"err\" > \"/dev/stderr\"; exit 5 }"; stdout = out, stderr = err)
    @test s == 5 && String(take!(out)) == "out\n" && String(take!(err)) == "err\n"
    s = awk("BEGIN { print ("; stdout = out, stderr = err)
    @test s == 1 && isempty(take!(out)) && occursin("^ unexpected newline or end of string", String(take!(err)))
end

withdata() do dir
    @test awk(String, "END { print FNR, FILENAME }", ["f1", "f2"]; dir) == "3 f2\n"
    @test awk(String, "-v", "x=1", "BEGIN { print x > \"new\"; close(\"new\"); getline y < \"new\"; print y + 1 }"; dir) == "2\n"
    @test read(joinpath(dir, "new"), String) == "1\n"
    @test isempty(readdir(dir) ∩ readdir(pwd()))        # not in the current folder
end

@test awk(String, "BEGIN { print ENVIRON[\"X\"], length(ENVIRON) }"; env = Dict("X" => "y")) == "y 3\n"   # with AWKPATH and AWKLIBPATH
@test sprint(show, awk("BEGIN { exit 2 }")) == "ExitStatus(2)"

# `sed` and `grep`, and `Awkaline.command` for the other commands
@test sed(String, "s/a/b/g"; stdin = IOBuffer("banana\n")) == "bbnbnb\n"
@test grep(String, "-c", "an"; stdin = IOBuffer("banana\nbandana\nx\n")) == "2\n"
@test grep("-q", "x"; stdin = IOBuffer("y\n")) == 1 && success(grep("-q", "y"; stdin = IOBuffer("y\n")))
withdata() do dir
    @test sed(String, "-n", "2p", "f2"; dir) == "1:2:3\n"
    @test grep(String, "-l", "alpha", ["f1", "f2"]; dir) == "f1\n"
    @test Awkaline.command(String, "sort", "-t:", "-k2", "f2"; dir) == "1:2:3\na:b:c\n:x:\n"
    @test Awkaline.command("cmp", "-s", "f1", "f2"; dir) == 1 && Awkaline.command("cmp", "-s", "f1", "f1"; dir) == 0
end
let out = IOBuffer(), err = IOBuffer()
    @test sed("s/x/"; stdin = IOBuffer(), stdout = out, stderr = err) == 1 && isempty(take!(out)) && occursin("unterminated", String(take!(err)))
    @test grep("x", "no-such-file"; stdout = out, stderr = err) == 2 && occursin("No such file", String(take!(err)))
end
@test Awkaline.command(String, "printenv", "X"; env = Dict("X" => "y")) == "y\n"
@test Awkaline.command(String, "awk", "BEGIN { print 1 }") == "1\n"
@test_throws ArgumentError Awkaline.command("no-such-command")

# a function for each command: `Awkaline` and its name, without a dot
@test Awkalinetr(String, "a-z", "A-Z"; stdin = IOBuffer("abc\n")) == "ABC\n"
@test Awkalineseq(String, "2", ["4"]) == "2\n3\n4\n" && Awkalinesed(String, "s/a/b/"; stdin = IOBuffer("a\n")) == "b\n"
withdata() do dir
    write(joinpath(dir, "g"), "a:b:c\n1:2:4\n:x:\n")
    out = IOBuffer()
    @test Awkalinediff("f2", "g"; dir, stdout = out) == 1 && String(take!(out)) == "2c2\n< 1:2:3\n---\n> 1:2:4\n"
    @test success(Awkalinediff("-q", "f2", "f2"; dir)) && Awkalinewc(String, "-l", "f2"; dir) == "3 f2\n"
    @test Awkalinetest("-f", "g"; dir) == 0 && Awkalinetest("-d", "g"; dir) == 1
end
@test all(name -> Symbol("Awkaline", name) ∈ names(Awkaline) && getfield(Awkaline, Symbol("Awkaline", name)) isa Function, Awkaline.TOOLS)
@test !isdefined(Awkaline, :Awkalinecd) && getfield(Awkaline, :diff) ≡ diff && getfield(Awkaline, :sort) ≡ sort && diff([1, 4]) == [3]

# commands are the package's own, and none of them is a process
@test awk(String, "BEGIN { system(\"echo a b | tr a-z A-Z\"); \"echo x\" | getline y; print y }") == "A B\nx\n"
@test awk(String, "BEGIN { print system(\"no-such-command 2>/dev/null\") }") == "127\n"
