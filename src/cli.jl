# The command line of awk: options, program text, and running the program.

const GAWKVERSION = "5.3.2"                 # the version whose behavior is followed

# long options with the letter that they stand for, and whether they take an argument
const LONGOPTIONS = [
    ("assign", 'v', :required), ("bignum", 'M', :none), ("characters-as-bytes", 'b', :none),
    ("copyright", 'C', :none), ("csv", 'k', :none), ("debug", 'D', :optional), ("dump-variables", 'd', :optional),
    ("exec", 'E', :required), ("field-separator", 'F', :required), ("file", 'f', :required),
    ("gen-pot", 'g', :none), ("help", 'h', :none), ("include", 'i', :required), ("lint", 'L', :optional),
    ("lint-old", 't', :none), ("load", 'l', :required), ("no-optimize", 's', :none),
    ("non-decimal-data", 'n', :none), ("optimize", 'O', :none), ("persist", 'T', :optional),
    ("posix", 'P', :none), ("pretty-print", 'o', :optional), ("profile", 'p', :optional),
    ("re-interval", 'r', :none), ("sandbox", 'S', :none), ("source", 'e', :required), ("trace", 'I', :none),
    ("traditional", 'c', :none), ("use-lc-numeric", 'N', :none), ("version", 'V', :none)]

const SHORTOPTIONS = Dict{Char,Symbol}(c => kind for (_, c, kind) ∈ LONGOPTIONS)

"The program is not to be run, or it ends before it begins."
struct Finished <: Exception
    status::Int
end

mutable struct CommandLine
    opts::Options
    sources::Vector{Tuple{Symbol,String}}   # :file, :text, :include or :load, and a name or text
    assigns::Vector{Tuple{Char,String}}     # `-v` and `-F` in order
    rest::Vector{String}                    # what follows the options
    stopped::Bool                           # at an unknown option
    help::Bool
    version::Bool
    copyright::Bool
    reinterval::Bool                        # option `-r`, which has no effect
end

const USAGE = """
Usage: awk [options of POSIX or GNU style] -f progfile [--] file ...
Usage: awk [options of POSIX or GNU style] [--] 'program' file ...
POSIX options:          the same in GNU style:
    -f progfile             --file=progfile
    -F fs                   --field-separator=fs
    -v var=val              --assign=var=val
Extensions:             the same in GNU style:
    -b                      --characters-as-bytes
    -c                      --traditional
    -C                      --copyright
    -d[file]                --dump-variables[=file]
    -e 'program-text'       --source='program-text'
    -E file                 --exec=file
    -g                      --gen-pot
    -h                      --help
    -i includefile          --include=includefile
    -k                      --csv
    -l library              --load=library
    -L[fatal|invalid|no-ext] --lint[=fatal|invalid|no-ext]
    -M                      --bignum
    -N                      --use-lc-numeric
    -n                      --non-decimal-data
    -o[file]                --pretty-print[=file]
    -O                      --optimize
    -p[file]                --profile[=file]
    -P                      --posix
    -r                      --re-interval
    -s                      --no-optimize
    -S                      --sandbox
    -t                      --lint-old
    -V                      --version

awk looks for patterns in its input and carries out the actions that go with them.
It reads standard input when no file is given, and writes to standard output.

Examples:
    awk '{ sum += \$1 }; END { print sum }' file
    awk -F: '{ print \$1 }' /etc/passwd
"""

function usage(W::World, status::Int)
    if status == 0
        try write(W.stdout, USAGE); flush(W.stdout) catch e; e isa InterruptException && rethrow() end
    else
        printerr(W, USAGE)
    end
    throw(Finished(status))
end

"Interpret the options; `args` does not contain the name of the program."
function commandline(W::World, name::String, args::Vector{String})
    C = CommandLine(Options(), [], [], [], false, false, false, false, false)
    i = 1
    n = length(args)
    complain(text) = (printerr(W, string(name, ": ", text, "\n")); usage(W, 1))
    while i ≤ n
        a = args[i]
        first = i
        if a == "--"
            i += 1
            break
        elseif a == "-" || !startswith(a, '-')
            break
        elseif startswith(a, "--") || (startswith(a, "-W") && (length(a) > 2 || i < n))
            if startswith(a, "-W")
                word = length(a) > 2 ? a[3:end] : (i += 1; args[i])
            else
                word = a[3:end]
            end
            long, eq, value = partition(word, '=')
            found = [o for o ∈ LONGOPTIONS if startswith(o[1], long)]
            exact = [o for o ∈ found if o[1] == long]
            isempty(exact) || (found = exact)
            if length(found) ≠ 1
                # an unknown option is left for the program, except in POSIX mode
                C.opts.posix || (C.stopped = true; return finish!(C, args, first))
                unknown = isempty(found) ? "unrecognized option '--$long'" : string("option '--", long, "' is ambiguous; possibilities:",
                                                                                 (" '--$(o[1])'" for o ∈ found)...)
                printerr(W, "$name: $unknown\n")
                i += 1
                continue
            end
            _, letter, kind = found[1]
            if kind == :none && eq
                complain("option requires an argument -- $letter")
            elseif kind == :required && !eq
                i += 1
                i ≤ n || complain("option requires an argument -- $letter")
                value = args[i]
            end
            i += 1
            option!(W, name, C, letter, kind == :none || (kind == :optional && !eq) ? nothing : value) && return finish!(C, args, i)
            continue
        end
        # a group of letters
        k = nextind(a, 1)
        i += 1
        while k ≤ ncodeunits(a)
            c = a[k]
            k = nextind(a, k)
            kind = get(SHORTOPTIONS, c, :unknown)
            if kind == :unknown
                C.opts.posix || (C.stopped = true; return finish!(C, args, first))
                printerr(W, "$name: invalid option -- '$c'\n")
                continue
            end
            value = nothing
            if kind == :required
                if k ≤ ncodeunits(a) && !(c ∈ "fE" && all(isspace, a[k:end]) && i ≤ n)   # as in `#! /bin/awk -f `
                    value = a[k:end]
                elseif i ≤ n
                    value = args[i]
                    i += 1
                else
                    complain("option requires an argument -- $c")
                end
                k = ncodeunits(a) + 1
            elseif kind == :optional
                k ≤ ncodeunits(a) && (value = a[k:end])
                k = ncodeunits(a) + 1
            end
            option!(W, name, C, c, value) && return finish!(C, args, i)
        end
    end
    return finish!(C, args, i)
end
finish!(C::CommandLine, args, i) = (append!(C.rest, args[i:end]); C)

function partition(s::String, c::Char)
    j = findfirst(c, s)
    return j ≡ nothing ? (s, false, "") : (s[1:prevind(s, j)], true, s[nextind(s, j):end])
end

"Carry out one option; returns whether it is the last."
function option!(W::World, name::String, C::CommandLine, c::Char, value::Union{Nothing,String})
    o = C.opts
    if c == 'F'
        push!(C.assigns, ('F', value))
    elseif c == 'v'
        push!(C.assigns, ('v', value))
    elseif c == 'f'
        push!(C.sources, (:file, value))
    elseif c == 'E'
        push!(C.sources, (:file, value))
        o.noassign = true
        return true
    elseif c == 'e'
        if isempty(value)
            printerr(W, "$name: warning: empty argument to `-e/--source' ignored\n")
        else
            push!(C.sources, (:text, value))
        end
    elseif c == 'i'
        push!(C.sources, (:include, value))
    elseif c == 'l'
        push!(C.sources, (:load, value))
    elseif c == 'b'
        o.bytemode = true
    elseif c == 'c'
        o.traditional = true
    elseif c == 'P'
        o.posix = true
    elseif c == 'k'
        o.csv = true
    elseif c == 'n'
        o.nondecimal = true
    elseif c == 'N'
        o.uselocale = true
    elseif c == 'M'
        o.bignum = true
    elseif c == 'S'
        o.sandbox = true
    elseif c == 'L'
        o.lint = o.lintext = true
        if value == "fatal"
            o.lintfatal = true
        elseif value == "invalid"
            o.lintinvalid = true
        elseif value == "no-ext"
            o.lintext = false
        end
    elseif c == 'r'
        C.reinterval = true
    elseif c == 't'
        o.lintold = true
    elseif c == 'g'
        o.genpot = true
    elseif c == 'd'
        o.dumpvars = value ≡ nothing || isempty(value) ? "awkvars.out" : value
    elseif c == 's' || c == 'O'
        o.optimize = c == 'O'
    elseif c == 'o' || c == 'p'
        (c == 'o' ? o.profile : o.pretty && !o.profile) &&
            printerr(W, "$name: warning: `--profile' overrides `--pretty-print'\n")
        c == 'o' ? (o.pretty = true) : (o.profile = true)
        push!(o.listings, value ≡ nothing || isempty(value) ? "awkprof.out" : value)
    elseif c == 'h'
        usage(W, 0)
    elseif c == 'V'
        C.version = true
    elseif c == 'C'
        C.copyright = true
    elseif c == 'D'
        printerr(W, "$name: warning: the debugger is not available\n")
    end                                     # -O, -s, -I and -T need nothing
    return false
end

# ----------------------------------------------------------------------------
# program text

"Where to look for program files."
function searchpath(W::World)
    path = get(W.env, "AWKPATH", "")
    return [isempty(d) ? "." : String(d) for d ∈ split(isempty(path) ? AWKPATH : path, ':')]
end

"Find and read a program file: its path and text, or `nothing` and the error."
function findsource(W::World, name::String)
    name == "-" || name == "/dev/stdin" ? (return ("-", readall(W.stdin), 0)) : nothing
    candidates = String[]
    if occursin('/', name)
        push!(candidates, name, name * ".awk")
    else
        dirs = searchpath(W)
        for suffix ∈ ("", ".awk"), d ∈ dirs
            push!(candidates, d == "." ? name * suffix : joinpath(d, name * suffix))
        end
    end
    err = Int(Libc.ENOENT)
    for path ∈ candidates
        full = inworld(W, path)
        ispath(full) || continue
        isdir(full) && (err = Int(Libc.EISDIR); continue)
        try
            return (path, read(full, String), 0)
        catch e
            e isa InterruptException && rethrow()
            err = errornumber(e)
        end
    end
    name == "inplace" && return ("the file `inplace' of this package", INPLACE, 0)
    return (nothing, "", err)
end

function readall(io)
    out = UInt8[]
    while !eof(io)
        append!(out, readavailable(io))
    end
    return String(out)
end

"What will read the program into `I.prog`."
function programparser(I::Interp)
    W = I.world
    prefix = I.name
    function diag(kind, file, line, text)
        where = line > 0 ? string(isempty(file) ? "cmd. line" : file, ":", line, ": ") : ""
        word = kind == :plain ? "" : string(kind, ": ")
        printerr(W, string(prefix, ": ", where, word, text, "\n"))
    end
    function reader(name)
        path, text, err = findsource(W, name)
        return (path ≡ nothing || path == "-" || text ≡ INPLACE ? path : inworld(W, path), text, err)
    end
    return Parser(I.prog, I.opts, diag, reader, I.warned)
end

"Get the files given with `-f` and `-i`; whether they can be read is known before anything else happens."
function findsources(P::Parser, sources::Vector{Tuple{Symbol,String}})
    found = Tuple{Symbol,SourceText}[]
    for (kind, text) ∈ sources
        if kind == :text
            push!(found, (kind, SourceText("", text)))
        elseif kind ≠ :load
            path, body, err = P.reader(text)
            path ≡ nothing && fatal!(P, 0, "cannot open source file `$text' for reading: $(errortext(err))")
            firstread!(P, path, text, kind, 0) && push!(found, (kind, SourceText(text, body)))
        end
    end
    return found
end

# ----------------------------------------------------------------------------
# assignments on the command line

"""
Carry out an argument of the form `var=value`; returns false when it is none, and thus
the name of a file.
"""
function assignment!(I::Interp{N}, arg::String, initial::Bool) where {N}
    j = findfirst('=', arg)
    b = codeunits(arg)
    if j ≡ nothing || j == 1
        initial || return false
        j ≡ nothing || fatal(I, "`' is not a legal variable name")
        return false
    end
    name = arg[1:j-1]
    if !(isnamestart(b[1]) && all(k -> isnamebyte(b[k]) || b[k] == UInt8(':'), 2:j-1))
        initial && fatal(I, "`$name' is not a legal variable name")
        I.opts.lint && lint(I, "`$name' is not a variable name, looking for file `$arg'")
        return false
    end
    if occursin(':', name)
        error = I.opts.traditional ? "identifier $name: qualified names not allowed in traditional / POSIX mode" : badname(name)
        if error ≢ nothing
            message(I, "error", error)
            I.badassign = true
            return false
        end
        startswith(name, "awk::") && (name = name[6:end])
    end
    (name ∈ KEYWORDS || haskey(BUILTINS, name)) && !(I.opts.traditional && name ∈ EXTENSIONS) &&
        fatal(I, "cannot use gawk builtin `$name' as variable name")
    haskey(I.funcs, name) && fatal(I, "cannot use function `$name' as variable name")
    text = arg[nextind(arg, j):end]
    isregex = !I.opts.traditional && ncodeunits(text) ≥ 3 && startswith(text, "@/") && endswith(text, '/')
    saved = (I.fnr, I.line)
    I.fnr = 0
    I.line = 0
    if isregex
        s = String(codeunits(text)[3:end-1])
        v = Value{N}(T_REGEX, numzero(N), typedslot(I, s))
    else
        I.opts.posix && occursin('\n', text) && fatal(I, "POSIX does not allow physical newlines in string values")
        v = input(N, unescapevalue(I, text))
    end
    c = globalcell!(I, name)
    c.special ≠ S_NONE ? setspecial!(I, c.special, v) : setcell!(I, c, v)
    I.fnr == 0 && c.special ≠ S_FNR && (I.fnr = saved[1])
    I.line = saved[2]
    return true
end

"The value of a typed regular expression that did not come from the program."
function typedslot(I::Interp, text::String)
    try
        newregex(I, text)
    catch e
        e isa RegexError || rethrow()
        message(I, "error", "$(e.msg): /$text/")
        fatal(I, "could not make typed regex")
    end
    return regexslot(I, text)
end

"Replace escape sequences in a value from the command line, and join continued lines."
function unescapevalue(I::Interp, text::String)
    raw = codeunits(text)
    if occursin("\\\n", text)
        out = UInt8[]
        i = 1
        while i ≤ length(raw)
            if raw[i] == UInt8('\\') && i < length(raw)
                if raw[i+1] == 0x0a
                    I.opts.lint && lint(I, "backslash string continuation is not portable")
                else
                    push!(out, raw[i], raw[i+1])
                end
                i += 2
            else
                push!(out, raw[i])
                i += 1
            end
        end
        raw = out
    end
    warnings = Tuple{Symbol,String}[]
    s = unescapestring(raw, I.opts, warnings)
    givewarnings(I, warnings)
    return s
end

"The value of option `-F`."
function setseparator!(I::Interp{N}, text::String) where {N}
    text == "t" && I.opts.lint && lint(I, "-Ft does not set FS to tab in POSIX awk")
    s = text == "t" && I.opts.traditional && !I.opts.posix ? "\t" : unescapevalue(I, text)
    setspecial!(I, S_FS, input(N, s))
    return
end

# ----------------------------------------------------------------------------
# running

"""
    awkmain(args; stdin, stdout, stderr, dir, env, name) -> Int

Run awk with the given arguments and return its exit status.
"""
function awkmain(args::Vector{String}, W::World = World(); name::String = "awk")
    I = nothing
    status = 0
    try
        isempty(args) && usage(W, 1)
        C = commandline(W, name, args)
        checkoptions!(W, name, C)
        N = C.opts.bignum ? Big : Float64
        W = World(W.stdin, W.stdout, W.stderr, W.dir, W.env, W.terminal, W.umask, W.writers)    # the program may change it
        I = newinterp(N, C.opts, Program(), W, name)
        execute() = Base.invokelatest(runcommand, I, C, args)::Int
        # in Julia 1.10 the precision is not that of a task but of all tasks
        status = N ≡ Float64 || !isdefined(Base.MPFR, :CURRENT_PRECISION) ? execute() : rounded(execute, 53, RoundNearest)
    catch e
        if e isa Finished || e isa AwkFatal || e isa AwkSyntaxError
            status = e.status
        elseif e isa BrokenPipe
            status = 256 + 13               # as if ended by a signal
        else
            I isa Interp && abandon!(I)
            rethrow()
        end
        I isa Interp && abandon!(I)
    end
    return status
end

"Resolve conflicts between options."
function checkoptions!(W::World, name::String, C::CommandLine)
    o = C.opts
    warning(text) = printerr(W, "$name: warning: $text\n")
    if !o.posix && haskey(W.env, "POSIXLY_CORRECT")
        o.posix = true
        o.lint && warning("environment variable `POSIXLY_CORRECT' set: turning on `--posix'")
    end
    if o.posix
        o.uselocale = true
        o.traditional && warning("`--posix' overrides `--traditional'")
        o.traditional = true
    end
    if o.traditional && o.nondecimal
        o.nondecimal = false
        warning("`--posix'/`--traditional' overrides `--non-decimal-data'")
    end
    if o.bytemode && o.posix
        o.bytemode = false
        warning("`--posix' overrides `--characters-as-bytes'")
    end
    if o.csv && o.posix
        printerr(W, "$name: fatal: `--posix' and `--csv' conflict\n")
        throw(Finished(2))
    end
    o.bytemode |= bytelocale(W.env)
    o.crlf = crlfmode(W.env)
    if o.crlf < 0
        printerr(W, "$name: fatal: $CRLFVALUES\n")
        throw(Finished(2))
    end
    return
end

function printversion(W::World, libraries::Vector{String})
    v = pkgversion(@__MODULE__)
    write(W.stdout, "Awkaline $(v ≡ nothing ? "" : v), an awk in Julia that follows GNU Awk $GAWKVERSION, API 4.0, ",
          "(GNU MPFR $(Base.MPFR.version()), GNU MP $(Base.GMP.version()))\n",
          (LIBRARIES[libraryname(name)].version * "\n" for name ∈ reverse(libraries))...)
    flush(W.stdout)
    throw(Finished(0))
end

function runcommand(I::Interp{N}, C::CommandLine, args::Vector{String}) where {N}
    W = I.world
    opts = I.opts
    listing = openlisting(I)
    I.prog.remarks.keep = opts.pretty && !opts.profile
    P = programparser(I)
    sources = findsources(P, C.sources)
    C.reinterval && opts.lint && lint(I, "The -r/--re-interval options no longer have any effect")
    initvariables!(I)
    for (c, text) ∈ C.assigns
        if c == 'F'
            setseparator!(I, text)
        elseif !assignment!(I, text, true) && '=' ∉ text
            printerr(W, "$(I.name): `$text' argument to `-v' not in `var=value' form\n\n")
            usage(W, 1)
        end
    end
    for (kind, text) ∈ C.sources
        kind == :load || continue
        opts.sandbox && fatal(I, "extensions are not allowed in sandbox mode")
        libraryname(text) ≡ nothing &&
            fatal(I, "cannot open shared library `$text' for reading: $(isempty(text) ? "reason unknown" : errortext(Int(Libc.ENOENT)))")
        loadlibrary!(P, text, 0)
    end
    (C.version || C.copyright) && printversion(W, I.prog.loads)
    if !any(s -> s[1] ∈ (:file, :text), C.sources)
        (isempty(C.rest) || C.stopped) && usage(W, 1)
        push!(sources, (:text, SourceText("", popfirst!(C.rest))))
    end
    initenvironment!(I, [I.name; C.rest])
    opts.traditional || initprocinfo!(I, [I.name; args])
    for (kind, source) ∈ sources
        parsesource!(P, source)
        kind == :include && push!(I.prog.remarks.includes, (source.name, nothing))
    end
    finish!(P)
    I.badassign && throw(Finished(1))
    opts.genpot && return genpot(I)
    if opts.pretty && !opts.profile
        writelisting(I, listing, nothing)
        opts.dumpvars ≡ nothing && return 0
        compileprogram!(I)                      # so that the variables are known
        opts.traditional || initidentifiers!(I)
        dumpvariables(I, opts.dumpvars::String)
        return 0
    end
    loadextensions!(I)
    counted = compileprogram!(I)
    opts.traditional || initidentifiers!(I)
    opts.stdcrlf = opts.crlf & ~I.binmode
    I.out = Writer("/dev/stdout", W.stdout; eachprint = isterminal(W.stdout), owned = false,
                   crlf = opts.stdcrlf & 2 ≠ 0 && crlfsink(W.stdout))
    try
        run!(I)
    catch e
        e isa AwkFatal || rethrow()
        I.exitcode = e.status
        finishoutput!(I)
        return I.exitcode
    end
    I.line = 0
    I.src = 0
    finishoutput!(I)
    listing ≡ nothing || writelisting(I, listing, counted)
    opts.dumpvars ≡ nothing || dumpvariables(I, opts.dumpvars::String)
    return I.exitcode & 0xff
end

"Close all files; an error in writing makes the exit status 1 if it would be 0."
function finishoutput!(I::Interp)
    closeall!(I)                                # commands print before what is still in the buffer
    closeextensions!(I)
    w = I.out::Writer
    try
        flushwriter!(w)
    catch e
        e isa InterruptException && rethrow()
        isbroken(e) && throw(BrokenPipe())
        warn(I, "error writing standard output: $(errortext(errornumber(e)))")
        I.exitcode == 0 && (I.exitcode = 1)
    end
    return
end

"Release files after an error."
function abandon!(I::Interp)
    for S ∈ values((I.streams::StreamTable).open)
        try
            S.out isa Writer && S.out ≢ I.out && S.out.owned && closewriter!(S.out)
            S.in isa Reader && closereader!(S.in)
        catch
        end
    end
    I.input isa Reader && closereader!(I.input)
    closeextensions!(I)
    return
end
