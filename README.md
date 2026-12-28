# Awkaline.jl

<p align="center"><img src="great_auk.jpg" width="500" alt="Two great auks by a rocky shore, from John James Audubon's Birds of America"></p>

[![Stable](https://img.shields.io/badge/docs-stable-blue.svg)](https://NittanyLion.github.io/Awkaline.jl/stable/)
[![Dev](https://img.shields.io/badge/docs-dev-blue.svg)](https://NittanyLion.github.io/Awkaline.jl/dev/)
[![Build Status](https://github.com/NittanyLion/Awkaline.jl/actions/workflows/CI.yml/badge.svg?branch=main)](https://github.com/NittanyLion/Awkaline.jl/actions/workflows/CI.yml?query=branch%3Amain)
[![Coverage](https://codecov.io/gh/NittanyLion/Awkaline.jl/branch/main/graph/badge.svg)](https://codecov.io/gh/NittanyLion/Awkaline.jl)
![](authored_by.svg)

Awk (and sed, grep, etc) in Julia. After `using Awkaline` and `Awkaline.install()`, type `@awk` where you would type `awk` in a
shell; the rest of the line is the same.

The main purpose of this package is to provide the compact and convenient Awk syntax for tasks that suit Awk inside Julia code.  The `@awk` macro expands to a call to an awk interpreter written in Julia.

The package provides a macro `@awk` and a function `awk`, and the same for sed and grep: `@sed`, `sed`, `@grep` and `grep`.  Many other commands are available, also, as explained below.  By default, the macro can be used on raw strings, something like
```julia
using Awkaline
@awk raw"'{ print $1 }' file"
```
Calling `Awkaline.install()` (or setting the environment variable `AWKALINE_SYNTAX` to 1 before the package is loaded) obviates the need for raw strings, i.e.
```julia
using Awkaline
Awkaline.install()
@awk '{ print $1 }' file
```
works also. Without calling `Awkaline.install()` first, such a line produces a ParseError unless the line happens to be valid Julia code.


## Examples

```julia
using Awkaline
Awkaline.install()          # once; without it the lines below are not Julia syntax

@awk '{ print $1 }' file
@awk -F: '$3 >= 1000 { print $1, $6 }' /etc/passwd
@awk '{ n[$1]++ } END { for (k in n) print k, n[k] }' *.log | sort > counts
@awk -v limit=10 -f prog.awk data.txt
LC_ALL=C @awk '{ print length($0) }' data.txt
```

## Dialect

The language is that of GNU Awk 5.3.2, so POSIX awk and the extensions of gawk. Everything is written in
Julia: the interpreter, the regular expressions, and also the small shell and the commands behind
`system("...")` and pipes. No process is ever started, and there is no `ccall` in the package. It uses two of
Julia's standard libraries, `Dates` and `Sockets`, and no other packages.

The [manual](docs/manual.md) describes everything: the line after `@awk`, the options, the language, the functions, the
libraries, and the shell and its commands with their options. This page is the short version.

## Installation

The package needs Julia 1.10 or later.

```julia
using Pkg
Pkg.add("Awkaline")
```

## The command line

What follows `@awk` is read by the rules of a shell: `'...'`, `"..."`, `$'...'` and `\`, file name patterns
such as `*.txt` and `~`, redirections (`<`, `>`, `>>`, `2>`, `<<<`, `<<EOF`), and `|`, `&&` and `||` between
commands. The program may take several lines. The command ends at the end of the line, at `;`, at `#`, at a
closing parenthesis that it did not open, and before `|>`. Assignments in front, as in `TZ=UTC0 @awk ...`, go into
the environment of the command only.

**Julia's variables.** Outside single quotes `$name` is the Julia variable of that name, and `$(...)` is any
Julia expression. An array gives one argument per element, and a value is never split at blanks. A name
that is not a Julia variable is looked up in the environment (`$HOME`); when it is not there either, that
is an `UndefVarError`.

```julia
files = ["a.txt", "b.txt"]
limit = 20
@awk -v limit=$limit '$2 > limit { print FILENAME, $1 }' $files
@awk 'END { print NR }' $(joinpath(homedir(), "notes.txt"))
@awk "{ print \$1, \"$limit\" }" a.txt          # as in a shell, \$ inside double quotes
```

`$(ls | wc -l)` is not a Julia expression, so there the output of the command is used. `$1`, `$@`, `$#`
and `$?` are the arguments of the script and the status of the previous `@awk`.

**The value** is an `ExitStatus`. It compares with integers, `success` tells whether it is 0, and the REPL
does not show it.

```julia
if success(@awk '/error/ { found = 1 } END { exit !found }' log.txt)
    println("there are errors")
end
status = @awk 'BEGIN { exit 3 }'                # status == 3
```

**As a function**, for arguments that are at hand as strings, and to get the output as a string:

```julia
awk("-F:", raw"{ print $1 }", "/etc/passwd")
names = awk(String, "-F:", raw"{ print $1 }", "/etc/passwd")
total = awk(String, raw"{ s += $2 } END { print s }"; stdin = IOBuffer("a 1\nb 2\n"))
```

`stdin`, `stdout`, `stderr`, `dir` and `env` can be given as keywords.

## `@sed`, `@grep` and the other commands

`@sed` and `@grep` are exported as well, with the functions `sed` and `grep`. The line after them is read like
the line after `@awk`, and the value is an `ExitStatus`:

```julia
@sed 's/colour/color/g' notes.txt
@sed -n '/^BEGIN/,/^END/p' $file | @grep -c .
found = success(@grep -q $word notes.txt)
text = sed(String, "s/a/b/g"; stdin = IOBuffer("banana\n"))
```

The other programs of the small shell (see [Commands](#commands)) are macros too, but they are not exported, and a
command line after one of them is read only with the name of the package in front of it:

```julia
Awkaline.@diff -u old.txt new.txt
Awkaline.@sort -t: -k3,3n /etc/passwd | Awkaline.@head -3
Awkalinediff("-u", "old.txt", "new.txt")                   # a function for each: Awkaline and the name, no dot
Awkaline.command("diff", "-u", "old.txt", "new.txt")       # the same
```

These functions are exported; a function `diff` or `sort` would stand in the way of Julia's own.

So a `@diff`, `@sort`, `@printf` or `@test` of another package keeps its meaning; after `using Printf`,
`@printf "%d\n" 3` is the macro of Printf. The commands that only mean something within a shell, such as `cd`
and `read`, are not macros.

## `Awkaline.install()` and `AWKALINE_SYNTAX`

A line such as `@awk '{ print $1 }' file` is not Julia syntax, and a macro gets its arguments only after
Julia has parsed them. **Loading the package leaves Julia's parser as it is.** There are two ways to make
Julia read such lines.

### `Awkaline.install()`

```julia
using Awkaline
Awkaline.install()
```

`Awkaline.install()` puts the package in front of Julia's parser, for the rest of the session. Text with
`@awk` and a command line behind it is turned into a string literal, `@awk(raw"...")`; all other code reaches
Julia's parser unchanged. Calling it again does nothing. The same holds for `@sed` and `@grep`, and for
`Awkaline.@diff` and the macros of the other commands when they are written with the name of the package.

Call it once, after `using Awkaline` and before Julia reads the first line that needs it:

* at the REPL and in notebooks; it holds from the next input or cell on;
* in a script that is run with `julia script.jl`, as a statement of its own above the first line with `@awk`;
* before the `include` of a file that has such lines;
* in a package, before the `include` of its files that have such lines. The package is then in front of the
  parser while that package is precompiled, and not in the session that loads it.

### The environment variable `AWKALINE_SYNTAX`

```sh
export AWKALINE_SYNTAX=1
```

When `AWKALINE_SYNTAX` is `1` (or `true`, `yes`, `on`) at the moment the package is loaded, loading it calls
`Awkaline.install()`, and `using Awkaline` is all it takes. Any other value, or none, leaves the parser alone.
The variable is read once, when the package is loaded: set it in the shell, or in Julia with
`ENV["AWKALINE_SYNTAX"] = "1"` before `using Awkaline`. It holds for every session that loads the package,
also when another package is the one that loads it.

A script with `Awkaline.install()` in it runs on any computer; one that counts on the variable runs only
where the variable is set.

### Where it comes too late

Julia code that was parsed before `Awkaline.install()` ran is out of its reach. So a line with `@awk` as in a
shell does not work

* in the same `-e` argument as `Awkaline.install()`; use two:
  `julia -e 'using Awkaline; Awkaline.install()' -e "@awk ..."`;
* in an included file that itself is the first to call `Awkaline.install()`, and in the main file of a
  package: put the lines with `@awk` into a file that is included after the call;
* on Julia before 1.13, in a script that calls `Awkaline.install()` from within another statement, such as
  an `if` or a function; with the variable, in a script that loads the package other than by `using` or
  `import` as a statement of its own; and in a script that Julia reads from standard input.

### Without either

`@awk raw"..."` and ``@awk `...` `` with the command line in the literal, and the function `awk`, are plain
Julia syntax and work everywhere:

```julia
using Awkaline
@awk raw"'{ print $1 }' file"
awk("-F:", raw"{ print $1 }", "/etc/passwd")
```

The hooks use parts of Julia that are not in its manual (`Core._setparser!`, `Base.JuliaSyntax`, and
`Core._setlowerer!` or `Base.package_callbacks` for scripts), so a later version of Julia may ask for changes
in `src/hooks.jl`.

## Commands

`system`, `print | "command"`, `"command" | getline`, `|&` and the commands after `|` on the line of `@awk` are
run by a small shell in Julia. It knows quotes, variables, `$(...)`, `$((...))`, redirections, here-documents,
pipes, `if`, `for`, `while`, `case`, functions and subshells, and these commands:

> `.` `:` `[` `arch` `awk` `basename` `bash` `break` `cat` `cd` `chdir` `chmod` `cksum` `clear` `cmp`
> `comm` `command` `continue` `cp` `cut` `dash` `date` `diff` `dir` `dirname` `echo` `egrep` `env` `eval`
> `exec` `exit` `expand` `export` `expr` `false` `fgrep` `find` `fold` `gawk` `getopts` `grep` `hash` `head`
> `hostname` `id` `join` `kill` `ln` `local` `logname` `ls` `mawk` `mkdir` `mktemp` `mv` `nawk` `nl` `nproc`
> `od` `paste` `printenv` `printf` `pwd` `read` `readlink` `readonly` `realpath` `return` `rev` `rm` `rmdir`
> `sed` `seq` `set` `sh` `shift` `sleep` `sort` `source` `stty` `sync` `tac` `tail` `tee` `test` `touch` `tr`
> `trap` `true` `tty` `type` `ulimit` `umask` `uname` `uniq` `unset` `wait` `wc` `which` `whoami` `xargs`
> `yes`

They have the common options, not all of them; the [manual](docs/manual.md#9-the-shell-and-its-commands) lists them. An
option that a command does not have is an error; none is ignored in silence. Any other command, and any program on your disk, is "not found" and gives status 127,
because starting it would take a process.

## What is there

* All of POSIX awk, and `awk`'s options in their short and long forms.
* From gawk: arrays of arrays, `switch`, `BEGINFILE` and `ENDFILE`, `FPAT`, `FIELDWIDTHS`, `--csv`, `IGNORECASE`, `RT`,
  regular expressions as record separators, `gensub`, `patsplit`, `asort`, `asorti`, `PROCINFO["sorted_in"]`,
  `strftime`, `mktime`, the bit functions, `typeof`, `mkbool`, strongly typed regular expressions, indirect function calls,
  namespaces, `@include`, `@load`, coprocesses, network connections through `/inet`, numbers of any size and precision (`-M`),
  listings and profiles of programs (`-o`, `-p`), `--lint`, `--posix`, `--traditional`, `--sandbox`, `-d` and `-g`.
* The libraries that come with gawk, for `@load` and `-l`: `filefuncs`, `fnmatch`, `inplace`, `intdiv`, `ordchr`, `readdir`,
  `readfile`, `revoutput`, `revtwoway`, `rwarray` and `time`.

## What is missing

* Running other programs, as said above. That includes `fork` from gawk's library of that name.
* The debugger (`-D`) and libraries written in C.
* `stat` of the library `filefuncs` has no `"atime"`, which Julia does not tell, and `readdir` gives the entries of
  a folder in alphabetical order.
* `strftime` has the names of months and days in English, and in the language of Julia's own process when the
  environment asks for another one.
* `--help`, `--version` and `--copyright` show texts of this package.
* What the GNU tools for Windows do with the ends of lines, unless you ask for it: a `\r` before the end of a line
  stays in the record on every system, Windows included. `-v 'RS=\r?\n'` drops it for one program. With
  `AWKALINE_CRLF=read` in the environment, `awk`, `sed` and `grep` drop it from all that they read, and with
  `write` or `both` they write `\r\n`; see [the line ends of Windows](docs/manual.md#the-line-ends-of-windows) in
  the manual.

`for (k in array)` goes through an array in the same order as gawk does. 

## Tests

`Pkg.test()` runs 611 awk programs and compares what they print with the output of GNU Awk 5.3.2 and, for the
shell and its commands, of dash and the GNU tools. That output is stored in `test/cases`. The examples of the manual are
run as well. The tests start no process either, and one of them searches the source of the
package for anything that could.

## License

MIT, see [LICENSE](LICENSE).

## Disclaimer

The bulk of this package was written by Claude.
