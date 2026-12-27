# Command lines after `@sed`, `@grep` and the macros of the other commands.

"A macro of that name from elsewhere: the difference of two numbers."
macro diff(a, b)
    return :($(esc(a)) - $(esc(b)))
end

withdata(dir -> cd(dir) do
    # the two that are exported
    @test printed(() -> @sed 's/a/A/' f2) == "A:b:c\n1:2:3\n:x:\n"
    @test printed(() -> @sed -n '/^alpha/s/ .*//p' f1) == "alpha\nalpha\n"
    @test printed(() -> @sed -E -e 's/^([a-z]+) ([0-9]+).*/\2 \1/' -e '/^$/d' f1) == "10 alpha\n20 beta\n30 gamma\n5 alpha\n  delta   7   \n"
    @test printed(() -> @sed '
        1d
        $!d
    ' f2) == ":x:\n"
    @test printed(() -> @grep -n 'alpha' f1) == "1:alpha 10 red\n5:alpha 5 green\n"
    @test printed(() -> @grep -c red f1 f2) == "f1:2\nf2:0\n"
    @test printed(() -> @grep -E -o '[0-9]+' f1 | sort -n | @sed -n '1p;$p') == "5\n30\n"
    @test printed(() -> @grep -v '^$' f1 | @grep -c .) == "5\n"
    @test printed(() -> @sed 's/:/ /g' < f2 > out) == ""
    @test read("out", String) == "a b c\n1 2 3\n x \n"
    # the value
    @test (@grep -q beta f1) == 0 && (@grep -q nosuch f1) == 1 && (@grep -q x nosuchfile 2> /dev/null) == 2
    s = @sed -n '$=' f1 > /dev/null
    @test s == 0 && success(s) && !success(@sed 's/x/' f1 2> /dev/null)
    @test @sed('q5' f1 > /dev/null) == 5
    # Julia's variables and expressions, and assignments in front
    file = "f2"
    old = "b"
    @test printed(() -> @sed "s/$old/$(uppercase(old))/" $file | @grep -n B) == "1:a:B:c\n"
    @test printed(() -> @grep -c . $(["f1", "f2"])) == "f1:5\nf2:3\n"
    @test printed(() -> LC_ALL=C @sed 's/b/B/' <<< abc) == "aBc\n"
    t = LC_ALL=C @grep -q a <<< b
    @test t == 1
    # in place
    @sed -i.bak 's/:/-/g' f2
    @test read("f2", String) == "a-b-c\n1-2-3\n-x-\n" && read("f2.bak", String) == "a:b:c\n1:2:3\n:x:\n"
    # the macros of the other commands, with the name of the package
    @test printed(() -> Awkaline.@sort -k2,2n f1 | Awkaline.@head -2) == "\nalpha 5 green\n"
    @test printed(() -> @Awkaline.cut -d: -f2 f2.bak) == "b\n2\nx\n"
    @test (Awkaline.@cmp -s f1 f1) == 0 && (Awkaline.@cmp -s f1 f2) == 1
    write("g1", "a\nb\nc\n")
    write("g2", "a\nB\nc\n")
    @test printed(() -> Awkaline.@diff g1 g2) == "2c2\n< b\n---\n> B\n"
    @test success(Awkaline.@diff -q g1 g1) && (Awkaline.@diff -q g1 g2 > /dev/null) == 1
    @test printed(() -> Awkaline.@printf '%s-%d\n' x 3) == "x-3\n"
    @test printed(() -> Awkaline.@test -f g1 && Awkaline.@echo yes) == "yes\n"
    @test printed(() -> Awkaline.@seq 3 | Awkaline.@tac | @Awkaline.paste -s -d+) == "3+2+1\n"
    @test printed(() -> X=5 Awkaline.@printenv X) == "5\n"
    @test printed(() -> TZ=UTC0 Awkaline.@date -d @0 +%Y) == "1970\n"
    n = 2
    @test printed(() -> Awkaline.@head -n $n g1) == "a\nb\n"
    @test printed(() -> Awkaline.@wc -l < g1) == "3\n"
    Awkaline.@rm g1 g2; @test !isfile("g1") && !isfile("g2")
    # a macro of another package with the name of a command is left alone
    @test (@diff 5 3) == 2
    @test (@diff(5, 3)) == 2
    @test "$(@grep -q x <<< y)" == "ExitStatus(1)"
end)
@test (@__LINE__) == 61
