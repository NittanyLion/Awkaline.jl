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

# commands are the package's own, and none of them is a process
@test awk(String, "BEGIN { system(\"echo a b | tr a-z A-Z\"); \"echo x\" | getline y; print y }") == "A B\nx\n"
@test awk(String, "BEGIN { print system(\"no-such-command 2>/dev/null\") }") == "127\n"
