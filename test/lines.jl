# Command lines after `@awk`, the way they are written in a shell.

withdata(dir -> cd(dir) do
    @test printed(() -> @awk '{ print $1 }' f1) == "alpha\nbeta\n\ngamma\nalpha\ndelta\n"
    @test printed(() -> @awk -F: '{ print $2 }' f2) == "b\n2\nx\n"
    @test printed(() -> @awk -F : -v OFS=- 'NR == 1 { $1 = $1; print }' f2) == "a-b-c\n"
    @test printed(() -> @awk -f lib.awk -e 'BEGIN { print lib("ab") }') == "abab\n"
    @test printed(() -> @awk "BEGIN { print \"double\", 1 + 1 }") == "double 2\n"
    @test printed(() -> @awk 'BEGIN { print "it'\''s" }') == "it's\n"
    @test printed(() -> @awk 'BEGIN { for (i = 1; i < ARGC; i++) print ARGV[i] }' a\ b "c d" 'e  f' g"h"'i' $'j\tk' --) == "a b\nc d\ne  f\nghi\nj\tk\n--\n"
    @test printed(() -> @awk '
        /alpha/ { n++ }         # a comment (
        END { print n }
    ' f1) == "2\n"
    @test printed(() -> @awk 'BEGIN { print "a", \
        "b" }') == "a b\n"
    @test printed(() -> @awk 'END { print NR }' \
        f1 f2) == "9\n"
    # patterns for file names
    @test printed(() -> @awk 'FNR == 1 { print FILENAME }' f*) == "f1\nf2\nf3\n"
    @test printed(() -> @awk 'FNR == 1 { print FILENAME }' f[12] 'f3') == "f1\nf2\nf3\n"
    @test printed(() -> @awk 'BEGIN { print ARGV[1] }' 'f*') == "f*\n"
    # redirections and pipes
    @test printed(() -> @awk '{ print $2 }' < f1 > out) == ""
    @test read("out", String) == "10\n20\n\n30\n5\n7\n"
    @awk 'BEGIN { print "more" }' >> out
    @test printed(() -> @awk 'END { print $0, NR }' out) == "more 7\n"
    @test printed(() -> @awk '$2 { print $2 }' f1 | sort -n | head -2) == "5\n7\n"
    @test printed(() -> @awk '{ print $1 }' f2 | @awk '{ print length($0) }') == "5\n5\n3\n"
    @test printed(() -> @awk '{ print "<" $0 ">" }' <<< "here $(1 + 1)") == "<here 2>\n"
    @test printed(() -> @awk 'BEGIN { print "x" > "/dev/stderr" }' 2>&1) == "x\n"
    @test printed(() -> @awk 'BEGIN { exit 1 }' || @awk 'BEGIN { print "second" }') == "second\n"
    @test printed(() -> @awk 'BEGIN { exit 1 }' && @awk 'BEGIN { print "second" }') == ""
    # the value
    s = @awk 'BEGIN { exit 3 }'
    @test s == 3 && s ≠ 0 && Int(s) == 3 && !success(s)
    @test (@awk 'BEGIN { exit 4 }') == 4
    @test @awk('BEGIN { exit 5 }') == 5
    @test success(@awk 'BEGIN { exit }')
    t = @awk 'BEGIN { exit 6 }'; @test t == 6
    # Julia's variables and expressions
    file = "f2"
    limit = 15
    files = ["f1", "f2"]
    @test printed(() -> @awk 'END { print NR }' $file) == "3\n"
    @test printed(() -> @awk 'END { print NR }' $files) == "9\n"
    @test printed(() -> @awk 'END { print NR }' ${file} "${file}") == "6\n"
    @test printed(() -> @awk -v limit=$limit '$2 > limit { print $1 }' f1) == "beta\ngamma\n"
    @test printed(() -> @awk -v x="$(limit + 1) $file" 'BEGIN { print x }') == "16 f2\n"
    @test printed(() -> @awk 'NR == '$(limit - 14)' { print $1 }' f1) == "alpha\n"
    @test printed(() -> @awk 'BEGIN { print ARGC - 1 }' $(String[]) $(1:3) $(2, 3)) == "5\n"
    @test printed(() -> @awk "BEGIN { print \"$file\", \"\$file\" }") == "f2 \$file\n"
    @test printed(() -> @awk 'BEGIN { print "$file" }') == "\$file\n"
    @test printed(() -> @awk 'BEGIN { print ARGV[1] }' "$(join(files, '+'))") == "f1+f2\n"
    f(name; n = 1) = @awk -v n=$n 'NR == n { print FILENAME ":" $1 }' $name
    @test printed(() -> f("f1"; n = 2)) == "f1:beta\n"
    @test printed(() -> foreach(f, files)) == "f1:alpha\nf2:a:b:c\n"
    # a command for a word
    @test printed(() -> @awk 'BEGIN { print ARGV[1] }' $(echo x y | tr a-z A-Z)) == "X\n"
    # assignments in front, which only the command gets to see
    @test printed(() -> LC_ALL=C @awk 'BEGIN { print length("αβ") }') == "4\n"
    @test printed(() -> (TZ=UTC0 X="a b" Y='c d' Z=$((1 + 1) * 3) @awk 'BEGIN { print strftime("%Z"), ENVIRON["X"], ENVIRON["Y"], ENVIRON["Z"] }')) == "UTC a b c d 6\n"
    @test !haskey(ENV, "Y")
    t = @awk 'BEGIN { exit 8 }'; TZ=UTC0 @awk 'BEGIN { print > "zero" }'
    @test t == 8 && filesize("zero") == 1
    s = LC_ALL=C @awk 'BEGIN { exit length("αβ") }'
    @test s == 4
    @test printed(() -> for i=1:2 @awk -v i=$i 'BEGIN { print i }'; end) == "1\n2\n"
    @test printed(() -> if s==4 @awk 'BEGIN { print "four" }'; end) == "four\n"
    # the end of the command
    @test printed(() -> (@awk 'BEGIN { print 1 }'; @awk 'BEGIN { print 2 }')) == "1\n2\n"
    # @awk 'in a comment' is left alone, and so is this: "@awk 'in a string'"
    @test "@awk 'in a string'" == string('@', "awk 'in a string'")
    @test "$(@awk 'BEGIN { exit 7 }')" == "ExitStatus(7)"
end)
@test (@__LINE__) == 76
