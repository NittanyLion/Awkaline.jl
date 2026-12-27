# Programs that are run while the package is precompiled, so that the first use is fast.

function workload(dir::String)
    lines = "alpha 1 2.5\nbeta 20 x\n\ngamma -3 0x1f\ndelta,1;2 3e2\n"
    write(joinpath(dir, "data"), lines)
    write(joinpath(dir, "lib.awk"), "function twice(x) { return 2 * x }\n")
    run_(args::String...; input::String = lines) =
        awkmain(collect(String, args), World(IOBuffer(input), IOBuffer(), IOBuffer(), dir, Dict{String,String}("LC_ALL" => "en_US.UTF-8", "HOME" => dir)))
    run_("{ print \$1 }", "data")
    run_("-F,", "-v", "x=5", "-v", "OFS=:", "NF > 1 { \$2 = x; print; print \$NF, NR, FNR, FILENAME }", "data", "y=3", "-")
    run_("-F", "[ ,]+", "/a/ && !/b/ { n++; s += \$2; a[\$1] = \$2 } END { print n, s, s / NR; for (k in a) print k, a[k] | \"sort\" }")
    run_("-f", "lib.awk", "-e", "BEGIN { print twice(4); x = \"a\" 1; x = x \"b\"; print length(x), length(), substr(x, 1, 2), index(x, \"1\") }")
    run_("""
        function fact(n) { return n <= 1 ? 1 : n * fact(n - 1) }
        function fill(a, n,   i) { for (i = 1; i <= n; i++) a[i] = i * i % 7 }
        BEGIN {
            fill(b, 20); n = asort(b, c); m = asorti(b, d, "@ind_num_desc"); print n, m, c[1], d[1], fact(10)
            printf "%d %5.2f %-8s|%c%c %x %o %e %g %i%%\\n", 42.9, 3.14159, "abc", 65, "xyz", 255, 8, 12345.678, 0.0001, "12abc"
            print toupper("abc"), tolower("ABC"), sprintf("%03d", 7), int(-3.7), sqrt(2), exp(1), log(10), sin(1), cos(1), atan2(1, 2)
            s = "hello world"; gsub(/o/, "[&]", s); print s; sub(/l+/, "L", s); print s; print gensub(/(h)(e)/, "\\\\2\\\\1", "g", s)
            print match("foobar", /o+/), RSTART, RLENGTH; match("foobar", /(o+)(b)/, g); print g[1], g[2, "start"]
            k = split("a:b:c", p, ":"); k += split("a1b22c", q, /[0-9]+/, seps); print k, p[3], q[2], seps[1]; k = split("  x  y ", w); k = split("abc", u, "")
            print strtonum("0x1F") + strtonum("017"), and(12, 10), or(12, 10), xor(12, 10), lshift(1, 4), rshift(16, 2), compl(0)
            print strftime("%Y-%m-%d %H:%M:%S", 0, 1), mktime("2020 01 02 03 04 05"), systime() > 0; srand(1); r = rand(); srand()
            print typeof(b), typeof(1), typeof("a"), typeof(untouched), isarray(b), 1e6, 1e300 * 10, 0.1 + 0.2, 100000000000000000000, -0
            while (i < 5) { i++; if (i == 2) continue; if (i == 4) break }
            do { i-- } while (i > 0)
            switch (i) { case 0: print "zero"; break; case /x/: print "x"; break; default: print "other" }
            mm[1, 2] = 3; if ((1, 2) in mm) print "in"; for (k in mm) { split(k, zz, SUBSEP); print zz[1], zz[2] }
            delete mm[1, 2]; delete b; print length(b), 2 ^ 10, 2 ** 3, 7 % 3, "a" < "b", 1 == 1.0, !x, x ~ "a", "10" < 9; x = y = 3; x += y; x -= 1; x *= 2; x /= 4; x ^= 2; x %= 5; print x++ + ++x, x-- - --x
            f = "fact"; print @f(5); print ENVIRON["HOME"] != "", PROCINFO["version"]; PROCINFO["sorted_in"] = "@ind_str_asc"; for (k in p) print k, p[k]
            nested[1][2] = 3; for (k in nested) for (l in nested[k]) print nested[k][l]; print substr("hello", 2), substr("hello", 0, 2), "αβγ" ~ /^.β/, length("αβγ"), toupper("αβγ")
        }""")
    run_("BEGIN { while ((getline line < \"data\") > 0) n++; close(\"data\"); print n; \"echo a b\" | getline; print \$2; \"date +%Y\" | getline y; close(\"date +%Y\"); getline; print; getline z; print z, NR }")
    run_("BEGIN { print \"b\\na\" | \"sort\"; close(\"sort\"); print \"x\" > \"out\"; print \"y\" >> \"out\"; close(\"out\"); system(\"cat out | tr a-z A-Z; rm out; echo \$HOME \\\"\$((1+2))\\\"\"); print \"e\" > \"/dev/stderr\"; printf \"%s\\n\", \"z\" | \"cat 1>&2\"; print \"c\" |& \"cat\"; close(\"cat\", \"to\"); \"cat\" |& getline q; print q; fflush() }")
    run_("BEGIN { RS = \"\"; FS = \"\\n\" } { print NR, NF, \$1 } END { print NR }")
    run_("BEGIN { RS = \"[;,]\" } { print; print RT }")
    run_("BEGIN { FIELDWIDTHS = \"2 3 *\" } { print \$2, \$3 }")
    run_("BEGIN { FPAT = \"([^,]+)|(\\\"[^\\\"]+\\\")\" } { print NF, \$1; \$3 = \"new\"; print; NF = 2; print }")
    run_("--csv", "{ print \$2 }"; input = "a,\"b, c\",d\n1,2,3\n")
    run_("BEGIN { IGNORECASE = 1; FS = \"\\t\" } /ALPHA/, /BETA/ { print NR \": \" \$0; next } { exit 3 } END { print \"end\" }")
    run_("NR == 2 { nextfile } { \$0 = toupper(\$0); print \$1; \$5 = \"five\"; print NF } BEGINFILE { print \"begin\" } ENDFILE { print FNR }", "data", "data")
    run_("BEGIN { print length(")
    run_("BEGIN { print 1 / 0 }")
    run_("BEGIN { getline x < \"nosuch\"; print ERRNO; f() } function f() { print substr(\"x\", -1), nofile(1) }")
    run_("--lint", "{ print \$1, y }", "data", "nosuch")
    run_("--posix", "{ print \$1 }", "data")
    run_("--traditional", "{ print \$1 }", "data")
    run_("-n", "{ print \$3 + 0 }", "data")
    run_("-b", "{ print length(\$0) }", "data")
    run_("-M", "BEGIN { print 2 ^ 100, 2 ^ 0.5, 7 % 3, int(-3.7), sqrt(2), 1 / 3, 10 < 9, -x; PREC = 100; printf \"%.20f %d %x\\n\", exp(1), 2 ^ 70, 255; print length(2 ^ 200), \"12\" + 1 }")
    run_("-o-", "function f(a) { return a + 1 } /x/ { if (\$1 > 2) print f(\$1) \"b\"; else { x[1] = -3; next } } # note\nEND { while (i < 3) i++ }")
    run_("-p-", "function f(a) { return a + 1 } /a/ { if (\$1 > 2) print f(\$1) \"b\"; else x[1] = -3; for (;;) break } END { for (k in x) print k }")
    run_("BEGIN { print strftime(\"%c %Z\", 0), mktime(\"2026 01 02 03 04 05\"); print strftime() > \"/dev/null\" }")
    # with the environment of the process, and through the macro and the function
    awkmain(["BEGIN { print 1 }"], World(IOBuffer(), IOBuffer(), IOBuffer(), dir, ENV))
    awk(String, "{ print \$1 }"; stdin = IOBuffer(lines))
    awk(["BEGIN { print 1 }"]; stdout = IOBuffer(), dir)
    code = "using Awkaline\nx = 1\nTZ=UTC0 @awk -v x=\$x '{ print \$1, \"\$x\" }' *.awk data 2>&1 | sort -u > out; y = @awk 'BEGIN {\n}' <<< \$(x + 1)\n"
    new, done = rewritelines(code)
    rewritelines("X=1 Awkaline.@diff -u a b; @sed 's/a/b/' data | @grep -c b\n")
    oldoffset(ncodeunits(new), done)
    list = statements(Meta.parseall(new; filename = "none"))
    installstatement(list, 2)
    callsinstall(:(Awkaline.install()))
    syntaxasked(Dict(SYNTAXVARIABLE => "1"))
    source = LineNumberNode(1, Symbol(joinpath(dir, "data")))
    commandtext((Meta.parse("raw\"x\""),), source)
    for text ∈ (" '{ print \$1, x }' *.awk data 2>&1 | sort -u > out", " -v x=\$x -f lib.awk 'BEGIN { print twice(x) }' < \$(x + 1)")
        expandline(text, LineNumberNode(1, :none))
    end
    expandline(" -n 's/a/b/p' data | grep -c b", LineNumberNode(1, :none), "", "sed")
    sed(String, "-n", "s/a/b/p"; stdin = IOBuffer(lines))
    grep(String, "-n", "a"; stdin = IOBuffer(lines))
    command("diff", "-u", "data", "lib.awk"; stdout = IOBuffer(), dir)
    Awkalinesort(String, "-u", "data"; dir)
    P = ShellParser("awk '{ print \$1 }' *.awk data | sort -u > out"; julia = true)
    runline(parseline(P), Pair{String,Any}["x" => Some{Any}(1)], Any[], World(IOBuffer(lines), IOBuffer(), IOBuffer(), dir, ENV))
    return
end

if isdefined(Base, :generating_output) ? Base.generating_output() : true
    let dir = mktempdir()
        try
            workload(dir)
        finally
            rm(dir; recursive = true, force = true)
        end
    end
    precompile(awkmain, (Vector{String},))
    precompile(runline, (ShNode, Vector{Pair{String,Any}}, Vector{Any}))
    precompile(awk, (Type{String}, String))
    precompile(awk, (String,))
    precompile(sed, (String, String))
    precompile(grep, (String, String))
    precompile(command, (String, String))
    precompile(isscript, (String,))
    precompile(Tuple{typeof(lowerhook), Expr, Module, String, Vararg{Any}})
    precompile(unread, (String, String))
    precompile(install, ())
    precompile(installhooks, (Bool,))
    precompile(preparescript, (Bool,))
    precompile(continuehere, (String, Vector{Tuple{LineNumberNode,Any}}))
    precompile(finishscript, (Module, String, Vector{Tuple{LineNumberNode,Any}}))
    precompile(continuescript, (Module, Meta.ParseError))
end
