# The commands that a shell carries out itself.

"The body of such a command: a `CommandError` becomes a message, which may be the end of the shell."
function builtin(f, C::Invocation)
    try
        return f()
    catch e
        if e isa CommandError
            status = e.status == 0 ? 2 : e.status
            C.name ∈ SPECIALCOMMANDS && throw(ShellFailure("$(C.name): $(e.msg)", status))
            flushwriter!(C.out)
            shellmessage(C.sh, "$(C.name): $(e.msg)")
            return status
        elseif e isa ShellFailure               # from a variable that is read only
            C.name ∈ SPECIALCOMMANDS && throw(ShellFailure("$(C.name): $(e.msg)", e.status))
            shellmessage(C.sh, "$(C.name): $(e.msg)")
            return e.status
        end
        rethrow()
    end
end

"Take options as the shell does: only in front, and single letters. `valued` letters have a value."
function letters(C::Invocation, flags::String, valued::String = "")
    opts = Dict{Char,String}()
    args = C.args
    i = 1
    while i ≤ length(args) && startswith(args[i], '-') && args[i] ≠ "-"
        a = args[i]
        i += 1
        a == "--" && break
        k = 2
        while k ≤ ncodeunits(a)
            c = a[k]
            k = nextind(a, k)
            if c ∈ valued
                k ≤ ncodeunits(a) || i ≤ length(args) || throw(CommandError("No arg for -$c option"))
                opts[c] = k ≤ ncodeunits(a) ? a[k:end] : args[i]
                k ≤ ncodeunits(a) || (i += 1)
                break
            end
            c ∈ flags || throw(CommandError("Illegal option -$c"))
            opts[c] = ""
        end
    end
    return (opts, args[i:end])
end

function count_(text::String)
    n = Base.match(r"^[0-9]+$", text) ≡ nothing ? nothing : tryparse(Int, text)
    return n ≡ nothing ? throw(CommandError("Illegal number: $text")) : n
end
namecheck(name::AbstractString) = isvariable(name) || throw(CommandError("$name: bad variable name"))
"A text in single quotes, for the shell to read."
singlequoted(s::String) = "'" * replace(s, "'" => "'\"'\"'") * "'"

# ----------------------------------------------------------------------------
# flow of control

@command ("true", ":") 0
@command "false" 1

@command "exit" builtin(C) do
    throw(ShellExit(isempty(C.args) ? C.sh.status : count_(C.args[1])))
end
@command "return" builtin(C) do
    throw(ShellJump(:return, isempty(C.args) ? C.sh.status : count_(C.args[1])))
end
@command ("break", "continue") builtin(C) do
    n = isempty(C.args) ? 1 : count_(C.args[1])
    n == 0 && throw(CommandError("Illegal number: 0"))
    C.sh.loops > 0 && throw(ShellJump(Symbol(C.name), n))
    0
end

@command "eval" begin
    flushwriter!(C.out)
    args = !isempty(C.args) && C.args[1] == "--" ? C.args[2:end] : C.args
    text = join(args, ' ')
    all(isspace, text) ? 0 : runtext(C.sh, text, "eval: ")
end
@command (".", "source") builtin(C) do
    isempty(C.args) && return 0
    name = C.args[1]
    path = fullpath(C, name)
    if !occursin('/', name)
        for dir ∈ [split(get(C.sh.vars, "PATH", ""), ':'); "."]
            file = fullpath(C, joinpath(isempty(dir) ? "." : String(dir), name))
            isfile(file) && (path = file; break)
        end
    end
    ispath(path) && !isdir(path) || throw(CommandError("cannot open $name: No such file"))
    text = try
        read(path, String)
    catch e
        istrouble(e) || rethrow()
        throw(CommandError("cannot open $name: $(failuretext(e))"))
    end
    params = C.sh.params
    length(C.args) > 1 && (C.sh.params = C.args[2:end])
    try
        return runtext(C.sh, text)
    catch e
        e isa ShellJump && e.kind == :return || rethrow()
        return e.count
    finally
        length(C.args) > 1 && (C.sh.params = params)
    end
end
@command "exec" begin
    args = !isempty(C.args) && C.args[1] == "--" ? C.args[2:end] : C.args
    isempty(args) && return 0
    findcommand(args[1]) ≡ nothing && !occursin('/', args[1]) && throw(ShellFailure("exec: $(args[1]): not found", 127))
    delete!(C.sh.traps, "EXIT")
    throw(ShellExit(invoke(C.sh, args; functions = false)))
end

const SHELLWORDS = ("!", "case", "do", "done", "elif", "else", "esac", "fi", "for", "if", "in", "then", "until", "while", "{", "}")
"What a name stands for when it is used as a command: `(kind, text)`, or `nothing`."
function meaning(sh::Shell, name::String)
    name ∈ SHELLWORDS && return "a shell keyword"
    haskey(sh.funcs, name) && return "a shell function"
    findcommand(name) ≡ nothing || return name ∈ SPECIALCOMMANDS ? "a special shell builtin" : "a shell builtin"
    path = isabspath(name) ? name : joinpath(isempty(sh.dir) ? pwd() : sh.dir, name)
    return occursin('/', name) && isfile(path) && filemode(path) & 0o111 ≠ 0 ? name : nothing
end

@command "type" builtin(C) do
    status = 0
    for name ∈ letters(C, "")[2]
        m = meaning(C.sh, name)
        putline(C, name, m ≡ nothing ? ": not found" : " is $m")
        m ≡ nothing && (status = 127)
    end
    status
end
@command "command" builtin(C) do
    opts, args = letters(C, "pvV")
    isempty(args) && return 0
    if has(opts, 'v') || has(opts, 'V')
        m = meaning(C.sh, args[1])
        m ≡ nothing ? has(opts, 'V') && putline(C, args[1], ": not found") : putline(C, args[1], has(opts, 'V') ? " is $m" : "")
        return m ≡ nothing ? 127 : 0
    end
    flushwriter!(C.out)
    try
        return invoke(C.sh, args; functions = false)
    catch e
        e isa ShellFailure || rethrow()         # here the shell goes on
        shellmessage(C.sh, e.msg)
        return e.status
    end
end
@command "which" begin
    files = setdiff(keys(COMMANDS), setdiff(BUILTINCOMMANDS, ("[", "echo", "false", "kill", "printf", "pwd", "test", "true")))
    args = C.args
    silent = false
    while !isempty(args) && startswith(args[1], '-')
        Base.match(r"^-[as]+$", args[1]) ≡ nothing && (write(C.err, "Illegal option $(args[1])\nUsage: which [-as] args\n"); return 2)
        's' ∈ args[1] && (silent = true)
        args = args[2:end]
    end
    status = isempty(args) ? 1 : 0
    for name ∈ args
        name ∈ files || (occursin('/', name) && findcommand(name) ≢ nothing) || (status = 1; continue)
        silent || putline(C, name)
    end
    status
end
@command "hash" builtin(C) do
    _, args = letters(C, "r")
    status = 0
    for name ∈ args
        (occursin('/', name) || (name ∉ SHELLWORDS && meaning(C.sh, name) ≢ nothing)) && continue
        shellmessage(C.sh, "hash: $name: not found")
        status = 1
    end
    status
end

# ----------------------------------------------------------------------------
# folders

@command ("cd", "chdir") builtin(C) do
    opts, args = letters(C, "LP")
    sh = C.sh
    here = isempty(sh.dir) ? pwd() : sh.dir
    dir = isempty(args) ? get(sh.vars, "HOME", "") : args[1]
    show = dir == "-"
    show && (dir = get(sh.vars, "OLDPWD", ""))
    place(d) = (p = normpath(isabspath(d) ? d : joinpath(here, d)); length(p) > 1 ? String(rstrip(p, '/')) : p)
    path = isempty(dir) ? here : place(dir)
    if haskey(sh.vars, "CDPATH") && Base.match(r"^(/|\.\.?(/|$))", dir) ≡ nothing && !isempty(dir)
        for start ∈ split(sh.vars["CDPATH"], ':')
            p = place(joinpath(String(start), dir))
            isdir(p) && (path = p; show = !isempty(start); break)
        end
    end
    s = stat(path)
    isdir(s) && permits(s, 1) || throw(CommandError("can't cd to $dir"))
    has(opts, 'P') && (path = realpath(path))
    setvariable!(sh, "OLDPWD", get(sh.vars, "PWD", here))
    setvariable!(sh, "PWD", path)
    sh.dir = path
    show && putline(C, path)
    0
end
@command "pwd" builtin(C) do
    opts, _ = letters(C, "LP")
    dir = isempty(C.sh.dir) ? pwd() : C.sh.dir
    putline(C, has(opts, 'P') ? realpath(dir) : dir)
    0
end

# ----------------------------------------------------------------------------
# variables and options

@command ("export", "readonly") builtin(C) do
    opts, args = letters(C, "p")
    set = C.name == "export" ? C.sh.exported : C.sh.fixed
    if isempty(args)
        for name ∈ sort!(filter(isvariable, collect(set)))
            putline(C, C.name, " ", name, haskey(C.sh.vars, name) ? "=" * singlequoted(C.sh.vars[name]) : "")
        end
        return 0
    end
    for a ∈ args
        name, eq, v = partition(a, '=')
        namecheck(name)
        eq && setvariable!(C.sh, name, v)
        push!(set, name)
    end
    0
end

@command "local" builtin(C) do
    isempty(C.sh.locals) && throw(CommandError("not in a function"))
    hidden = C.sh.locals[end]
    for a ∈ C.args
        if a == "-"
            get!(() -> copy(C.sh.options), hidden, "-")
            continue
        end
        name, eq, v = partition(a, '=')
        namecheck(name)
        name ∈ C.sh.fixed && throw(CommandError("$name: is read only"))
        get!(() -> (get(C.sh.vars, name, nothing), name ∈ C.sh.exported), hidden, name)
        eq && setvariable!(C.sh, name, v)
    end
    0
end

@command "unset" builtin(C) do
    opts, args = letters(C, "vf")
    for name ∈ args
        if has(opts, 'f')
            delete!(C.sh.funcs, name)
            continue
        end
        namecheck(name)
        name ∈ C.sh.fixed && throw(CommandError("$name: is read only"))
        delete!(C.sh.vars, name)
        delete!(C.sh.exported, name)
    end
    0
end

"The options of `set`. The letters in `USEDOPTIONS` have an effect; the others are for shells at a terminal."
const SHELLOPTIONS = (("errexit", 'e'), ("noglob", 'f'), ("ignoreeof", 'I'), ("interactive", 'i'), ("monitor", 'm'), ("noexec", 'n'),
    ("stdin", 's'), ("xtrace", 'x'), ("verbose", 'v'), ("vi", 'V'), ("emacs", 'E'), ("noclobber", 'C'), ("allexport", 'a'), ("notify", 'b'),
    ("nounset", 'u'), ("pipefail", 'P'))
const USEDOPTIONS = "efnxCauP"

"Carry out the options in front of `args`, from `set` or from a command line; returns what follows them."
function setoptions!(C::Invocation, options::Set{Char}, args::Vector{String}; others::String = "", found = Set{Char}())
    i = 1
    while i ≤ length(args) && length(args[i]) > 1 && args[i][1] ∈ "-+"
        a = args[i]
        a == "--" && break
        i += 1
        change!(c) = a[1] == '-' ? push!(options, c) : delete!(options, c)
        for c ∈ a[2:end]
            if c == 'o'
                if i > length(args)
                    push!(found, a[1])
                    continue
                end
                k = findfirst(x -> x[1] == args[i], SHELLOPTIONS)
                k ≡ nothing && throw(CommandError("Illegal option $(a[1])o $(args[i])"))
                c = SHELLOPTIONS[k][2]
                c ∈ USEDOPTIONS || a[1] == '+' || throw(CommandError("$(args[i]): not supported"))
                change!(c)
                i += 1
            elseif c ∈ others
                push!(found, c)
            elseif c ∈ USEDOPTIONS && c ≠ 'P'
                change!(c)
            else
                known = any(x -> x[2] == c && c ≠ 'P', SHELLOPTIONS)
                known && a[1] == '+' || throw(CommandError(known ? "-$c: not supported" : "Illegal option -$c"))
            end
        end
    end
    return args[i:end]
end

@command "set" builtin(C) do
    if isempty(C.args)
        for k ∈ sort!(filter(isvariable, collect(keys(C.sh.vars))))
            putline(C, k, "=", singlequoted(C.sh.vars[k]))
        end
        return 0
    end
    found = Set{Char}()
    args = setoptions!(C, C.sh.options, C.args; found)
    '-' ∈ found && putline(C, "Current option settings")
    for (name, c) ∈ SHELLOPTIONS
        '-' ∈ found && putline(C, rpad(name, 16), c ∈ C.sh.options ? "on" : "off")
        '+' ∈ found && putline(C, "set ", c ∈ C.sh.options ? "-" : "+", "o ", name)
    end
    if !isempty(args)
        C.sh.params = args[1] ∈ ("--", "-") ? args[2:end] : args
        C.sh.place = (0, 0)
    end
    0
end
@command "shift" builtin(C) do
    n = isempty(C.args) ? 1 : count_(C.args[1])
    n > length(C.sh.params) && throw(CommandError("can't shift that many"))
    C.sh.params = C.sh.params[n+1:end]
    0
end

@command "getopts" builtin(C) do
    length(C.args) < 2 && throw(CommandError("Usage: getopts optstring var [arg...]"))
    sh = C.sh
    spec, name = C.args
    args = length(C.args) > 2 ? C.args[3:end] : sh.params
    namecheck(name)
    index = something(tryparse(Int, get(sh.vars, "OPTIND", "1")), 1)
    index > length(args) + 1 && (index = 1)
    offset = sh.place[1] == index ? sh.place[2] : 0         # letters of this argument that are done
    silent = startswith(spec, ':')
    finish(letter, status) = (setvariable!(sh, "OPTIND", string(index)); sh.place = (index, offset); setvariable!(sh, name, letter); status)
    if offset == 0
        a = index ≤ length(args) ? args[index] : ""
        if length(a) < 2 || a[1] ≠ '-' || a == "--"
            a == "--" && (index += 1)
            delete!(sh.vars, "OPTARG")
            return finish("?", 1)
        end
        offset = 1
    end
    a = args[index]
    c = a[nextind(a, 0, offset + 1)]
    rest = String(chop(a; head = offset + 1, tail = 0))
    offset += 1
    isempty(rest) && (index += 1; offset = 0)
    k = c == ':' ? nothing : findnext(==(c), spec, silent ? 2 : 1)
    if k ≡ nothing
        silent ? setvariable!(sh, "OPTARG", string(c)) : (delete!(sh.vars, "OPTARG"); write(C.err, "Illegal option -$c\n"))
        return finish("?", 0)
    elseif nextind(spec, k) ≤ ncodeunits(spec) && spec[nextind(spec, k)] == ':'
        if isempty(rest)
            if index > length(args)
                silent ? setvariable!(sh, "OPTARG", string(c)) : (delete!(sh.vars, "OPTARG"); write(C.err, "No arg for -$c option\n"))
                return finish(silent ? ":" : "?", 0)
            end
            rest = args[index]
        end
        index += 1
        offset = 0
        setvariable!(sh, "OPTARG", rest)
    else
        delete!(sh.vars, "OPTARG")
    end
    finish(string(c), 0)
end

@command "read" builtin(C) do
    opts, names = letters(C, "r", "p")
    isempty(names) && push!(names, "REPLY")
    foreach(namecheck, names)
    if has(opts, 'p') && isterminal(C.in)
        write(C.err, opts['p'])
        flush(C.err)
    end
    line, plain = UInt8[], Bool[]               # and whether each byte came without a backslash
    ended = false
    while true                                  # byte by byte, to leave the rest to others
        b = nextbyte(C.in)
        b ≡ nothing && (ended = true; break)
        b == 0x0a && break
        escaped = b == char('\\') && !has(opts, 'r')
        if escaped
            b = nextbyte(C.in)
            b ≡ nothing && (ended = true; break)
            b == 0x0a && continue
        end
        push!(line, b)
        push!(plain, !escaped)
    end
    ifs = codeunits(get(C.sh.vars, "IFS", " \t\n"))
    n = length(line)
    divides(k) = plain[k] && line[k] ∈ ifs
    blank(k) = divides(k) && line[k] ∈ b" \t\n"
    skipblanks(k) = (while k ≤ n && blank(k); k += 1; end; k)
    "Where the field at `k` ends, and where the next one starts."
    function field(k)
        stop = k
        while stop ≤ n && !divides(stop)
            stop += 1
        end
        next = skipblanks(stop)
        next ≤ n && divides(next) && (stop == next || blank(stop)) && (next = skipblanks(next + 1))
        return stop, next
    end
    k = skipblanks(1)
    for (j, name) ∈ enumerate(names)
        stop, next = field(k)
        if j == length(names) && next ≤ n
            stop = n + 1
            while stop > k && blank(stop - 1)
                stop -= 1
            end
        end
        setvariable!(C.sh, name, String(line[k:stop-1]))
        k = next
    end
    Int(ended)
end
function nextbyte(io)
    if io isa MemPipe
        eof(io) && return nothing
        io.pos += 1
        b = io.data[io.pos]
        notify(io.change)
        return b
    end
    return eof(io) ? nothing : read(io, UInt8)
end

@command "umask" builtin(C) do
    opts, args = letters(C, "S")
    m = mask(C.sh)
    if isempty(args)
        part(c, shift) = "$c=" * join("rwx"[k] for k ∈ 1:3 if m >> shift & (4 >> (k - 1)) == 0)
        putline(C, has(opts, 'S') ? join((part('u', 6), part('g', 3), part('o', 0)), ',') : string(m; base = 8, pad = 4))
        return 0
    end
    text = args[1]
    if startswith(text, r"[0-9]")
        n = tryparse(Int, text; base = 8)
        n ≡ nothing && throw(CommandError("Illegal number: $text"))
        C.sh.umask = n & 0o777
    else
        C.sh.umask = try
            0o777 & ~changedmode(text, 0o777 & ~m, false, 0)
        catch e
            e isa ArgumentError || rethrow()
            throw(CommandError("Illegal mode: $text"))
        end
    end
    0
end
@command "ulimit" builtin(C) do
    throw(CommandError("not supported"))
end

# ----------------------------------------------------------------------------
# signals and commands in the background

"The names of the signals, as Linux numbers them."
const SIGNALS = ("HUP", "INT", "QUIT", "ILL", "TRAP", "ABRT", "BUS", "FPE", "KILL", "USR1", "SEGV", "USR2", "PIPE", "ALRM", "TERM", "16",
    "CHLD", "CONT", "STOP", "TSTP", "TTIN", "TTOU", "URG", "XCPU", "XFSZ", "VTALRM", "PROF", "WINCH", "IO", "PWR", "SYS")
"The number of a signal, 0 for `EXIT`, or `nothing`."
function signalnumber(text::AbstractString)
    n = tryparse(Int, text)
    n ≡ nothing || return 0 ≤ n ≤ 64 ? n : nothing
    name = replace(uppercase(text), r"^SIG" => "")
    return name == "EXIT" ? 0 : findfirst(==(name), SIGNALS)
end
signalname(n::Int) = n == 0 ? "EXIT" : n ≤ length(SIGNALS) ? SIGNALS[n] : string(n)

@command "trap" builtin(C) do
    _, args = letters(C, "")
    traps = C.sh.traps
    if isempty(args)
        for name ∈ sort!(collect(keys(traps)); by = signalnumber)
            putline(C, "trap -- ", singlequoted(traps[name]), " ", name)
        end
        return 0
    end
    action = length(args) == 1 || tryparse(UInt, args[1]) ≢ nothing ? "-" : args[1]
    for a ∈ (action ≡ args[1] ? args[2:end] : args)
        n = signalnumber(a)
        n ≡ nothing && (write(C.err, "trap: $a: bad trap\n"); return 1)
        action == "-" ? delete!(traps, signalname(n)) : (traps[signalname(n)] = action)
    end
    0
end

"Send a signal to the shell that `\$\$` stands for."
function signal!(sh::Shell, n::Int)
    name = signalname(n)
    action = name ∈ ("KILL", "STOP") ? nothing : get(sh.traps, name, nothing)
    if action ≡ nothing
        name ∈ ("CHLD", "CONT", "URG", "WINCH") && return
        name ∈ ("STOP", "TSTP", "TTIN", "TTOU") && throw(CommandError("$name: not supported"))
        throw(ShellKilled(n, sh))
    end
    isempty(action) || push!(sh.pending, name)
    return
end

"The job that `%2` or the number of a process means, or `nothing`."
function findjob(sh::Shell, text::String)
    if startswith(text, '%')
        k = text ∈ ("%%", "%+", "%") ? length(sh.jobs) : something(tryparse(Int, text[2:end]), 0)
        1 ≤ k ≤ length(sh.jobs) || throw(CommandError("No such job: $text"))
        return sh.jobs[k]
    end
    pid = count_(text)
    k = findfirst(j -> j.pid == pid, sh.jobs)
    return k ≡ nothing ? nothing : sh.jobs[k]
end

@command "kill" builtin(C) do
    usage() = throw(CommandError("Usage: kill [-s sigspec | -signum | -sigspec] [pid | job]... or\nkill -l [exitstatus]"))
    args = C.args
    isempty(args) && usage()
    signal = 15
    if args[1] == "-l"
        if length(args) == 1
            foreach(n -> putline(C, n), ("0", SIGNALS...))
            return 0
        end
        n = count_(args[2])
        n > 128 && (n -= 128)
        1 ≤ n ≤ length(SIGNALS) || throw(CommandError("invalid signal number or exit status: $(args[2])"))
        putline(C, SIGNALS[n])
        return 0
    elseif startswith(args[1], '-') && length(args[1]) > 1
        word = args[1][2:end]
        args = args[2:end]
        if word == "-"
        else
            if startswith(word, 's') && Base.match(r"^s[a-z]"i, word) ≡ nothing
                isempty(args) && usage()
                word = popfirst!(args)
            end
            n = signalnumber(word)
            n ≡ nothing && throw(CommandError("Illegal option -$(first(word, 1))"))
            signal = n
        end
        isempty(args) && usage()
    end
    status = 0
    for a ∈ args
        if a == string(C.sh.pid)
            signal == 0 || signal!(C.sh.root, signal)
            continue
        end
        job = findjob(C.sh, a)
        if job ≡ nothing || istaskdone(job.task)
            # only what this shell has started can be told to stop
            job ≡ nothing && ispath("/proc/$a") ? shellmessage(C.sh, "kill: $a: not started by this shell") : shellmessage(C.sh, "kill: No such process\n")
            status = 1
        elseif signal ≠ 0
            job.killed = signal
        end
    end
    status
end

const DEATHS = Dict(1 => "Hangup", 3 => "Quit", 4 => "Illegal instruction", 5 => "Trace/breakpoint trap", 6 => "Aborted", 7 => "Bus error",
    8 => "Floating point exception", 9 => "Killed", 10 => "User defined signal 1", 11 => "Segmentation fault", 12 => "User defined signal 2",
    14 => "Alarm clock", 15 => "Terminated")

@command "wait" builtin(C) do
    _, args = letters(C, "")
    flushwriter!(C.out)
    if isempty(args)
        foreach(j -> j.killed == 0 && wait(j.task), C.sh.jobs)
        return 0
    end
    status = 0
    for a ∈ args
        job = findjob(C.sh, a)
        if job ≡ nothing
            status = 127
            continue
        end
        job.killed == 0 && wait(job.task)
        status = job.killed == 0 ? job.status : 128 + job.killed
        haskey(DEATHS, job.killed) && write(C.err, DEATHS[job.killed], "\n")
    end
    status
end

# ----------------------------------------------------------------------------
# conditions

@command ("test", "[") builtin(C) do
    args = copy(C.args)
    if C.name == "["
        !isempty(args) && args[end] == "]" || throw(CommandError("missing ]"))
        pop!(args)
    end
    i = Ref(1)
    x = isempty(args) ? false : testor(C, args, i)
    i[] > length(args) || isempty(args) || throw(CommandError("$(args[i[]-1]): unexpected operator"))
    x ? 0 : 1
end
function testor(C, a, i)
    x = testand(C, a, i)
    while i[] ≤ length(a) && a[i[]] == "-o"
        i[] += 1
        y = testand(C, a, i)
        x |= y
    end
    return x
end
function testand(C, a, i)
    x = testone(C, a, i)
    while i[] ≤ length(a) && a[i[]] == "-a"
        i[] += 1
        y = testone(C, a, i)
        x &= y
    end
    return x
end
const TESTOPS = ("=", "==", "!=", "<", ">", "-eq", "-ne", "-lt", "-le", "-gt", "-ge", "-nt", "-ot", "-ef")
function testone(C, a, i)
    k = i[]
    k ≤ length(a) || throw(CommandError("argument expected"))
    if k + 2 ≤ length(a) && a[k+1] ∈ TESTOPS
        x, op, y = a[k], a[k+1], a[k+2]
        i[] = k + 3
        op ∈ ("=", "==") && return x == y
        op == "!=" && return x ≠ y
        op == "<" && return x < y
        op == ">" && return x > y
        if op ∈ ("-nt", "-ot", "-ef")
            s, t = stat(fullpath(C, x)), stat(fullpath(C, y))
            return op == "-nt" ? mtime(s) > mtime(t) : op == "-ot" ? mtime(s) < mtime(t) : sameentry(s, t)
        end
        m = something(tryparse(Int, strip(x)), missing); n = something(tryparse(Int, strip(y)), missing)
        m ≡ missing && throw(CommandError("Illegal number: $x"))
        n ≡ missing && throw(CommandError("Illegal number: $y"))
        return op == "-eq" ? m == n : op == "-ne" ? m ≠ n : op == "-lt" ? m < n : op == "-le" ? m ≤ n : op == "-gt" ? m > n : m ≥ n
    end
    t = a[k]
    if t == "!" && k < length(a)
        i[] = k + 1
        return !testone(C, a, i)
    elseif t == "(" && k < length(a)
        i[] = k + 1
        x = testor(C, a, i)
        i[] ≤ length(a) && a[i[]] == ")" || throw(CommandError("closing paren expected"))
        i[] += 1
        return x
    elseif length(t) == 2 && t[1] == '-' && t[2] ∈ "nzefdhLpScbsrwxugkOGt" && k < length(a)
        y = a[k+1]
        i[] = k + 2
        c = t[2]
        c == 'n' && return !isempty(y)
        c == 'z' && return isempty(y)
        c == 't' && return (fd = tryparse(Int, y); fd ≢ nothing && 0 ≤ fd ≤ 9 && isterminal(C.sh.fds[fd+1]))
        path = fullpath(C, y)
        c ∈ "hL" && return islink(path)
        s = stat(path)
        ispath(s) || return false
        c == 'e' && return true
        c == 'f' && return isfile(s)
        c == 'd' && return isdir(s)
        c == 'p' && return isfifo(s)
        c == 'S' && return issocket(s)
        c == 'c' && return ischardev(s)
        c == 'b' && return isblockdev(s)
        c == 's' && return filesize(s) > 0
        c == 'O' && return s.uid == userid()
        c == 'G' && return s.gid == userid("Gid")
        c ∈ "ugk" && return filemode(s) & (c == 'u' ? 0o4000 : c == 'g' ? 0o2000 : 0o1000) ≠ 0
        return permits(s, c == 'r' ? 4 : c == 'w' ? 2 : 1)
    end
    i[] = k + 1
    return !isempty(t)
end

# ----------------------------------------------------------------------------
# another shell, and awk itself

@command ("sh", "bash", "dash") begin
    flushwriter!(C.out)
    options, found = Set{Char}(), Set{Char}()
    args = try
        setoptions!(C, options, C.args; others = "cs", found)
    catch e
        e isa CommandError || rethrow()
        write(C.err, "$(C.name): 0: $(e.msg)\n")
        return 2
    end
    !isempty(args) && args[1] ∈ ("--", "-") && (args = args[2:end])
    W = World(C.sh, C.in, C.out.dst, C.err, environment(C.sh))
    if 'c' ∈ found
        isempty(args) && (write(C.err, "$(C.name): 0: -c requires an argument\n"); return 2)
        name = length(args) > 1 ? args[2] : C.name
        return endstatus(runshell(args[1], W; name, params = args[3:end], options))
    elseif 's' ∈ found || isempty(args)
        sh = Shell(W; name = C.name)
        sh.params = args
        union!(sh.options, options)
        return endstatus(runstream(sh))
    end
    text = wholefile(C, args[1])
    text isa Int && (write(C.err, "$(C.name): 0: cannot open $(args[1]): $(text == Libc.ENOENT ? "No such file" : errortext(text))\n"); return 2)
    endstatus(runshell(String(text), W; name = args[1], params = args[2:end], options))
end

"Run the commands that come in on the standard input, each when it is complete."
function runstream(sh::Shell)
    source = sh.fds[1] ≡ nothing ? NullIO() : sh.fds[1]
    status = ending(sh) do
        text = UInt8[]
        tried = 0                               # the size of a text that was not complete
        while true
            ended = false
            while true
                b = nextbyte(source)
                b ≡ nothing && (ended = true; break)
                push!(text, b)
                b == 0x0a && break
            end
            isempty(text) && break
            more = source isa MemPipe ? length(source.data) > source.pos : bytesavailable(source) > 0
            !ended && more && length(text) < tried + tried ÷ 4 && continue
            tree = try
                parseshell(String(copy(text)); partial = !ended)
            catch e
                e isa ShellSyntax || rethrow()
                e.incomplete && !ended && (tried = length(text); continue)
                throw(ShellFailure(e.msg, 2))
            end
            empty!(text)
            tried = 0
            sh.status = runnode(sh, tree)
            ended && break
        end
        sh.status
    end
    return lastly(sh, status)
end

@command ("awk", "gawk", "nawk", "mawk", "@awk") begin
    flushwriter!(C.out)
    status = awkmain(C.args, World(C.sh, C.in, C.out.dst, C.err, environment(C.sh)); name = String(lstrip(C.name, '@')))
    status ≥ 256 ? throw(BrokenPipe()) : status
end
