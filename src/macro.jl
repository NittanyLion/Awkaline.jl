# `@awk` and the macros of the other commands, and the functions `awk`, `sed` and `grep`.

"""
    ExitStatus

What `@awk` and `awk` return: the exit status of the command, 0 when all went well. It
can be compared with an integer or converted to one, and `success` tells whether it is 0.
At the REPL it does not show.
"""
struct ExitStatus
    code::Int
end
Base.success(s::ExitStatus) = s.code == 0
Base.Int(s::ExitStatus) = s.code
Base.convert(::Type{T}, s::ExitStatus) where {T<:Integer} = convert(T, s.code)
Base.:(==)(a::ExitStatus, b::Integer) = a.code == b
Base.:(==)(a::Integer, b::ExitStatus) = a == b.code
Base.hash(s::ExitStatus, h::UInt) = hash(s.code, h)
Base.show(io::IO, s::ExitStatus) = print(io, "ExitStatus(", s.code, ")")
Base.display(::ExitStatus) = nothing

"The exit status of a command that may have been ended by a signal."
ExitStatus(status::Int, ::Nothing) = ExitStatus(status ≥ 256 ? 128 + (status - 256) : status)

"""
    @awk [options] 'program' [file ...]
    @awk [options] -f progfile [file ...]

Run awk. What follows `@awk` is written as in a shell: the same options, the same quotes,
file name patterns, redirections with `<`, `>` and `>>`, and pipes to other commands. The
command ends at the end of the line, at `;`, or at a closing parenthesis.

!!! warning "Call `Awkaline.install()` first"
    These lines are not Julia syntax, and loading the package does not change how Julia
    reads code. Call [`Awkaline.install`](@ref) once, after `using Awkaline` and before
    Julia reads the first such line, or have the environment variable `AWKALINE_SYNTAX`
    set to `1` when the package is loaded. Without either the lines below are a
    `ParseError`; `@awk raw"'{ print \$1 }' file"`, ``@awk `'{ print \$1 }' file` `` and the
    function [`awk`](@ref) are plain Julia and work everywhere.

After `using Awkaline` and `Awkaline.install()`:

    @awk '{ print \$1 }' file
    @awk -F: '\$3 >= 1000 { print \$1, \$6 }' /etc/passwd
    @awk '{ n[\$1]++ } END { for (k in n) print k, n[k] }' *.log | sort > counts
    LC_ALL=C @awk '{ print length(\$0) }' file

`\$name` and `\$(...)` outside single quotes stand for Julia variables and expressions;
an array gives one argument for each element. A name that is not a Julia variable is
looked up in the environment.

All of it is Julia code: awk itself, the small shell, and the commands that a pipe or
`system` can name. No process is started.

The value is an [`ExitStatus`](@ref Awkaline.ExitStatus). See also [`awk`](@ref).
"""
macro awk(args...)
    return commandmacro("awk", args, __source__)
end

"""
    @sed [options] 'script' [file ...]
    @sed [options] -e 'script' -f scriptfile [file ...]

Run sed, the stream editor, with the options and all the commands of GNU sed. The line is
written and read as the one after [`@awk`](@ref): quotes, file name patterns, redirections,
pipes, and `\$name` and `\$(...)` for Julia variables and expressions.

After `using Awkaline` and `Awkaline.install()`:

    @sed 's/colour/color/g' notes.txt
    @sed -n '/^BEGIN/,/^END/p' \$file | @grep -c .
    @sed -i.bak -E 's/([0-9]+)-([0-9]+)/\\2-\\1/' *.txt

Without `Awkaline.install()`, write `@sed raw"'s/a/b/' file"`, or use the function
[`sed`](@ref). The value is an [`ExitStatus`](@ref Awkaline.ExitStatus). No process is started.
"""
macro sed(args...)
    return commandmacro("sed", args, __source__)
end

"""
    @grep [options] 'pattern' [file ...]
    @grep [options] -e 'pattern' -f patternfile [file ...]

Run grep, with the options of GNU grep that the manual lists. The line is written and read
as the one after [`@awk`](@ref): quotes, file name patterns, redirections, pipes, and
`\$name` and `\$(...)` for Julia variables and expressions.

After `using Awkaline` and `Awkaline.install()`:

    @grep -n 'TODO' *.jl
    @grep -rlE 'colou?r' --include='*.txt' .
    found = success(@grep -q \$word notes.txt)

Without `Awkaline.install()`, write `@grep raw"-n 'TODO' file"`, or use the function
[`grep`](@ref). The value is an [`ExitStatus`](@ref Awkaline.ExitStatus): 0 when a line was
selected, 1 when none was, 2 after an error. No process is started.
"""
macro grep(args...)
    return commandmacro("grep", args, __source__)
end

# The other commands are macros too. They are not exported: `Awkaline.@diff -u old new`.
for name ∈ TOOLS
    name ∈ BARENAMES && continue
    text = """
        Awkaline.@$name ...

    Run the command `$name` of the small shell that comes with the package; the manual lists
    its options. The line is written and read as the one after [`@awk`](@ref).

    The macro is not exported, and a command line after it is read only when the name of the
    package is there, after `Awkaline.install()`: `Awkaline.@$name ...`. Everywhere else, write
    `Awkaline.@$name raw"..."`, or use the function `Awkaline$name`. The value is an
    [`ExitStatus`](@ref Awkaline.ExitStatus). No process is started.
    """
    @eval @doc $text macro $(Symbol(name))(args...)
        return commandmacro($name, args, __source__)
    end
end

"The code for the macro of the command `name` with these arguments."
function commandmacro(name::String, args, source::LineNumberNode)
    if length(args) == 2 && args[1] isa Expr && args[1].head ≡ :(=) && args[1].args[1] ≡ :env
        assignments, text = commandtext(args[1].args[2:2], source, name), commandtext(args[2:2], source, name)
        return expandline(text::String, source, assignments::String, name)
    end
    text = commandtext(args, source, name)
    text isa String && return expandline(text, source, "", name)
    return name == "awk" ? :(awk($(map(esc, args)...))) : :(command($name, $(map(esc, args)...)))
end

"""
The command line that the macro `@name` was given, or `nothing` if the arguments are Julia
expressions for the words.
"""
function commandtext(args, source::LineNumberNode, name::String = "awk")
    isempty(args) && return ""
    if length(args) == 1 && args[1] isa Expr && args[1].head ≡ :macrocall && args[1].args[end] isa String
        literal = args[1].args[1]
        literal = literal isa GlobalRef ? literal.name : literal
        literal ∈ (Symbol("@raw_str"), Symbol("@cmd")) && return args[1].args[end]::String
    end
    # Julia has read the line without this package in front of its parser, and by chance
    # found it to be Julia: `'1'` is a character. The file still has the text.
    line = originaltext(args, source, name)
    line ≡ nothing || return line
    all(x -> x isa AbstractString || (x isa Expr && x.head ≡ :string), args) && return nothing
    any(x -> x isa Char || x isa QuoteNode, args) && throw(ArgumentError(installed() ?
        "@$name: Julia read this line before Awkaline.install() was called, and its text is lost; call it earlier" :
        "@$name: a command line as in a shell needs Awkaline.install() before Julia reads the line, or " *
        "AWKALINE_SYNTAX=1 in the environment when Awkaline is loaded; without them, write @$name raw\"...\""))
    return nothing
end

"The text of the line in the file, if it has the same arguments."
function originaltext(args, source::LineNumberNode, name::String = "awk")
    file = source.file
    (file ≡ nothing || !isfile(string(file))) && return nothing
    text = read(string(file), String)
    start = 1
    for _ ∈ 2:source.line
        start = something(findnext('\n', text, start), ncodeunits(text)) + 1
        start > ncodeunits(text) && return nothing
    end
    stop = something(findnext('\n', text, start), ncodeunits(text) + 1)
    pattern = Regex("@(?:Awkaline\\.)?$name\\b")
    while (r = findnext(pattern, text, start); r ≢ nothing && first(r) < stop)
        start = last(r) + 1
        startsline(codeunits(text), start) || continue
        ex = plainparser()(String(SubString(text, first(r))), "none", 1, 0, :statement)[1]
        while ex isa Expr && ex.head ≢ :macrocall && !isempty(ex.args)
            ex = ex.args[1]
        end
        ex isa Expr && ex.head ≡ :macrocall && string.(ex.args[3:end]) == collect(string.(args)) || continue
        return String(SubString(text, start, commandend(text, start)[1]))
    end
    return nothing
end

"The code that runs the command line of `name`, with the assignments in front of it."
function expandline(text::String, source::LineNumberNode, assignments::String = "", name::String = "awk")
    P = ShellParser(string(assignments, name, " ", text); julia = true)
    tree = try
        n = parseline(P)
        skiplines!(P)
        atend(P) || unexpected(P)
        n
    catch e
        e isa ShellSyntax || rethrow()
        throw(ArgumentError("@$name: $(e.msg)"))
    end
    names = [:($name => $(juliavariable(name))) for name ∈ unique(P.names) if Base.isidentifier(name)]
    exprs = map(P.exprs) do (ex, word)
        word ≡ nothing && return esc(ex)
        # the name of a command, unless there is a variable with that name
        return :(isvalue($(juliavariable(word))) ? $(esc(ex)) : Undefined($(QuoteNode(Symbol(word)))))
    end
    return :(runline($(QuoteNode(tree)), Pair{String,Any}[$(names...)], Any[$(exprs...)]))
end
"Code that gives `Some(value)` if there is such a variable, else `nothing`."
juliavariable(name::String) = (s = Symbol(name); :($(esc(Expr(:isdefined, s))) ? Some{Any}($(esc(s))) : nothing))

"Whether that is a value, and not a function or something else that has a name by nature."
isvalue(::Nothing) = false
isvalue(v::Some) = !(something(v) isa Union{Function,Module,Type})

const LASTSTATUS = Ref(0)                   # for `$?`

"Run a parsed command line, with the values of the Julia variables and expressions in it."
function runline(tree::ShNode, names::Vector{Pair{String,Any}}, exprs::Vector{Any}, W::World = World())
    sh = Shell(W; name = isempty(PROGRAM_FILE) ? "julia" : PROGRAM_FILE)
    sh.params = String.(ARGS)
    sh.exprs = exprs
    sh.status = LASTSTATUS[]
    values = Dict{String,Any}(k => shelltext(something(v)) for (k, v) ∈ names if isvalue(v))
    sh.lookup = name -> get(values, name, nothing)
    sh.strict = true
    code = interruptible(() -> runtree(sh, tree))
    code < 0 && throw(InterruptException())
    status = ExitStatus(code, nothing)
    LASTSTATUS[] = status.code
    return status
end

"The value of `f()`, or -1 when Ctrl-C stopped it. What is thrown then has a short backtrace."
function interruptible(f)
    try
        return f()::Int
    catch e
        e isa InterruptException || rethrow()
    end
    return -1
end

"""
    awk(args...; stdin, stdout, stderr, dir, env) -> ExitStatus
    awk(String, args...; stdin, stderr, dir, env) -> String

Run awk with these arguments, each of which is one word of the command line; an array
gives one word for each element. The second form returns what awk prints.

The streams are those of Julia unless given, relative file names are relative to `dir`,
and `env` is the environment, for `ENVIRON`.

    awk("-F:", raw"{ print \$1 }", "/etc/passwd")
    first = awk(String, raw"{ print \$1 }"; stdin = IOBuffer("a b\\nc d\\n"))
"""
function awk(args...; stdin::IO = Base.stdin, stdout::IO = Base.stdout, stderr::IO = Base.stderr,
             dir::AbstractString = "", env = ENV)
    words = String[]
    for a ∈ args
        t = shelltext(a)
        t isa String ? push!(words, t) : append!(words, t)
    end
    W = World(stdin, stdout, stderr, String(dir), env)
    code = interruptible() do
        status = awkmain(words, W)
        stdout isa IOBuffer && waitwriters(W.writers, stdout)
        status
    end
    code < 0 && throw(InterruptException())
    return ExitStatus(code, nothing)
end
function awk(::Type{String}, args...; keywords...)
    out = IOBuffer()
    awk(args...; stdout = out, keywords...)
    return String(take!(out))
end

"""
    Awkaline.command(name, args...; stdin, stdout, stderr, dir, env) -> ExitStatus
    Awkaline.command(String, name, args...; stdin, stderr, dir, env) -> String

Run the command `name` of the small shell that comes with the package, such as `"diff"` or
`"sort"`, with these arguments, each of which is one word; an array gives one word for each
element. The second form returns what the command prints. The keywords are those of
[`awk`](@ref). No process is started.

Each command that is a macro has a function of its own too, which is exported: `Awkaline`
with the name of the command behind it, so that `Awkalinediff("-u", a, b)` is
`Awkaline.command("diff", "-u", a, b)`.

    Awkaline.command("diff", "-u", "old.txt", "new.txt")
    sorted = Awkaline.command(String, "sort", "-n"; stdin = IOBuffer("10\\n9\\n"))
"""
function command(name::AbstractString, args...; stdin::IO = Base.stdin, stdout::IO = Base.stdout, stderr::IO = Base.stderr,
                 dir::AbstractString = "", env = ENV)
    words = String[name]
    findcommand(words[1]) ≡ nothing && throw(ArgumentError("Awkaline has no command $name"))
    for a ∈ args
        t = shelltext(a)
        t isa String ? push!(words, t) : append!(words, t)
    end
    W = World(stdin, stdout, stderr, String(dir), env)
    sh = Shell(W; name = words[1])
    code = interruptible() do
        status = ending(() -> invoke(sh, words; functions = false), sh)
        stdout isa IOBuffer && waitwriters(W.writers, stdout)
        status
    end
    code < 0 && throw(InterruptException())
    return ExitStatus(code, nothing)
end
function command(::Type{String}, name::AbstractString, args...; keywords...)
    out = IOBuffer()
    command(name, args...; stdout = out, keywords...)
    return String(take!(out))
end

"""
    sed(args...; stdin, stdout, stderr, dir, env) -> ExitStatus
    sed(String, args...; stdin, stderr, dir, env) -> String

Run sed with these arguments, each of which is one word of the command line; an array gives
one word for each element. The second form returns what sed prints. The keywords are those
of [`awk`](@ref).

    sed("-n", "2,3p", "notes.txt")
    text = sed(String, "s/a/b/g"; stdin = IOBuffer("banana\\n"))
"""
sed(args...; keywords...) = command("sed", args...; keywords...)
sed(::Type{String}, args...; keywords...) = command(String, "sed", args...; keywords...)

"""
    grep(args...; stdin, stdout, stderr, dir, env) -> ExitStatus
    grep(String, args...; stdin, stderr, dir, env) -> String

Run grep with these arguments, each of which is one word of the command line; an array
gives one word for each element. The second form returns what grep prints. The keywords
are those of [`awk`](@ref). The status is 0 when a line was selected, 1 when none was, and
2 after an error.

    grep("-n", "TODO", ["a.jl", "b.jl"])
    lines = grep(String, "-i", "error"; stdin = IOBuffer(text))
"""
grep(args...; keywords...) = command("grep", args...; keywords...)
grep(::Type{String}, args...; keywords...) = command(String, "grep", args...; keywords...)

# Each command has a function of its own as well: `Awkalinediff("-u", a, b)` is
# `Awkaline.command("diff", "-u", a, b)`. A function `diff` here would stand in the way of
# the one of Julia, so the name of the package goes in front, without a dot; no other
# package has such names, and they are exported.
for name ∈ TOOLS
    f = Symbol("Awkaline", name)
    text = """
        $f(args...; stdin, stdout, stderr, dir, env) -> ExitStatus
        $f(String, args...; stdin, stderr, dir, env) -> String

    Run the command `$name` of the small shell that comes with the package: another way to
    write [`Awkaline.command`](@ref)`("$name", args...)`. Each argument is one word, and an
    array gives one word for each element; the second form returns what the command prints.
    The keywords are those of [`awk`](@ref). No process is started.
    """
    @eval begin
        @doc $text $f(args...; keywords...) = command($name, args...; keywords...)
        $f(::Type{String}, args...; keywords...) = command(String, $name, args...; keywords...)
        export $f
    end
end
