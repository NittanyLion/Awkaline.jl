# The manual of Awkaline.jl

Awkaline.jl is awk, written in Julia. `@awk` takes the place of `awk` on a command line, and the rest of the
line stays the same. This manual describes how to use it, the awk language with the extensions of GNU Awk, and
the small shell that comes with the package. `@sed` and `@grep` do the same for sed and grep, and the other
commands of that shell are macros too, such as `Awkaline.@diff`.

The examples are run by the tests of the package. What an example prints is in the box below it; no box means
that it prints nothing.

**Contents**

1. [Getting started](#1-getting-started)
2. [The line after `@awk`](#2-the-line-after-awk)
3. [Options](#3-options)
4. [The language](#4-the-language)
5. [Variables](#5-variables)
6. [Functions](#6-functions)
7. [Topics](#7-topics): CSV, fixed columns, the order of an array, time, big numbers, commands that answer, the
   network, changing files, listings and checks, the sandbox, other languages
8. [Libraries](#8-libraries)
9. [The shell and its commands](#9-the-shell-and-its-commands)
10. [The environment](#10-the-environment)
11. [Exit status and errors](#11-exit-status-and-errors)
12. [Differences from GNU Awk](#12-differences-from-gnu-awk)
13. [Speed](#13-speed)

## 1. Getting started

The package needs Julia 1.10 or later, and no other package.

```
using Pkg
Pkg.add("Awkaline")
```

Awk reads its input line by line. A program consists of rules, each with a pattern and an action in braces: for
every line that fits the pattern, the action is carried out. `$1` is the first word of the line, `$2` the second,
and `$0` the whole line.

The examples use three small files. `staff.txt` has a name, a department and a salary:

```text file=staff.txt
Ann    sales   3100
Bea    lab     4200
Carl   sales   2800
Dora   lab     3900
Emil   office  2500
```

`words.txt` has some words:

```text file=words.txt
one two three
four five
six
```

and `stock.csv` has values between commas:

```text file=stock.csv
item,price,note
"cup, large",4.50,"says ""hello"""
plate,3,
```

Load the package and call `Awkaline.install()`, once. From then on `@awk` works like `awk` in a shell:

```julia
using Awkaline
Awkaline.install()
@awk '{ print $1 }' staff.txt
```

```text
Ann
Bea
Carl
Dora
Emil
```

> **`Awkaline.install()` comes first.** A line such as `@awk '{ print $1 }' staff.txt` is not Julia syntax, and
> loading the package does not change how Julia reads code. `Awkaline.install()` does, for the rest of the
> session; without it such a line is a `ParseError`. Setting the environment variable `AWKALINE_SYNTAX` to `1`
> has the package call it when it is loaded. Both are described under
> [`Awkaline.install()` and `AWKALINE_SYNTAX`](#awkalineinstall-and-awkaline_syntax).

```julia
@awk '$3 > 3000 { print $1 " earns " $3 }' staff.txt
```

```text
Ann earns 3100
Bea earns 4200
Dora earns 3900
```

```julia
@awk '{ sum[$2] += $3 } END { for (d in sum) print d, sum[d] }' staff.txt | sort
```

```text
lab 8100
office 2500
sales 5900
```

```julia
@awk 'END { print NR " lines" }' staff.txt words.txt
```

```text
8 lines
```

## 2. The line after `@awk`

Everything after `@awk` is read as a shell reads it, up to the end of the command.

### Words and quotes

| written | what it is |
|---|---|
| `'...'` | the text as it is. Nothing in it is special, so this is the place for the program. |
| `"..."` | text in which only `$name`, `$(...)` and `\` are special |
| `$'...'` | text with escapes such as `\n`, `\t`, `\'` and `\x41` |
| `\x` | the character `x`, without its special meaning |
| `*`, `?`, `[a-z]` | the names of the files that fit, or the text itself when none does |
| `~` | your home folder |

A program between quotes may go on over several lines:

```julia
@awk '
    $2 == "lab" { n++; total += $3 }
    END         { print n " in the lab, " total / n " on average" }
' staff.txt
```

```text
2 in the lab, 4050 on average
```

```julia
@awk '{ n += NF } END { print n, "words in", ARGC - 1, "files" }' *.txt
```

```text
21 words in 2 files
```

### Where the command ends

The command ends at the end of the line, at `;`, at a comment that starts with `#`, before `|>`, and at a closing
parenthesis that it did not open. So it can be a part of a Julia expression:

```julia
found = success(@awk '$1 == "Dora" { yes = 1 } END { exit !yes }' staff.txt)
println(found)
@awk 'BEGIN { print "one" }'; @awk 'BEGIN { print "two" }'      # a comment of Julia
```

```text
true
one
two
```

### Files and pipes

| written | meaning |
|---|---|
| `< file` | read the standard input from a file |
| `> file`, `>> file` | write to a file, or add to it |
| `2> file` | write the errors to a file |
| `2>&1`, `&> file` | send the errors to where the output goes, or both to a file |
| `<<< word` | read this text |
| `<<END` | read the lines that follow, up to a line `END`; with `<<'END'` nothing in them is special |
| `a \| b` | what `a` prints is the input of `b` |
| `a && b`, `a \|\| b` | `b` only if `a` went well, or only if it did not |

After `|`, `&&` and `||` comes another `@awk` (or `awk`), or one of the commands of
[section 9](#9-the-shell-and-its-commands).

```julia
@awk '{ print $3, $1 }' staff.txt | sort -n | head -n 2 > lowest.txt
@awk '{ print NR ": " $0 }' < lowest.txt
```

```text
1: 2500 Emil
2: 2800 Carl
```

```julia
@awk '{ print $2 "-" $1 }' <<< "a b"
@awk '{ print toupper($0) }' <<END
some text
in two lines
END
```

```text
b-a
SOME TEXT
IN TWO LINES
```

```julia
@awk '/Zoe/ { f = 1 } END { exit !f }' staff.txt || echo "no Zoe here"
```

```text
no Zoe here
```

An assignment in front changes the environment of this command only:

```julia
TZ=UTC0 @awk 'BEGIN { print strftime("%H:%M", 0), ENVIRON["TZ"] }'
```

```text
00:00 UTC0
```

### Values from Julia

Outside single quotes, `$name` is the Julia variable of that name and `$(...)` is any Julia expression. An array
gives one word for each element. A value is never cut in pieces, whatever characters it has.

```julia
limit = 3000
files = ["staff.txt", "words.txt"]
@awk -v limit=$limit '$3 > limit { print $1 }' staff.txt
@awk 'FNR == 1 { print FILENAME }' $files
@awk -v title="Above $limit" 'BEGIN { print title }'
@awk 'BEGIN { print ARGV[1] + 1 }' $(2 * 21)
```

```text
Ann
Bea
Dora
staff.txt
words.txt
Above 3000
43
```

A name that is not a Julia variable is looked up in the environment, as in `$HOME`. When it is not there either,
Julia throws an `UndefVarError`. When the text in `$(...)` is not Julia but a command, the output of the command is
used, as in a shell:

```julia
@awk 'BEGIN { print ARGV[1] }' $(echo abc | tr a-c x-z)
```

```text
xyz
```

In a script, `$1`, `$2`, ... `$@` and `$#` are its arguments, and `$?` is the status of the `@awk` before.

### The result

The value of `@awk` is an `ExitStatus`. It can be compared with a number, `Int` converts it, and `success` tells
whether it is 0. The REPL does not show it.

```julia
status = @awk 'BEGIN { exit 3 }'
println(status == 3, " ", success(status), " ", Int(status) + 1)
```

```text
true false 4
```

### The function `awk`

`awk` does the same for arguments that are Julia values, each of which is one word. With `String` as the first
argument it returns the output:

```julia
awk("-v", "OFS=-", raw"NR < 3 { print $1, $2 }", "staff.txt")
total = awk(String, raw"{ s += $3 } END { print s }", "staff.txt")
println(parse(Int, total))
println(repr(awk(String, raw"{ print $2 }"; stdin = IOBuffer("a b\nc d\n"))))
```

```text
Ann-sales
Bea-lab
16500
"b\nd\n"
```

The keywords are `stdin`, `stdout` and `stderr`, which take any `IO`; `dir`, the folder where relative names of files
begin; and `env`, a dictionary to use as the environment. In a string with the prefix `raw`, `$` and `\` need no backslash.

### Macros for `sed`, `grep` and the other commands

The commands of the [small shell](#9-the-shell-and-its-commands) can stand at the start of a line as well. `@sed` and
`@grep` are exported, as are the functions `sed` and `grep`. What follows them is read as the line after `@awk` is:
the same quotes, patterns for file names, redirections, pipes, assignments in front, and `$name` and `$(...)` for
values from Julia. The value is an `ExitStatus`, and the functions take the arguments and keywords that `awk` takes.

```julia
@sed -n 's/sales/SALES/p' staff.txt
@grep -n 'lab' staff.txt | @sed 's/:/: /'
println(success(@grep -q Dora staff.txt))
print(grep(String, "-c", "o", "words.txt"))
println(repr(sed(String, "s/b/B/"; stdin = IOBuffer("abc\n"))))
```

```text
Ann    SALES   3100
Carl   SALES   2800
2: Bea    lab     4200
4: Dora   lab     3900
true
2
"aBc\n"
```

The other programs of the shell are macros too: every command in the table of
[the other commands](#the-other-commands), and `echo`, `printf`, `pwd` and `test`. These macros are not exported, and
a command line after one of them is read only when the name of the package stands in front of it, as
`Awkaline.@diff` or `@Awkaline.diff`.

Each of them has a function too, which is exported: `Awkaline` with the name of the command behind it and no dot
in between, as in `Awkalinediff` and `Awkalinesort`. A function `diff` or `sort` would stand in the way of Julia's
own. `Awkaline.command` is the same function for all of them, with the name of the command as its first argument:
`Awkalinediff("-u", "a", "b")` is `Awkaline.command("diff", "-u", "a", "b")`.

```julia
Awkaline.@sort -k3,3nr staff.txt | Awkaline.@head -2
Awkaline.@printf '%s has %d lines\n' staff.txt $(countlines("staff.txt"))
print(Awkalinewc(String, "-l", "staff.txt"))
println(Awkalinediff("-q", "staff.txt", "words.txt") == 1)
print(Awkaline.command(String, "wc", "-w", "words.txt"))
```

```text
Bea    lab     4200
Dora   lab     3900
staff.txt has 5 lines
5 staff.txt
Files staff.txt and words.txt differ
true
6 words.txt
```

A name such as `@diff`, `@sort`, `@printf` or `@test` by itself is left to the package that defines it: after
`using Printf`, `@printf "%d\n" 3` is still the macro of Printf. After a `|` no macro is needed, and `sort`, `@sort`
and `Awkaline.@sort` all name the same command there. The commands that only mean something within a shell, such
as `cd`, `read` and `exit`, are not macros.

### `Awkaline.install()` and `AWKALINE_SYNTAX`

Julia cannot read a line such as `@awk '{ print $1 }' file` by itself, and a macro gets its arguments only after
Julia has read them. **Loading the package leaves Julia's parser as it is.** There are two ways to make Julia read
such lines: the function `Awkaline.install()` and the environment variable `AWKALINE_SYNTAX`.

**`Awkaline.install()`** puts the package in front of Julia's parser, for the rest of the session. Text with `@awk`
and a command line behind it is turned into a string literal, `@awk(raw"...")`; all other code reaches Julia's parser
unchanged. Code that was read before the call stays as it was, and a second call does nothing. What is said here
of `@awk` holds for `@sed` and `@grep`, and for the macros of the other commands when the name of the package
stands in front of them, as in `Awkaline.@diff`.

```
using Awkaline
Awkaline.install()
```

Call it once, after `using Awkaline` and before Julia reads the first line that needs it:

* at the REPL and in notebooks; it holds from the next input or cell on;
* in a script that is run with `julia script.jl`, as a statement of its own above the first line with `@awk`;
* before the `include` of a file that has such lines;
* in a package, before the `include` of its files that have such lines. The package is then in front of the parser
  while that package is precompiled, and not in the session that loads it.

**`AWKALINE_SYNTAX`** makes loading the package call `Awkaline.install()`, so that `using Awkaline` is all it takes:

```
export AWKALINE_SYNTAX=1
```

The values `1`, `true`, `yes` and `on` do that, in small or capital letters; any other value, or none, leaves the
parser alone. The variable is read once, when the package is loaded: set it in the shell, or in Julia with
`ENV["AWKALINE_SYNTAX"] = "1"` before `using Awkaline`. It holds for every session that loads the package, also when
another package is the one that loads it. An assignment in front of `@awk` comes too late for it.

A script with `Awkaline.install()` in it runs on any computer; one that counts on the variable runs only where the
variable is set.

A line with `@awk` as in a shell does not work where Julia has read it before `Awkaline.install()` ran:

* in the same `-e` argument as `Awkaline.install()`. Use two:
  `julia -e 'using Awkaline; Awkaline.install()' -e "@awk ..."`;
* in the main file of a package, or in an included file that is the first to call `Awkaline.install()`. Put the lines
  with `@awk` in a file of their own and include it after the call;
* on Julia before 1.13, in a script that calls `Awkaline.install()` from within another statement, such as an `if` or
  a function; with the variable, in a script that loads the package in another way than with `using` or `import` as a
  statement of its own; and in a script that Julia reads from standard input.

Without `Awkaline.install()` and without the variable, such a line is a `ParseError` of Julia. A line that happens to
be Julia as well, such as `@awk '1' file`, where `'1'` is a character, still runs if it is in a file, and is otherwise
an error that names `Awkaline.install()`.

Everywhere else, use the function `awk`, or give the line as a literal, which Julia can read by itself:

```julia
@awk raw"'{ print $1 }' words.txt"
@awk `'{ print $2 }' words.txt`
```

```text
one
four
six
two
five

```

## 3. Options

```
@awk [options] 'program' [file ...]
@awk [options] -f progfile [file ...]
```

| option | long form | meaning |
|---|---|---|
| `-F fs` | `--field-separator=fs` | what separates the fields; the same as the variable `FS` |
| `-v var=val` | `--assign=var=val` | set a variable before the program starts |
| `-f file` | `--file=file` | read the program from a file; may be repeated |
| `-e text` | `--source=text` | a part of the program, for use next to `-f` and `-i` |
| `-i file` | `--include=file` | the same as `@include "file"` in the program |
| `-l lib` | `--load=lib` | load a [library](#8-libraries) |
| `-E file` | `--exec=file` | like `-f`, but it ends the options, and `var=val` after it is no assignment |
| `-k` | `--csv` | the input has comma-separated values |
| `-b` | `--characters-as-bytes` | one byte is one character |
| `-M` | `--bignum` | numbers of any size and precision |
| `-n` | `--non-decimal-data` | in the input, `0x11` and `011` are numbers in base 16 and 8 |
| `-N` | `--use-lc-numeric` | the decimal point of the locale |
| `-c` | `--traditional` | only what the awk of Bell Labs had |
| `-r` | `--re-interval` | with `-c`: `{n,m}` in regular expressions all the same |
| `-P` | `--posix` | only what POSIX has |
| `-S` | `--sandbox` | no `system`, no files or commands to write to or read from, no libraries |
| `-L[how]` | `--lint[=how]` | warn about doubtful code; `how` can be `fatal`, `invalid` or `no-ext` |
| `-t` | `--lint-old` | warn about what the first version of awk did not have |
| `-o[file]` | `--pretty-print[=file]` | write the program in a tidy form, to `awkprof.out` or `file` |
| `-p[file]` | `--profile[=file]` | the same after the run, with the number of times that each part was done |
| `-d[file]` | `--dump-variables[=file]` | write the global variables at the end, to `awkvars.out` or `file` |
| `-g` | `--gen-pot` | write the texts of the program that are to be translated |
| `-O`, `-s` | `--optimize`, `--no-optimize` | accepted, without effect |
| `-h`, `-V`, `-C` | `--help`, `--version`, `--copyright` | information about the package |

A long option may be shortened as long as it is clear which one is meant. `--` ends the options.

After the program come the names of files, `-` for the standard input, and assignments `var=value`, which are done
when awk gets to them. Without files, awk reads the standard input.

```julia
@awk 'FNR == 1 { print $3, unit }' unit=EUR staff.txt unit=USD staff.txt
```

```text
3100 EUR
3100 USD
```

```julia
write("double.awk", "function double(x) { return 2 * x }\n")
@awk -f double.awk -e '{ print $1, double($3) }' staff.txt | head -n 2
```

```text
Ann 6200
Bea 8400
```

## 4. The language

This is a summary. The full story is in the POSIX standard and, for the extensions, in the manual of GNU Awk.

### Rules

A program is a list of rules `pattern { action }` and of functions. Without a pattern, the action is done for every
record; without an action, the record is printed.

| pattern | when |
|---|---|
| `BEGIN`, `END` | before the first and after the last record |
| `BEGINFILE`, `ENDFILE` | before and after each file |
| `/regex/` | the record matches |
| `expression` | the value is not 0 and not empty |
| `from, to` | from a record that fits the first pattern up to one that fits the second |

```julia
@awk 'NR == 2, /Dora/ { print NR, $1 }' staff.txt
@awk 'BEGINFILE { printf "%s: ", FILENAME } ENDFILE { print FNR }' staff.txt words.txt
```

```text
2 Bea
3 Carl
4 Dora
staff.txt: 5
words.txt: 3
```

Statements are separated by a new line or `;`, and `#` starts a comment. A line goes on after `,`, `{`, `&&`, `||`, `do` and
`else`, and after a backslash.

### Records and fields

The input is cut into records at `RS`, normally the end of the line, and a record into fields at `FS`.

| `FS` | fields are separated by |
|---|---|
| `" "` | blanks, tabs and line ends, any number of them; those at the two ends do not count |
| one other character | that character |
| a longer text, as `"[,;]"` or `", *"` | what matches this regular expression |
| `""` | nothing: each character is a field |

`RS` can be one character, a regular expression, or `""` for paragraphs with empty lines between them. `RT` is the text
that ended the record. `NF` is the number of fields, so `$NF` is the last one. When a field is changed, `$0` is put
together again with `OFS`:

```julia
@awk '{ $2 = "-"; print; print NF, $NF }' <<< "a b c"
@awk -v OFS=, '{ $1 = $1 } 1' <<< "a   b  c"
@awk -F'[:;]' '{ print $2 }' <<< "a:b;c"
@awk -v RS= '{ print NR ": " $1 " ... " $NF }' <<END
one two
three

four
END
```

```text
a - c
3 c
a,b,c
b
1: one ... three
2: four ... four
```

To describe the fields themselves instead of what is between them, set `FPAT`; for fields of a fixed width, see
[columns of a fixed width](#columns-of-a-fixed-width).

A text file from Windows ends its lines with `\r\n`. The record still ends at the `\n`, on every system, Windows
included, so the `\r` stays at the end of the record: glued to the last field, or a field of its own when a blank
comes before it. To drop the `\r`, make it part of `RS`:

```julia
text = "a b \r\nc d \r"
@awk '{ print NF }' <<< $text
@awk -v 'RS=\r?\n' '{ print NF }' <<< $text
```

```text
3
3
2
2
```

With `--csv` the `\r` is dropped without that. To have it dropped from all that `awk`, `sed` and `grep` read, see
[the line ends of Windows](#the-line-ends-of-windows).

### Values

A value is a number or a string, and it changes from one into the other as needed: `"3 apples" + 1` is 4. A variable
that was never set is both `0` and `""`. What comes from the input and looks like a number is compared as a number. To
force the type, add 0 or join `""`:

```julia
@awk '{ print ($1 < $2), ($1 "" < $2 "") }' <<< "9 10"
@awk 'BEGIN { print "3 apples" + 1, length(nothing), nothing + 0; print 1 / 3, 1e6, 2^53, 0.1 + 0.2 }'
```

```text
1 0
4 0 0
0.333333 1000000 9007199254740992 0.3
```

`CONVFMT` is the format for a number that becomes a string, and `OFMT` the one for `print`. A whole number is shown with
all its digits.

### Operators

From those that bind most to those that bind least:

| operators | |
|---|---|
| `(...)` | grouping |
| `$` | field |
| `++` `--` | add or subtract 1, before or after a variable |
| `^` `**` | power, from right to left |
| `!` `+` `-` | not, sign |
| `*` `/` `%` | product, quotient, remainder |
| `+` `-` | sum, difference |
| a blank or nothing | join two strings |
| `<` `<=` `==` `!=` `>` `>=` | comparison |
| `~` `!~` | matches a regular expression, or does not |
| `in` | is an index of an array |
| `&&` | and |
| `\|\|` | or |
| `? :` | choice |
| `=` `+=` `-=` `*=` `/=` `%=` `^=` `**=` | assignment, from right to left |

```julia
@awk 'BEGIN { print 2^3^2, -2^2, 7 % 3, 1 " " 2 + 3, (5 > 3 ? "yes" : "no") }'
```

```text
512 -4 1 1 5 yes
```

In `print a > b` the `>` writes to a file, so a comparison needs parentheses there.

### Regular expressions

| written | matches |
|---|---|
| `.` | any character |
| `[abc]`, `[a-z]`, `[^0-9]` | one of these; `^` means none of these |
| `[[:alpha:]]` | a class: `alpha` `digit` `alnum` `upper` `lower` `space` `blank` `punct` `print` `graph` `cntrl` `xdigit` |
| `^`, `$` | the beginning and the end of the text |
| `*`, `+`, `?`, `{2}`, `{2,}`, `{2,5}` | the item before it, that many times |
| `(...)`, `a\|b` | a group; one or the other |
| `\y`, `\B`, `\<`, `\>` | a border of a word, no border, the beginning and the end of a word |
| `\w`, `\W`, `\s`, `\S` | a character of a word or not, a blank or not |
| `` \` ``, `\'` | the beginning and the end of the text |

A match is the leftmost one, and the longest of those. A string can be a regular expression too, as in `$1 ~ "^a"`; in a
string each backslash has to be written twice. `@/.../` is a regular expression as a value, for a variable or an argument.
`IGNORECASE = 1` makes upper and lower case the same.

```julia
@awk '$1 ~ /^[A-C]/ && !/lab/' staff.txt
@awk '{ r = @/o+/; print gsub(r, "0"), $0, typeof(r); if (match("foo bar", /o+/)) print RSTART, RLENGTH }' <<< "book shop"
```

```text
Ann    sales   3100
Carl   sales   2800
2 b0k sh0p regexp
2 2
```

### Arrays

The index of an array is a string, so anything can be one. `a[i, j]` joins two of them with `SUBSEP`, and `a[i][j]` is an
array in an array.

```julia
@awk '{ n[$2]++; pay[$2][$1] = $3 }
      END {
          print length(n), n["lab"], ("garden" in n)
          for (who in pay["office"]) print who, pay["office"][who]
          delete n["lab"]; print length(n)
      }' staff.txt
```

```text
3 2 0
Emil 2500
2
```

`for (i in a)` goes through an array in an order that a program should not rely on; see
[the order of an array](#the-order-of-an-array).

### Statements

| statement | |
|---|---|
| `if (c) a; else b` | |
| `while (c) a`, `do a while (c)` | |
| `for (i = 1; i <= n; i++) a` | |
| `for (i in array) a` | |
| `switch (x) { case 1: a; break; case /re/: b; break; default: c }` | without `break` it goes on with the next case |
| `break`, `continue` | leave the loop, or go on with its next round |
| `next`, `nextfile` | go on with the next record, or the next file |
| `exit n` | go to the `END` rules, or stop when in one |
| `delete a[i]`, `delete a` | remove one element, or all of them |
| `return x` | leave a function |

```julia
@awk '{ switch ($2) { case "lab": k = "L"; break; case /^s/: k = "S"; break; default: k = "?" }
        printf "%s%s ", k, NR }
      END { print "" }' staff.txt
```

```text
S1 L2 S3 L4 ?5 
```

### Your own functions

```julia
@awk 'function area(w, h,    s) {      # s is local: a parameter that no caller gives
          s = w * h
          return s
      }
      function clear(a) { delete a }   # an array is not copied
      BEGIN { print area(3, 4); x["a"] = 1; clear(x); print length(x); f = "area"; print @f(2, 5) }'
```

```text
12
0
10
```

In a call there is no blank between the name of your own function and `(`. `@f(...)` calls the function whose name is
in `f`.

### Printing

`print` puts `OFS` between its arguments and `ORS` behind them. `printf` follows a format:

| | |
|---|---|
| `%d` `%i` | whole number |
| `%f` `%e` `%g` | number with a decimal point, with a power of ten, the shorter of the two |
| `%s` | string |
| `%c` | the first character, or the character with this number |
| `%o` `%x` `%X` `%u` `%a` | base 8, base 16, whole number, base 16 with a power of two |
| `%%` | a percent sign |

Between `%` and the letter there can be `-` (at the left), `+` (always a sign), a blank, `0` (zeros in front), `#`, `'`
(groups of thousands), a width, and `.` with a precision. `*` takes the width from the arguments, and `%2$s` is the second
argument.

```julia
@awk '{ printf "%-6s|%8.2f|%05d\n", $1, $3 / 7, NR }' staff.txt | head -n 2
@awk 'BEGIN { printf "%c%c %x %e %*d\n", "A", 66, 255, 1234.5, 6, 42; printf "%2$s %1$s\n", "world", "hello" }'
```

```text
Ann   |  442.86|00001
Bea   |  600.00|00002
AB ff 1.234500e+03     42
hello world
```

`print > "file"`, `print >> "file"`, `print | "command"` and `print |& "command"` write elsewhere. A file or a command stays
open until `close` or the end of the program. The names `/dev/stdout`, `/dev/stderr` and `/dev/fd/3` are the streams of awk
itself.

```julia
@awk '{ print $1 > ($2 ".out") }
      END { close("lab.out"); while ((getline x < "lab.out") > 0) print "lab:", x }' staff.txt
```

```text
lab: Bea
lab: Dora
```

### Reading with `getline`

| | reads | sets |
|---|---|---|
| `getline` | the next record | `$0` `NF` `NR` `FNR` `RT` |
| `getline x` | the next record | `x` `NR` `FNR` `RT` |
| `getline < "file"` | from a file | `$0` `NF` `RT` |
| `getline x < "file"` | from a file | `x` `RT` |
| `"cmd" \| getline` | what a command prints | `$0` `NF` `NR` `RT` |
| `"cmd" \| getline x` | what a command prints | `x` `NR` `RT` |
| `"cmd" \|& getline` | from a command that also reads | as with `\|` |

The value is 1 for a record, 0 at the end, and −1 for an error, with the reason in `ERRNO`.

```julia
@awk 'BEGIN {
          while (("sort -r words.txt" | getline line) > 0) print "sorted: " line
          if ((getline x < "missing.txt") < 0) print ERRNO
      }'
```

```text
sorted: six
sorted: one two three
sorted: four five
No such file or directory
```

### Several source files

`@include "file"` puts another file in this place; it is looked for in the folders of `AWKPATH`. `@load "lib"` loads a
[library](#8-libraries). `@namespace "name"` keeps the names of a file apart: its variable `x` is `name::x` for the others.

```julia
write("count.awk", """
@namespace "count"
function up() { return ++n }
""")
@awk '@include "count.awk"
      BEGIN { count::up(); print count::up(), count::n, n + 0 }'
```

```text
2 2 0
```

## 5. Variables

Awk sets these, and a program can change most of them:

| variable | meaning |
|---|---|
| `NR`, `FNR` | the number of records so far, in all files and in this one |
| `NF` | the number of fields of the record; changing it shortens or lengthens the record |
| `FILENAME`, `ARGIND` | the name of the file that is read, and its place in `ARGV` |
| `ARGC`, `ARGV` | the number of arguments, and the arguments from `ARGV[0]` (`awk`) to `ARGV[ARGC-1]` |
| `ENVIRON` | the environment, by name |
| `RSTART`, `RLENGTH` | where `match` found something and how long it is; 0 and −1 if it did not |
| `RT` | the text that ended the record |
| `ERRNO` | why `getline`, `close` or a redirection failed |
| `PROCINFO` | facts and settings, see below |
| `SYMTAB`, `FUNCTAB` | all global variables by name, `SYMTAB["x"]` being `x` itself; the names of all functions |

A program sets these to change what awk does:

| variable | meaning | at first |
|---|---|---|
| `FS`, `RS` | what separates fields and records | `" "`, `"\n"` |
| `OFS`, `ORS` | what `print` writes between fields and after a record | `" "`, `"\n"` |
| `FPAT`, `FIELDWIDTHS` | what a field looks like, how wide the fields are | |
| `CONVFMT`, `OFMT` | the format for numbers in strings and in `print` | `"%.6g"` |
| `SUBSEP` | what joins the parts of an index `a[i, j]` | `"\034"` |
| `IGNORECASE` | if not 0, upper and lower case are the same in matches and comparisons | `0` |
| `BINMODE`, `LINT`, `TEXTDOMAIN` | which [line ends of Windows](#the-line-ends-of-windows) to leave alone, warnings as with `-L`, translations | |
| `PREC`, `ROUNDMODE` | the precision and the rounding of numbers with `-M` | `53`, `"N"` |

The last of `FS`, `FPAT` and `FIELDWIDTHS` that was set is the one that counts.

`PROCINFO` tells `"version"`, `"pid"`, `"ppid"`, `"uid"`, `"gid"`, `"platform"`, `"argv"`, `"identifiers"`, `"FS"` (which of the three ways to make
fields is in use) and a few more. A program can set

| element | effect |
|---|---|
| `PROCINFO["sorted_in"]` | [the order](#the-order-of-an-array) of `for (i in a)` |
| `PROCINFO["NONFATAL"]`, `PROCINFO[name, "NONFATAL"]` | a failed redirection sets `ERRNO` and does not end the program |
| `PROCINFO["READ_TIMEOUT"]`, `PROCINFO[name, "READ_TIMEOUT"]` | how many milliseconds to wait for input |
| `PROCINFO[name, "RETRY"]` | after such a wait `getline` returns −2 and can be tried again |
| `PROCINFO[command, "pty"]` | the command `\|&` sees a terminal |
| `PROCINFO[command, "BUFFERPIPE"]` | what is printed to the command is collected first |

## 6. Functions

An argument between brackets may be left out. Without `text`, a function that needs one takes `$0`.

**Strings**

| function | value |
|---|---|
| `length([text])` | the number of characters, or of elements when it is an array |
| `substr(text, start [, length])` | a part; the first character is number 1 |
| `index(text, part)` | where `part` begins, or 0 |
| `match(text, regex [, parts])` | where the match begins, or 0; the array gets the match and its groups |
| `split(text, array [, sep [, seps]])` | cut the text into an array; the number of pieces |
| `patsplit(text, array [, regex [, seps]])` | the same with a description of the pieces, as with `FPAT` |
| `sub(regex, new [, target])` | replace the first match in a variable; 1, or 0 if there is none |
| `gsub(regex, new [, target])` | replace all of them; the number of replacements |
| `gensub(regex, new, how [, text])` | the text with replacements, where `how` is `"g"` or a number, and `\\1` in `new` is a group |
| `tolower(text)`, `toupper(text)` | the text in lower or upper case |
| `sprintf(format, ...)` | the text that `printf` would print |
| `strtonum(text)` | a number, also in base 16 (`0x`) or 8 (`0`) |
| `asort(array [, new [, how]])` | sort by the values, with indices 1, 2, ...; the number of elements |
| `asorti(array [, new [, how]])` | the same with the indices as values |

In `sub` and `gsub`, `&` in the new text is the match and `\\&` is the character `&`.

```julia
@awk 'BEGIN {
          s = "one two"; gsub(/[aeiou]/, "<&>", s); print s
          print gensub(/(\w+) (\w+)/, "\\2 \\1", 1, "one two"), substr("abcdef", 2, 3), index("abc", "c")
          if (match("width=40", /([a-z]+)=([0-9]+)/, m)) print m[1], m[2], m[2, "start"]
          n = split("a:b:c", part, ":"); print n, part[1], part[n]
          n = patsplit("a1b22c", part, /[0-9]+/, between); print n, part[2], between[1]
      }'
```

```text
<o>n<e> tw<o>
two one bcd 3
width 40 7
3 a c
2 22 b
```

**Numbers**

| function | value |
|---|---|
| `int(x)` | without the part after the point |
| `sqrt(x)`, `exp(x)`, `log(x)` | square root, power of e, natural logarithm |
| `sin(x)`, `cos(x)`, `atan2(y, x)` | with angles in radians |
| `rand()` | a number from 0 up to but not including 1 |
| `srand([seed])` | set the start of `rand`, to the time without `seed`; the value is the previous seed |
| `and(a, b, ...)`, `or(a, b, ...)`, `xor(a, b, ...)`, `compl(a)` | bit by bit |
| `lshift(a, n)`, `rshift(a, n)` | move the bits |

`rand` gives the same numbers in each run, those that GNU Awk gives, unless the program calls `srand`.

```julia
@awk 'BEGIN { print int(-3.7), sqrt(2), atan2(0, -1), and(12, 10), or(12, 10), lshift(1, 10), strtonum("0x1F") }'
```

```text
-3 1.41421 3.14159 8 14 1024 31
```

**Time**

| function | value |
|---|---|
| `systime()` | seconds since the beginning of 1970 in UTC |
| `mktime("YYYY MM DD HH MM SS" [, utc])` | the time that these numbers stand for |
| `strftime([format [, time [, utc]]])` | a time as text, see [time](#time) |

**Files and commands**

| function | value |
|---|---|
| `close(name [, how])` | close a file or a command; the exit status of the command. `how` is `"to"` or `"from"` for `\|&`. |
| `fflush([name])` | write what has been collected, for all files without a name |
| `system(command)` | run a command of [the shell](#9-the-shell-and-its-commands); its exit status |

**Types and translation**

| function | value |
|---|---|
| `typeof(x)` | `array`, `number`, `string`, `strnum`, `regexp`, `number\|bool`, `unassigned` or `untyped` |
| `isarray(x)` | whether it is an array |
| `mkbool(x)` | true or false as a value of its own, 1 or 0 as a number |
| `dcgettext`, `dcngettext`, `bindtextdomain` | see [other languages](#messages-in-other-languages) |

`strnum` is input that looks like a number, `untyped` is a name without a value.

```julia
@awk '{ print typeof($1), typeof($2), typeof(x), typeof(1), typeof("1"), typeof(@/1/), typeof(ENVIRON) }' <<< "12 ab"
```

```text
strnum string untyped number string regexp array
```

## 7. Topics

### Comma-separated values

With `-k`, fields are what is between commas. A field may be in double quotes, and then it can have commas, line ends and,
written twice, quotes.

```julia
@awk -k 'NR > 1 { print $1 " | " $2 " | " $3 }' stock.csv
```

```text
cup, large | 4.50 | says "hello"
plate | 3 | 
```

This is for reading. To write such a file, a function puts the quotes back:

```julia
@awk -k '
    function csv(x) { gsub(/"/, "\"\"", x); return x ~ /[",\n]/ ? "\"" x "\"" : x }
    NR > 1 { print csv($1) "," csv($3) }
' stock.csv
```

```text
"cup, large","says ""hello"""
plate,
```

### Columns of a fixed width

```julia
@awk -v FIELDWIDTHS="4 2 2 *" '{ print $3 "/" $2 "/" $1, $4 }' <<< "20261222 and the rest"
@awk -v FPAT='[A-Z][a-z]+' '{ print NF, $2 }' <<< "Ann,Bea and Carl"
```

```text
22/12/2026  and the rest
3 Bea
```

`2:3` in `FIELDWIDTHS` is a field of 3 characters after 2 that are skipped, and `*` is all the rest.

### The order of an array

`for (i in a)` goes through an array in the same order as GNU Awk does, which is no useful order. `PROCINFO["sorted_in"]` sets
one: `"@ind_str_asc"`, `"@ind_num_asc"`, `"@val_type_asc"`, `"@val_str_asc"`, `"@val_num_asc"`, the same with `desc`, `"@unsorted"`, or the name of
a function that compares two elements. `asort` and `asorti` take these too.

```julia
@awk '{ pay[$1] = $3 }
      END {
          PROCINFO["sorted_in"] = "@val_num_desc"
          for (who in pay) printf "%s ", who
          PROCINFO["sorted_in"] = "by_length"
          for (who in pay) printf "%s ", who
          n = asorti(pay, names); print names[1], names[n]
      }
      function by_length(i1, v1, i2, v2) {      # below 0 when the first one comes first
          if (length(i1) != length(i2)) return length(i2) - length(i1)
          return i1 < i2 ? -1 : 1
      }' staff.txt
```

```text
Bea Dora Ann Carl Emil Carl Dora Emil Ann Bea Ann Emil
```

### Time

`strftime` knows the letters of the C function of that name:

| | |
|---|---|
| `%Y` `%m` `%d` | year, month, day, as numbers |
| `%H` `%M` `%S` | hour, minute, second |
| `%F` `%T` | the first three with `-`, the other three with `:` |
| `%A` `%a` `%B` `%b` | names of the day and the month, in full and short |
| `%j` `%U` `%V` `%u` | day of the year, week, week by ISO 8601, day of the week |
| `%s` `%z` `%Z` | seconds since 1970, distance from UTC, name of the time zone |
| `%c` `%x` `%X` | what is usual in the locale |

The time zone is that of the variable `TZ` or of the computer. The package reads the files with the rules of the time zones
itself, from `/usr/share/zoneinfo` or the folder `TZDIR`.

```julia
@awk 'BEGIN {
          t = mktime("2026 12 22 15 30 00", 1)
          print t, strftime("%F %T %A", t, 1)
          ENVIRON["TZ"] = "America/New_York"; print strftime("%F %H:%M %Z", t)
          print strftime("%F", mktime("2026 02 31 12 00 00"))      # the last day of February and three more
      }'
```

```text
1797953400 2026-12-22 15:30:00 Tuesday
2026-12-22 10:30 EST
2026-03-03
```

### Big numbers

Numbers have 53 bits, as everywhere. With `-M`, whole numbers have as many digits as they need, and other numbers have
`PREC` bits.

```julia
@awk 'BEGIN { print 2^64 + 1 }'
@awk -M 'BEGIN { print 2^64 + 1, 2^64 % 1000; PREC = 200; printf "%.40f\n", 1 / 7 }'
```

```text
18446744073709551616
18446744073709551617 616
0.1428571428571428571428571428571428571429
```

### Commands that answer

`|&` starts a command that reads what awk prints and whose output awk can read. `close(cmd, "to")` tells it that nothing
more will come.

```julia
@awk 'BEGIN {
          cmd = "sort -n"
          print "10\n9\n100" |& cmd
          close(cmd, "to")
          while ((cmd |& getline x) > 0) print "sorted", x
          close(cmd)
      }'
```

```text
sorted 9
sorted 10
sorted 100
```

### The network

The name `/inet/tcp/0/host/80` is a connection to port 80 of a computer, and `/inet/tcp/8080/0/0` waits for one on port 8080.
`/inet4/` and `/inet6/` ask for a version of the protocol, and `udp` can take the place of `tcp`. Use them with `|&`:

```awk
BEGIN {
    server = "/inet/tcp/0/www.example.org/80"
    print "GET / HTTP/1.0\r\nHost: www.example.org\r\n\r\n" |& server
    while ((server |& getline line) > 0) print line
    close(server)
}
```

### Changing files

With `-i inplace` what the program prints for a file takes the place of the file. With a suffix, the old one is kept.

```julia
write("list.txt", "b 1\na 2\n")
@awk -i inplace -v inplace::suffix=.old '{ print $2, $1 }' list.txt
print(read("list.txt", String), read("list.txt.old", String))
```

```text
1 b
2 a
b 1
a 2
```

### Listings and checks

`-o` writes a program in a tidy form, `-p` adds how often each part was done, and `-L` warns about what may be a mistake.
A minus sign as the file means the standard output.

```julia
@awk -o- '/a/{n++;if(n>2)exit}END{print n}'
@awk -L 'BEGIN { total = totl + 1; print total }'
```

```text
/a/ {
	n++
	if (n > 2) {
		exit
	}
}

END {
	print n
}
awk: cmd. line:1: warning: reference to uninitialized variable `totl'
1
```

### The sandbox

`-S` is for programs that you did not write. They can read the files on the command line and nothing else.

```julia
@awk -S 'BEGIN { print "x" > "file" }'
```

```text
awk: cmd. line:1: fatal: redirection not allowed in sandbox mode
```

### Messages in other languages

In a program, `_"text"` is a text that is to be translated. `-g` writes these texts in the format of GNU gettext. With
`TEXTDOMAIN` set, awk looks for a translation in the folder that `bindtextdomain` named, in files `LOCALE/LC_MESSAGES/DOMAIN.mo`.

```julia
@awk -g 'BEGIN { print _"good morning" }'
```

```text
msgid "good morning"
msgstr ""

```

### The line ends of Windows

The builds of GNU Awk, sed and grep for Windows read `\r\n` as `\n`, and write `\n` as `\r\n`. This package does
neither, on any system, so that a line gives the same output everywhere. The variable `AWKALINE_CRLF` of the
environment asks for it:

| `AWKALINE_CRLF` | `awk`, `sed` and `grep` |
|---|---|
| not set, or empty | read and write the bytes as they are |
| `read` | drop the `\r` of each `\r\n` that they read |
| `write` | write `\r\n` for each `\n` |
| `both` | do the two |

Any other value is an error. The variable does the same on every system: to have it on Windows alone, set it there.
It is a variable like those of [section 10](#10-the-environment). Set it in the surroundings of Julia, with
`ENV["AWKALINE_CRLF"] = "read"` for the rest of a session, with `withenv` for some lines, with an assignment in
front of one command, or with the keyword `env` of the functions.

```julia
write("windows.txt", "one two \r\nthree four \r\n")
@awk '{ print NF }' windows.txt
AWKALINE_CRLF=read @awk '{ print NF }' windows.txt
withenv("AWKALINE_CRLF" => "read") do
    @sed -n 's/ *$/./p' windows.txt
    @grep -c ' $' windows.txt
    @awk -v BINMODE=1 'END { print NF }' windows.txt
end
AWKALINE_CRLF=both @sed -i 's/one/1/' windows.txt
println(repr(read("windows.txt", String)))
```

```text
3
3
2
2
one two.
three four.
2
3
"1 two \r\nthree four \r\n"
```

* **What is read** without its `\r`: files, the standard input, and the output of a command, as after a `|` and in
  `"command" | getline`. Not what comes from the network. A `\r` that no `\n` follows stays.
* **What is written** with `\r\n`: files, and the standard output of the line. Not what goes through a pipe to
  another command, so between the commands of a line the lines end in `\n`.
* **The other commands**, such as `cat`, `sort`, `cut` and `wc`, read and write the bytes as they are, whatever the
  variable says.
* With `read` alone, `sed -i` writes the file back with `\n` at the end of its lines. `both` keeps the `\r\n`.
* A Control-Z does not end a file, as it does for GNU grep on Windows.

A command can take it back, with what the GNU tools have for that. Without `AWKALINE_CRLF` these do nothing, as on
Linux.

| command | leaves the bytes alone with |
|---|---|
| `awk` | `BINMODE`: `1` or `"r"` for what is read, `2` or `"w"` for what is written, `3` or `"rw"` for the two |
| `sed` | `-b`, `--binary` |
| `grep` | `-U`, `--binary` |

A file follows the value that `BINMODE` has when it is opened. The standard input and output follow the value that it
had when the program began, so set it with `-v BINMODE=1` for them.

## 8. Libraries

These come with the package. `-l name` or `@load "name"` loads one of them.

| library | what it adds |
|---|---|
| `filefuncs` | `chdir(dir)`, `stat(file, array)`, `fts(files, flags, array)` to go through folders, `statvfs(file, array)` |
| `fnmatch` | `fnmatch(pattern, text, flags)`: whether a text fits a pattern for names of files; 0 if it does |
| `inplace` | [changing files](#changing-files); load it with `-i` |
| `intdiv` | `intdiv(a, b, result)`: whole numbers `result["quotient"]` and `result["remainder"]` |
| `ordchr` | `ord(text)`, the number of the first character, and `chr(number)` |
| `readdir` | folders among the files are read too: number, name and kind of each entry, with `/` between them |
| `readfile` | `readfile(name)`: a whole file as a string |
| `revoutput` | with `REVOUT = 1` each line of the output is reversed |
| `revtwoway` | `"/magic/mirror"` for `\|&`: what is printed to it comes back reversed |
| `rwarray` | `writea(file, array)`, `reada(file, array)`, and `writeall(file)`, `readall(file)` for all global variables |
| `time` | `gettimeofday()`, `sleep(seconds)`, `strptime(text, format)` |

```julia
@awk -l filefuncs -l ordchr 'BEGIN { stat("words.txt", s); print s["type"], s["size"], ord("A"), chr(97) }'
@awk '@load "intdiv"
      BEGIN { intdiv(17, 5, r); print r["quotient"], r["remainder"] }'
```

```text
file 28 65 a
3 2
```

## 9. The shell and its commands

`system("...")`, `print | "..."`, `"..." | getline`, `|&` and what follows `|` on the line of `@awk` name commands. No process is
started for them: a small shell runs them, and it and its commands are Julia code in this package. So it does not
matter what is installed on the computer, and a program that is not in the lists below is "not found", status 127.

> **Note.** These commands change files as the real ones do: `rm` removes and `mv` moves.

```julia
@awk 'BEGIN {
          r = system("mkdir -p out && cp *.csv out && ls out")
          print "status", r, "and", system("python3 -c 1")
      }'
```

```text
stock.csv
sh: 1: python3: not found
status 0 and 127
```

### The language of the shell

The shell follows POSIX and dash. It has

* simple commands with assignments and redirections: `<`, `>`, `>>`, `>|`, `<>`, `2>&1`, `>&-`, `<<END`, `<<-END`, and also `<<<` and `&>`;
* `|`, `&&`, `||`, `!`, `;`, `&`, `( )`, `{ }`, `if`, `for`, `while`, `until`, `case`, functions, and scripts;
* `'...'`, `"..."`, `$'...'`, `\`, `*`, `?`, `[...]`, `~`;
* `$name`, `$1`, `$@`, `$*`, `$#`, `$?`, `$$`, `$!`, `${name:-word}` and its relatives `-` `=` `?` `+`, `${#name}`, `${name#pattern}`, `${name##pattern}`,
  `${name%pattern}`, `${name%%pattern}`, and also `${name/a/b}`, `${name:start:length}`;
* `$(command)`, `` `command` `` and `$((expression))` with whole numbers.

```julia
@awk '{ system($0) }' <<'END'
for f in *.txt; do n=$(wc -l < $f); [ $n -gt 3 ] && echo "$f has $((n * 2)) half lines"; done
greet() { echo "hello, ${1:-you}"; }; greet; greet Ann
END
```

```text
staff.txt has 10 half lines
hello, you
hello, Ann
```

### Commands of the shell itself

| command | options and use |
|---|---|
| `:` `true` `false` | do nothing, well or not |
| `.` `source` | `. file` runs a file in this shell |
| `[` `test` | `-e -f -d -s -r -w -x -L -h -p -S -b -c -u -g -k -O -G -t -n -z`, `= != < > -eq -ne -lt -le -gt -ge -nt -ot -ef`, `! -a -o ( )` |
| `break` `continue` `return` `exit` | with a number, as usual |
| `cd` `chdir` | `-L -P`; `cd -` goes back |
| `command` | `-v -V -p` |
| `echo` | `-n`; escapes such as `\t` are carried out, as in dash |
| `eval` `exec` | `exec` also with redirections only |
| `export` `readonly` | `-p` |
| `getopts` | as in POSIX |
| `hash` | accepted; there is nothing to remember |
| `kill` | `-s NAME`, `-NAME`, `-9`, `-l`; for commands in the background and for the shell itself |
| `local` | variables of a function |
| `printf` | `%s %b %d %i %o %u %x %X %c %e %f %g %a %%` |
| `pwd` | `-L -P` |
| `read` | `-r`, `-p text`; without a name it sets `REPLY` |
| `set` | `-a -C -e -f -n -u -x`, `-o name`, and `-- word ...` |
| `shift` `wait` `trap` `type` `unset` | `trap` for `EXIT` and signals; `unset -v -f` |
| `umask` | `-S` |

### The other commands

These options work, in their long form too where the GNU command has one. Any other option is an error; none is ignored
in silence. Where nothing is said, a command does what the one of GNU does.

| command | options |
|---|---|
| **text** | |
| `cat` | `-n -b -s -A -E -T -v -e -t -u` |
| `cksum` | the sum of POSIX only |
| `cmp` | `-s -l -b -i N -n N` |
| `comm` | `-1 -2 -3 -z --output-delimiter --total --check-order --nocheck-order` |
| `cut` | `-b -c -f -d -s -z -n --complement --output-delimiter` |
| `diff` | `-q -s -u -U N -r -N -i -b -B -w -Z -a -x --label --normal` |
| `expand` | `-t -i` |
| `fold` | `-w -s -b` |
| `grep` `egrep` `fgrep` | `-E -F -G -P -e -f -i -y -v -w -x -c -l -L -n -b -H -h -o -q -s -m -A -B -C -r -R -d -a -I -U -z -Z --include --exclude --exclude-dir --label --binary-files` |
| `head` `tail` | `-n -c -q -v -z`, `-5`; not `tail -f` |
| `join` | `-1 -2 -j -t -a -v -e -o -i -z --header --check-order --nocheck-order` |
| `nl` | `-b -d -f -h -i -l -n -p -s -v -w` |
| `od` | `-A -t -N -j -v -w --endian`, and the letters `-a -b -c -d -f -i -l -o -s -x` |
| `paste` | `-d -s -z` |
| `rev` `tac` | none |
| `sed` | `-n -E -r -e -f -i[SUFFIX] -s -u -z -b -l N --sandbox`, and all commands of GNU sed |
| `seq` | `-s -f -w` |
| `sort` | `-b -d -f -g -h -i -M -n -R -r -V -c -C -k -m -o -s -t -u -z -S -T --sort --check --parallel --batch-size` |
| `tee` | `-a -i` |
| `tr` | `-c -C -d -s -t` |
| `uniq` | `-c -d -D -u -i -f -s -w -z --group --all-repeated` |
| `wc` | `-l -w -c -m -L` |
| `yes` | the words to repeat |
| **files** | |
| `basename` `dirname` | `-a -s -z`, `-z` |
| `chmod` | `-R -v -c -f --reference=FILE` |
| `cp` | `-r -R -a -d -p -P -L -H -l -f -i -n -u -v -t -T --preserve` |
| `find` | see below |
| `ln` | `-s -f -i -n -r -v -t -T` |
| `ls` `dir` | `-1 -a -A -b -B -c -C -d -f -F -g -G -h -H -i -I -k -l -L -m -n -N -o -p -q -Q -r -R -s -S -t -T -U -v -w -x -X --sort --hide --file-type --time-style --full-time --group-directories-first`; no colors |
| `mkdir` `rmdir` | `-p -m -v`, `-p -v --ignore-fail-on-non-empty` |
| `mktemp` | `-d -q -u -p -t --suffix` |
| `mv` | `-f -i -n -u -v -t -T` |
| `readlink` `realpath` | `-f -e -m -n -q -s -v -z`, `-e -m -q -s -z --relative-to` |
| `rm` | `-r -R -f -i -I -d -v` |
| `touch` | `-a -c -m -d -r -t` |
| **the rest** | |
| `awk` `gawk` `mawk` `nawk` | this package |
| `sh` `bash` `dash` | `-c -s` and those of `set` |
| `clear` `sync` | `-x`, `-d -f` |
| `date` | `-d -r -f -u -R -I[how] --rfc-3339`, `+FORMAT`; it cannot set the clock |
| `env` `printenv` | `-i -u -0 -C`, `-0` |
| `expr` | all operators; whole numbers of any size |
| `hostname` `logname` `whoami` `arch` `nproc` `tty` | `-s` of `hostname` and `tty`, `--all` and `--ignore` of `nproc` |
| `id` `uname` | `-u -g -G -n -r -z -a`, `-a -s -n -r -v -m -p -i -o` |
| `sleep` | several times, with `s m h d` |
| `stty` | `stty size` only |
| `which` | `-a -s` |
| `xargs` | `-0 -a -d -E -I -i -L -l -n -P -r -s -t -x`; the commands run one after the other, whatever `-P` says |

`find` has the tests `-name -iname -path -ipath -regex -iregex -type -size -empty -perm -user -group -uid -gid -links -inum -samefile -newer -newermt -mtime
-mmin -ctime -cmin -readable -writable -executable -true -false`, the actions `-print -print0 -printf -fprint -fprint0 -fprintf -ls -delete -prune -quit
-exec -execdir`, the options `-maxdepth -mindepth -depth -xdev`, and `( )`, `!`, `-a`, `-o` and `,`.

### Limits

* A command in the background (`&`) lives as long as Julia does.
* A script on your disk runs if it is executable and written for `sh` or `awk`.
* Julia does not tell when a file was last read, so nothing here can show it, and `touch -m` sets it to now.
* There is no `ulimit`, `alias`, `jobs`, `fg` or `bg`.

## 10. The environment

| variable | meaning |
|---|---|
| `AWKPATH`, `AWKLIBPATH` | folders for `-f`, `-i` and `@include`, and for `-l` and `@load`, with `:` between them |
| `POSIXLY_CORRECT` | if set, the same as the option `-P` |
| `LC_ALL`, `LC_CTYPE`, `LANG` | the locale; in the locale `C` a character is a byte. With none of them set that is the locale, except on Windows, where it is then UTF-8 |
| `LC_NUMERIC`, `LC_TIME`, `LC_COLLATE`, `LC_MESSAGES`, `LANGUAGE` | the parts of it: numbers with `-N`, dates, the order of `sort`, translations |
| `TZ`, `TZDIR` | the time zone, and the folder with the rules |
| `GAWK_READ_TIMEOUT` | how many milliseconds to wait for input |
| `GAWK_SOCK_RETRIES`, `GAWK_MSEC_SLEEP` | how often to try a connection, and the pause in between |
| `HOME`, `TMPDIR` | your home folder for `~` and `cd`, the folder for `mktemp` |
| `AWKALINE_CRLF` | `read`, `write` or `both`: what `awk`, `sed` and `grep` do with [the line ends of Windows](#the-line-ends-of-windows) |
| `AWKALINE_SYNTAX` | if `1`, `true`, `yes` or `on` when the package is loaded, loading it calls `Awkaline.install()` |

`@awk` takes them from `ENV`, or from an assignment in front of it; `awk(...)` also from its keyword `env`.
`AWKALINE_SYNTAX` is the exception: it is read from `ENV` once, when the package is loaded; see
[`Awkaline.install()` and `AWKALINE_SYNTAX`](#awkalineinstall-and-awkaline_syntax).

```julia
@awk 'BEGIN { print length("日本") }'
LC_ALL=C @awk 'BEGIN { print length("日本") }'
```

```text
2
6
```

## 11. Exit status and errors

| status | |
|---|---|
| 0 | all went well |
| `n` | the program said `exit n` |
| 1 | a mistake in the program or in the options |
| 2 | a fatal error during the run, such as a file that is not there |

Messages go to the standard error, in the words of GNU Awk. They do not become exceptions of Julia: look at the status.

```julia
status = @awk '{ print $1' staff.txt
println(status)
println(@awk '{ print }' nosuch.txt)
```

```text
awk: cmd. line:1: { print $1
awk: cmd. line:1:           ^ unexpected newline or end of string
ExitStatus(1)
awk: fatal: cannot open file `nosuch.txt' for reading: No such file or directory
ExitStatus(2)
```

`system` and `close` return the status of the command, and 256 plus the number of the signal for a command that was killed.

Ctrl-C ends `@awk` at the REPL and gives the prompt back.

## 12. Differences from GNU Awk

The package follows version 5.3.2. What is different:

* **Other programs do not run**, see [section 9](#9-the-shell-and-its-commands). The function `fork` of the library `filefuncs` is missing for
  the same reason.
* There is no debugger (`-D`), and libraries written in C cannot be loaded.
* `stat` has no element `"atime"`. The library `readdir` gives the entries of a folder in alphabetical order.
* The names of months and days are in English, or in the language of Julia itself when the environment asks for another one.
* `--help`, `--version` and `--copyright` show texts of this package.
* In a listing (`-o`), `delete a[i, j]` keeps its comma.
* `%#g` keeps the zeros at the end, as the C standard asks. GNU Awk leaves that to the C library, and some drop them.
* In a few regular expressions with `^` or `$` in a repeated group, such as `(^a)*`, GNU Awk gives different answers in different
  places. Here the anchor always counts.
* A `\r` before the end of a line stays in the record on every system, and `BINMODE` does nothing, as with GNU Awk on
  Linux. GNU Awk for Windows, in its MinGW build, drops the `\r` unless `BINMODE` says otherwise. To have that here, set
  `AWKALINE_CRLF`, see [the line ends of Windows](#the-line-ends-of-windows).

It was tried on Linux, with Julia 1.10, 1.12 and 1.13.

## 13. Speed

Awk programs are compiled to an internal form when they are read. These are seconds on one computer, the best of four runs,
with 1,000,000 lines of input (62 MB) where there is input. GNU Awk 5.3.2 ran as a program of its own, and Awkaline in a
session of Julia 1.13 that was already running.

| | GNU Awk | Awkaline |
|---|---|---|
| sum of a column | 0.34 | 0.14 |
| count by key | 0.30 | 0.21 |
| lines that match a regular expression | 0.24 | 0.12 |
| `gsub` on every line | 1.38 | 0.82 |
| `printf` on every line | 1.17 | 0.89 |
| a loop with 20 million rounds | 1.02 | 1.59 |
| 27th Fibonacci number, by recursion | 0.07 | 0.10 |

A script that starts with `using Awkaline` takes about 0.4 seconds more than that, most of it to start Julia and to load the
package. So for many short runs from a shell, `awk` itself is faster.
