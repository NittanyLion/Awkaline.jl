# `AWKALINE_CRLF`: the line ends of Windows for `awk`, `sed` and `grep`.

"A source that hands out its data in pieces of a given size."
mutable struct Pieces <: IO
    parts::Vector{Vector{UInt8}}
end
Base.eof(p::Pieces) = isempty(p.parts)
Base.readavailable(p::Pieces) = popfirst!(p.parts)

"All that a reader gives, taken in bits of the sizes that `take` says."
function drained(R::Awkaline.Reader, take = n -> n)
    out = UInt8[]
    while Awkaline.fillbuffer!(R)
        k = take(R.stop - R.pos)
        append!(out, R.buf[R.pos+1:R.pos+k])
        R.pos += k
    end
    append!(out, R.buf[R.pos+1:R.stop])
    return String(out)
end

"Every way to cut a text into pieces that are not empty."
function cuts(text::String)
    b = Vector{UInt8}(text)
    n = length(b)
    out = Vector{Vector{UInt8}}[]
    for mask ∈ 0:(n ≤ 1 ? 0 : 2^(n - 1) - 1)
        parts = Vector{UInt8}[]
        from = 1
        for i ∈ 1:n
            if i == n || (mask >> (i - 1)) & 1 == 1
                push!(parts, b[from:i])
                from = i + 1
            end
        end
        push!(out, parts)
    end
    return out
end

@testset "reader" begin
    for text ∈ ("", "\r", "\n", "\r\n", "a\r", "\ra", "\r\r\n", "\r\n\r\n", "\n\r", "a\r\nb\r\n", "a\r\rb\n\r\nc", "\r\r\r", "a \r\nb\r")
        want = replace(text, "\r\n" => "\n")
        for parts ∈ cuts(text), take ∈ (n -> n, n -> min(n, 1), n -> 0, n -> n ÷ 2)
            @test drained(Awkaline.Reader("-", Pieces(deepcopy(parts)), false; text = true), take) == want
        end
        @test drained(Awkaline.Reader("-", Pieces(cuts(text)[end]), false)) == text
    end
    mktempdir() do dir
        path = joinpath(dir, "random")
        for seed ∈ 1:5
            state = UInt32(seed)
            next() = (state = state * 0x0019660d + 0x3c6ef35f; state >> 24)
            data = UInt8[b"\r\n\r ab"[next() % 6 + 1] for _ ∈ 1:300_000]
            write(path, data)
            R = Awkaline.Reader(path, open(path); text = true)
            @test drained(R, n -> n - n ÷ 3) == replace(String(copy(data)), "\r\n" => "\n")
            Awkaline.closereader!(R)
        end
    end
end

@testset "commands" begin
    mktempdir() do dir
        write(joinpath(dir, "w.txt"), "a b \r\nc d\r\ne\rf \r\n")
        at(mode) = (e = Dict{String,String}(k => v for (k, v) ∈ ENV if k ≠ "AWKALINE_CRLF"); isempty(mode) || (e["AWKALINE_CRLF"] = mode); e)
        prog = raw"{ printf \"%d[%s]\", NF, $NF; print \"\" }"
        plain, read_, write_, both = at(""), at("read"), at("write"), at("both")
        file(name) = read(joinpath(dir, name), String)

        @test awk(String, prog, "w.txt"; dir, env = plain) == "3[\r]\n2[d\r]\n2[\r]\n"
        @test awk(String, prog, "w.txt"; dir, env = read_) == "2[b]\n2[d]\n1[e\rf]\n"
        @test awk(String, prog, "w.txt"; dir, env = write_) == "3[\r]\r\n2[d\r]\r\n2[\r]\r\n"
        @test awk(String, prog, "w.txt"; dir, env = both) == "2[b]\r\n2[d]\r\n1[e\rf]\r\n"
        @test awk(String, prog; stdin = IOBuffer("a b \r\nc d\r\n"), env = read_) == "2[b]\n2[d]\n"
        @test awk(String, raw"{ print RT == \"\n\", length($0) }"; stdin = IOBuffer("ab\r\n"), env = read_) == "1 2\n"
        @test awk(String, raw"BEGIN { while ((getline line < \"w.txt\") > 0) n += length(line); print n }"; dir, env = read_) == "11\n"
        @test awk(String, raw"BEGIN { while ((\"cat w.txt\" | getline line) > 0) n += length(line); print n }"; dir, env = read_) == "11\n"
        @test awk(String, "-v", "RS=", raw"{ print NF }"; stdin = IOBuffer("a\r\n\r\nb c\r\n"), env = read_) == "1\n2\n"
        @test awk(String, "--csv", raw"{ print NF, length($2) }"; stdin = IOBuffer("a,b\r\n"), env = read_) == "2 1\n"

        # `BINMODE` takes it back: 1 for what is read, 2 for what is written
        @test awk(String, "-v", "BINMODE=1", prog, "w.txt"; dir, env = both) == "3[\r]\r\n2[d\r]\r\n2[\r]\r\n"
        @test awk(String, "-v", "BINMODE=w", prog, "w.txt"; dir, env = both) == "2[b]\n2[d]\n1[e\rf]\n"
        @test awk(String, "-v", "BINMODE=rw", prog, "w.txt"; dir, env = both) == awk(String, prog, "w.txt"; dir, env = plain)
        @test awk(String, "-v", "BINMODE=7", prog, "w.txt"; dir, env = both) == awk(String, prog, "w.txt"; dir, env = plain)
        @test awk(String, "-v", "BINMODE=0", prog, "w.txt"; dir, env = both) == "2[b]\r\n2[d]\r\n1[e\rf]\r\n"
        # the standard streams keep what held when the program began, a file follows the value at the time it is opened
        @test awk(String, "BEGIN { BINMODE = 3 } " * prog, "w.txt"; dir, env = both) == "3[\r]\r\n2[d\r]\r\n2[\r]\r\n"
        @test awk(String, "BEGIN { BINMODE = 3 } " * prog; stdin = IOBuffer("a b \r\n"), env = both) == "2[b]\r\n"
        @test awk(String, "-v", "BINMODE=1", prog, "w.txt"; dir, env = plain) == awk(String, prog, "w.txt"; dir, env = plain)

        # files get `\r\n`, a pipe to another command does not
        awk(raw"{ print $1 > \"out.txt\"; print $1 | \"cat > piped.txt\" }", "w.txt"; dir, env = both)
        @test file("out.txt") == "a\r\nc\r\ne\rf\r\n" && file("piped.txt") == "a\nc\ne\rf\n"
        awk(raw"{ print $1 > \"out.txt\" }", "w.txt"; dir, env = read_)
        @test file("out.txt") == "a\nc\ne\rf\n"
        @test Awkaline.command(String, "sh", "-c", "awk '{ print NF }' w.txt | od -c | head -n 1"; dir, env = both) ==
              "0000000   2  \\n   2  \\n   1  \\n\n"
        @test Awkaline.command(String, "sh", "-c", "cat w.txt | awk '{ print NF }' | sort -u"; dir, env = read_) == "1\n2\n"

        @test sed(String, raw"s/ *$/!/", "w.txt"; dir, env = plain) == "a b \r!\nc d\r!\ne\rf \r!\n"
        @test sed(String, raw"s/ *$/!/", "w.txt"; dir, env = read_) == "a b!\nc d!\ne\rf!\n"
        @test sed(String, raw"s/ *$/!/", "w.txt"; dir, env = both) == "a b!\r\nc d!\r\ne\rf!\r\n"
        @test sed(String, "-b", raw"s/ *$/!/", "w.txt"; dir, env = both) == sed(String, raw"s/ *$/!/", "w.txt"; dir, env = plain)
        @test sed(String, "--binary", "-n", "\$p", "w.txt"; dir, env = plain) == "e\rf \r\n"
        for (env, want) ∈ ((plain, "A b \r\nc d\r\ne\rf \r\n"), (read_, "A b \nc d\ne\rf \n"), (both, "A b \r\nc d\r\ne\rf \r\n"))
            cp(joinpath(dir, "w.txt"), joinpath(dir, "i.txt"); force = true)
            @test success(sed("-i", "s/a/A/", "i.txt"; dir, env)) && file("i.txt") == want
        end
        sed("-n", "1w saved.txt", "w.txt"; dir, env = both)
        @test file("saved.txt") == "a b \r\n"
        sed("-n", "1w saved.txt", "w.txt"; dir, env = read_)
        @test file("saved.txt") == "a b \n"
        @test sed(String, "1r w.txt"; stdin = IOBuffer("x\r\n"), dir, env = read_) == "x\na b \nc d\ne\rf \n"
        # what `sed` did not use of a file goes back as it is in the file
        @test Awkaline.command(String, "sh", "-c", "{ sed 1q; cat; } < w.txt"; dir, env = read_) == "a b \nc d\r\ne\rf \r\n"
        @test Awkaline.command(String, "sh", "-c", "{ sed -n 2q; cat; } < w.txt"; dir, env = read_) == "e\rf \r\n"

        @test grep(String, "-c", raw"d$", "w.txt"; dir, env = plain) == "0\n"
        @test grep(String, "-c", raw"d$", "w.txt"; dir, env = read_) == "1\n"
        @test grep(String, "-c", raw"d$", "w.txt"; dir, env = both) == "1\r\n"
        @test grep(String, "-U", "-c", raw"d$", "w.txt"; dir, env = both) == "0\n"
        @test grep(String, "-b", "-o", "[cf]", "w.txt"; dir, env = plain) == "6:c\n13:f\n"
        @test grep(String, "-b", "-o", "[cf]", "w.txt"; dir, env = read_) == "5:c\n11:f\n"
        @test grep(String, "d"; stdin = IOBuffer("c d\r\n"), env = read_) == "c d\n"

        # the other commands leave the bytes alone
        @test Awkaline.command(String, "wc", "-c", "w.txt"; dir, env = both) == "17 w.txt\n"
        @test Awkaline.command(String, "cat", "w.txt"; dir, env = both) == file("w.txt")
        @test Awkaline.command(String, "sort", "w.txt"; dir, env = both) == "a b \r\nc d\r\ne\rf \r\n"

        # the surroundings of the Julia process, and a value that it cannot have
        @test withenv(() -> awk(String, prog, "w.txt"; dir), "AWKALINE_CRLF" => "read") == "2[b]\n2[d]\n1[e\rf]\n"
        @test withenv(() -> grep(String, "-c", raw"d$", "w.txt"; dir), "AWKALINE_CRLF" => nothing) == "0\n"
        for (run_, status, start) ∈ ((awk, 2, "awk: fatal: "), (sed, 1, "sed: "), (grep, 2, "grep: "))
            err = IOBuffer()
            @test run_("p", "w.txt"; dir, env = at("yes"), stdout = devnull, stderr = err) == status
            @test String(take!(err)) == start * "AWKALINE_CRLF can be `read', `write' or `both'\n"
        end
    end
end
