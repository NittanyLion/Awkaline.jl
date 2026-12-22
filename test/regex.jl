# The engine for regular expressions: leftmost-longest, as POSIX asks for.

using Awkaline: awkmain, World

"Where a regular expression first matches: start and length, `(0, -1)` for nowhere."
function place(regex, text; options = String[])
    out = awk(String, options, raw"BEGIN { match(ARGV[2], ARGV[1]); print RSTART, RLENGTH }", regex, text)
    return Tuple(parse.(Int, split(out)))
end

@test place("b+", "abbbc") == (2, 3)
@test place("x", "abc") == (0, -1)
@test place("", "abc") == (1, 0)
@test place("a|ab|abc", "xabcd") == (2, 3)                  # the longest, not the first alternative
@test place("(a|ab)(c|bcd)", "abcd") == (1, 4)
@test place("(a*)(ab)*(b*)", "abb") == (1, 3)
@test place("a*?", "aaa") == (1, 3)                         # `?` after `*` is not special
@test place("^b", "ab") == (0, -1) && place("b\$", "ab") == (2, 1)
@test place("a{2,3}", "aaaa") == (1, 3) && place("a{2}", "a") == (0, -1) && place("a{,2}", "aaa") == (1, 2)
@test place("a{x", "a{x") == (1, 3)                         # a brace that is no repetition
@test place("[]a]+", "x]a]") == (2, 3) && place("[^]a]", "]ab") == (3, 1)
@test place("[a-c]+", "xabcd") == (2, 3) && place("[a\\]]+", "xa]") == (2, 2)
@test place("[[:digit:]]+", "ab123") == (3, 3) && place("[^[:alpha:]]", "ab1") == (3, 1)
@test place("\\<b\\w*\\>", "abc bcd") == (5, 3) && place("\\Bc", "abc") == (3, 1) && place("\\yb", "ab b") == (4, 1)
@test place("β+", "αββγ") == (2, 2) && place(".", "ø") == (1, 1) && place("[α-γ]+", "xαβγδ") == (2, 3)
@test place("(((a)))", "a") == (1, 1) && place("()", "a") == (1, 0) && place("a||b", "b") == (1, 1)
@test place("ΣΑ", "x σα"; options = ["-v", "IGNORECASE=1"]) == (3, 2)
@test place("a.c", "a\nc") == (1, 3)                        # a newline is a character like others

# a search takes time in proportion to the length of the text, whatever the expression
@test place("(a*)*b", "a"^20_000) == (0, -1)
@test place("(a|aa)+\$", "a"^20_000 * "b") == (0, -1)
@test place("(x+x+)+y", "x"^20_000) == (0, -1)

@test awk("BEGIN { print \"a\" ~ \"(\" }"; stdout = devnull, stderr = devnull) == 2     # an error, not an exception
