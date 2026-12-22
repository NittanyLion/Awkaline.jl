# The commands of the small shell: the usual tools for text and files, as Julia functions.

"The commands by name. Each is a function of an `Invocation` that returns an exit status."
const COMMANDS = Dict{String,Any}()

findcommand(name::String) = get(COMMANDS, name) do
    startswith(name, '/') && dirname(name) ∈ ("/bin", "/usr/bin", "/usr/local/bin", "/sbin", "/usr/sbin") ?
        get(COMMANDS, basename(name), nothing) : nothing
end

macro command(names, body)
    list = names isa String ? [names] : names.args
    f = gensym(string("cmd_", first(list)))
    return esc(quote
        function $f(C::Invocation)
            $body
        end
        for name ∈ $(Expr(:tuple, list...))
            COMMANDS[name] = $f
        end
    end)
end

# ----------------------------------------------------------------------------
# helpers

function complain(C::Invocation, text::String)
    flushwriter!(C.out)
    try
        write(C.err, string(C.name, ": ", text, "\n"))
        flush(C.err)
    catch e
        e isa InterruptException && rethrow()
    end
    return 1
end

function put(C::Invocation, s::AbstractString...)
    for x ∈ s
        pushstring!(C.out.buf, String(x))
    end
    length(C.out.buf) > 32768 && flushwriter!(C.out, false)
    return
end
putline(C::Invocation, s::AbstractString...) = put(C, s..., "\n")

fullpath(C::Invocation, name::String) = isabspath(name) || isempty(C.sh.dir) ? name : joinpath(C.sh.dir, name)

"The next line of a file or stream, or `nothing`; output is passed on before waiting."
function nextline!(C::Invocation, R::Reader, stop::UInt8 = 0x0a)
    from = R.pos
    while true
        buf = R.buf
        j = GC.@preserve buf findbyte(pointer(buf), R.stop, from, stop)
        if j < R.stop
            s = takebytes(R, R.pos, j)
            R.pos = j + 1
            return s
        end
        seen = R.stop - R.pos
        flushwriter!(C.out, false)
        fillbuffer!(R) || break
        from = R.pos + seen
    end
    R.stop > R.pos || return nothing
    s = takebytes(R, R.pos, R.stop)
    R.pos = R.stop
    R.partial = true
    return s
end

"Return what was read too much, for the next command that reads the same input."
function giveback!(R::Reader)
    left = R.stop - R.pos
    src = R.src
    left > 0 || return
    if src isa MemPipe
        data = R.buf[R.pos+1:R.stop]
        prepend!(empty!(src.data), [data; src.data[src.pos+1:end]])
        src.pos = 0
    elseif src isa IOStream || src isa IOBuffer
        try seek(src, position(src) - left) catch end
    end
    R.pos = R.stop
    return
end

"Call `f` with a reader for each file; `-` and no file at all mean the standard input."
function eachinput(f, C::Invocation, files::Vector{String})
    status = 0
    for name ∈ (isempty(files) ? ["-"] : files)
        if name == "-"
            R = Reader("-", C.in, false)
            f(R)
            giveback!(R)
            continue
        end
        src = openinput(World(C.in, C.out.dst, C.err, C.sh.dir, ENV), name)
        if src isa Int
            complain(C, "$name: $(errortext(src))")
            status = 1
            continue
        end
        R = Reader(name, src, src ≢ C.in)
        try
            f(R)
        finally
            R.owned && closereader!(R)
        end
    end
    return status
end

"All lines of the files."
function alllines(C::Invocation, files::Vector{String}, stop::UInt8 = 0x0a)
    out = String[]
    status = eachinput(C, files) do R
        while (s = nextline!(C, R, stop)) ≢ nothing
            push!(out, s)
        end
    end
    return (out, status)
end

"""
Take options from the arguments. `flags` are letters without and `valued` letters with a
value; `long` gives the letters of long options. Returns the options and the rest.
"""
function takeoptions(C::Invocation, flags::String, valued::String, long::Dict{String,Char} = Dict{String,Char}(); number::Char = '\0')
    opts = Dict{Char,Vector{String}}()
    rest = String[]
    args = C.args
    i = 1
    add(c, v) = push!(get!(() -> String[], opts, c), v)
    while i ≤ length(args)
        a = args[i]
        i += 1
        if a == "--"
            append!(rest, args[i:end])
            break
        elseif startswith(a, "--")
            name, eq, value = partition(a[3:end], '=')
            c = get(long, name, '\0')
            if c == '\0'
                found = [k for k ∈ keys(long) if startswith(k, name)]
                length(found) == 1 || throw(CommandError("unrecognized option '$a'"))
                c = long[found[1]]
            end
            if c ∈ valued && !eq
                i ≤ length(args) || throw(CommandError("option '$a' requires an argument"))
                value = args[i]
                i += 1
            end
            add(c, value)
        elseif startswith(a, '-') && length(a) > 1
            if number ≠ '\0' && isdigit(a[2])
                add(number, a[2:end])
                continue
            end
            k = 2
            while k ≤ ncodeunits(a)
                c = a[k]
                k = nextind(a, k)
                if c ∈ valued
                    if k ≤ ncodeunits(a)
                        add(c, a[k:end])
                    else
                        i ≤ length(args) || throw(CommandError("option requires an argument -- '$c'"))
                        add(c, args[i])
                        i += 1
                    end
                    break
                elseif c ∈ flags
                    add(c, "")
                else
                    throw(CommandError("invalid option -- '$c'"))
                end
            end
        else
            push!(rest, a)
        end
    end
    return (opts, rest)
end
struct CommandError <: Exception
    msg::String
    status::Int
end
CommandError(msg::String) = CommandError(msg, 2)
has(opts, c::Char) = haskey(opts, c)
value(opts, c::Char, default::String = "") = haskey(opts, c) ? last(opts[c]) : default

"Run the body of a command, turning a `CommandError` into a message and a status."
function attempt(f, C::Invocation)
    try
        return f()
    catch e
        e isa CommandError || rethrow()
        complain(C, e.msg)
        return e.status
    end
end

wholenumber(s::AbstractString, what::String = "number") =
    something(tryparse(Int, s), tryparse(Int, replace(s, r"[kK]$" => "000")), missing) |> x -> x ≡ missing ? throw(CommandError("invalid $what: '$s'")) : x

# ----------------------------------------------------------------------------
# commands of the shell itself

@command ("true", ":") 0
@command "false" 1

@command "exit" begin
    status = isempty(C.args) ? C.sh.status : something(tryparse(Int, C.args[1]), 2)
    throw(ShellExit(status & 0xff))
end
@command "return" throw(ShellJump(:return, isempty(C.args) ? C.sh.status : something(tryparse(Int, C.args[1]), 2)))
@command "break" throw(ShellJump(:break, isempty(C.args) ? 1 : something(tryparse(Int, C.args[1]), 1)))
@command "continue" throw(ShellJump(:continue, isempty(C.args) ? 1 : something(tryparse(Int, C.args[1]), 1)))

@command ("cd", "chdir") begin
    dir = isempty(C.args) ? get(C.sh.vars, "HOME", "/") : C.args[1] == "-" ? get(C.sh.vars, "OLDPWD", ".") : C.args[1]
    path = normpath(isabspath(dir) ? dir : joinpath(isempty(C.sh.dir) ? pwd() : C.sh.dir, dir))
    isdir(path) || return (complain(C, "can't cd to $dir"); 2)
    C.sh.vars["OLDPWD"] = get(C.sh.vars, "PWD", "")
    C.sh.vars["PWD"] = path
    C.sh.dir = path
    0
end
@command "pwd" (putline(C, isempty(C.sh.dir) ? pwd() : rstrip(C.sh.dir, '/') |> s -> isempty(s) ? "/" : s); 0)

@command "export" begin
    for a ∈ C.args
        name, eq, v = partition(a, '=')
        eq && (C.sh.vars[name] = v)
        push!(C.sh.exported, name)
    end
    0
end
@command ("local", "readonly", "declare", "typeset") begin
    for a ∈ C.args
        name, eq, v = partition(a, '=')
        startswith(name, '-') || (C.sh.vars[name] = eq ? v : get(C.sh.vars, name, ""))
    end
    0
end
@command "unset" begin
    for name ∈ C.args
        delete!(C.sh.vars, name)
        delete!(C.sh.exported, name)
        delete!(C.sh.funcs, name)
    end
    0
end
@command "set" begin
    args = C.args
    i = 1
    while i ≤ length(args) && length(args[i]) > 1 && args[i][1] ∈ "-+" && args[i] ≠ "--"
        for c ∈ args[i][2:end]
            args[i][1] == '-' ? push!(C.sh.options, c) : delete!(C.sh.options, c)
        end
        i += 1
    end
    i ≤ length(args) && args[i] == "--" && (i += 1; C.sh.params = args[i:end])
    i ≤ length(args) && (C.sh.params = args[i:end])
    isempty(args) && for k ∈ sort!(collect(keys(C.sh.vars)))
        putline(C, k, "='", C.sh.vars[k], "'")
    end
    0
end
@command "shift" begin
    n = isempty(C.args) ? 1 : wholenumber(C.args[1])
    n > length(C.sh.params) && return complain(C, "can't shift that many")
    C.sh.params = C.sh.params[n+1:end]
    0
end
@command ("wait", "trap", "umask", "ulimit", "hash", "stty", "sync") 0

@command "eval" begin
    flushwriter!(C.out)
    n = try
        parseshell(join(C.args, ' '))
    catch e
        e isa ShellSyntax || rethrow()
        shellmessage(C.sh, "eval: $(e.msg)")
        return 2
    end
    runnode(C.sh, n)
end
@command (".", "source") begin
    isempty(C.args) && return 0
    path = fullpath(C, C.args[1])
    isfile(path) || (shellmessage(C.sh, ".: cannot open $(C.args[1]): No such file"); throw(ShellExit(2)))
    runnode(C.sh, parseshell(read(path, String)))
end
@command "exec" begin
    isempty(C.args) && return 0
    throw(ShellExit(invoke(C.sh, C.args)))
end
@command ("command", "type", "which") begin
    args = copy(C.args)
    show = C.name ≠ "command"
    while !isempty(args) && startswith(args[1], '-')
        popfirst!(args) ∈ ("-v", "-V") && (show = true)
    end
    isempty(args) && return 0
    show || return invoke(C.sh, args)
    status = 0
    for name ∈ args
        if haskey(C.sh.funcs, name) || findcommand(name) ≢ nothing
            putline(C, C.name == "type" ? "$name is a shell builtin" : name)
        else
            C.name == "type" && complain(C, "$name: not found")
            status = 1
        end
    end
    status
end

@command "read" begin
    names = [a for a ∈ C.args if !startswith(a, '-')]
    raw = "-r" ∈ C.args
    isempty(names) && push!(names, "REPLY")
    line = UInt8[]
    ended = false
    while true                                  # byte by byte, to leave the rest to others
        b = nextbyte(C.in)
        b ≡ nothing && (ended = true; break)
        b == 0x0a && break
        if b == char('\\') && !raw
            b = nextbyte(C.in)
            b ≡ nothing && break
            b == 0x0a && continue
        end
        push!(line, b)
    end
    text = String(line)
    ifs = collect(get(C.sh.vars, "IFS", " \t\n"))
    blanks = [c for c ∈ ifs if c ∈ " \t\n"]
    for (k, name) ∈ enumerate(names)
        text = String(lstrip(text, blanks))
        if k == length(names)
            C.sh.vars[name] = String(rstrip(text, blanks))
        else
            j = findfirst(c -> c ∈ ifs, text)
            C.sh.vars[name] = j ≡ nothing ? text : text[1:prevind(text, j)]
            text = j ≡ nothing ? "" : text[nextind(text, j):end]
        end
    end
    ended ? 1 : 0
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

@command ("test", "[") begin
    args = copy(C.args)
    if C.name == "["
        !isempty(args) && args[end] == "]" || return (complain(C, "missing ]"); 2)
        pop!(args)
    end
    attempt(C) do
        i = Ref(1)
        x = isempty(args) ? false : testor(C, args, i)
        i[] > length(args) || isempty(args) || throw(CommandError("$(args[i[]]): unexpected operator"))
        x ? 0 : 1
    end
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
            return op == "-nt" ? mtime(s) > mtime(t) : op == "-ot" ? mtime(s) < mtime(t) : s.inode == t.inode && s.device == t.device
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
    elseif length(t) == 2 && t[1] == '-' && k < length(a)
        y = a[k+1]
        i[] = k + 2
        path = fullpath(C, y)
        c = t[2]
        c == 'n' && return !isempty(y)
        c == 'z' && return isempty(y)
        c == 'e' && return ispath(path)
        c == 'f' && return isfile(path)
        c == 'd' && return isdir(path)
        c ∈ "hL" && return islink(path)
        c == 'p' && return isfifo(path)
        c == 'S' && return issocket(path)
        c == 'c' && return ischardev(path)
        c == 'b' && return isblockdev(path)
        c == 's' && return ispath(path) && filesize(path) > 0
        c == 'r' && return ispath(path) && !(openinput(World(NullIO(), NullIO(), NullIO(), "", ENV), path) isa Int && !isdir(path))
        c == 'w' && return ispath(path) && filemode(path) & 0o222 ≠ 0
        c == 'x' && return ispath(path) && filemode(path) & 0o111 ≠ 0
        c == 't' && return (fd = tryparse(Int, y); fd ≢ nothing && 0 ≤ fd ≤ 9 && isterminal(C.sh.fds[fd+1]))
    end
    i[] = k + 1
    return !isempty(t)
end

@command "kill" begin
    signal = 15
    args = copy(C.args)
    names = Dict("HUP" => 1, "INT" => 2, "QUIT" => 3, "ILL" => 4, "TRAP" => 5, "ABRT" => 6, "BUS" => 7, "FPE" => 8, "KILL" => 9,
                 "USR1" => 10, "SEGV" => 11, "USR2" => 12, "PIPE" => 13, "ALRM" => 14, "TERM" => 15, "STOP" => 19, "CONT" => 18)
    if !isempty(args) && startswith(args[1], '-')
        a = popfirst!(args)
        a == "-l" && return (putline(C, join(sort!(collect(keys(names)); by = k -> names[k]), ' ')); 0)
        word = a == "-s" ? popfirst!(args) : a[2:end]
        signal = something(tryparse(Int, word), get(names, replace(word, r"^SIG" => ""), nothing), 0)
    end
    status = 0
    for a ∈ args
        pid = tryparse(Int, a)
        if pid == C.sh.pid
            signal == 0 || throw(ShellKilled(signal))
        else
            complain(C, "($a) - Operation not permitted")
            status = 1
        end
    end
    status
end

@command ("sh", "bash", "dash") begin
    args = copy(C.args)
    flushwriter!(C.out)
    W = World(C.in, C.out.dst, C.err, C.sh.dir, environment(C.sh), C.sh.terminal)
    while !isempty(args) && startswith(args[1], '-') && length(args[1]) > 1
        a = popfirst!(args)
        if 'c' ∈ a
            isempty(args) && return (complain(C, "0: -c requires an argument"); 2)
            text = popfirst!(args)
            name = isempty(args) ? C.name : popfirst!(args)
            return endstatus(runshell(text, W; name, params = args))
        end
        a == "--" && break
    end
    if isempty(args)
        text = readall(C.in)
        return endstatus(runshell(text, W; name = C.name))
    end
    path = fullpath(C, args[1])
    isfile(path) || return (complain(C, "0: cannot open $(args[1]): No such file"); 2)
    endstatus(runshell(read(path, String), W; name = args[1], params = args[2:end]))
end

@command ("awk", "gawk", "nawk", "mawk", "@awk") begin
    flushwriter!(C.out)
    W = World(C.in, C.out.dst, C.err, C.sh.dir, environment(C.sh))
    status = awkmain(C.args, W; name = String(lstrip(C.name, '@')))
    status ≥ 256 ? throw(BrokenPipe()) : status
end

# ----------------------------------------------------------------------------
# output

@command "echo" begin
    args = C.args
    newline = true
    if !isempty(args) && args[1] == "-n"
        newline = false
        args = args[2:end]
    end
    text, stopped = cescapes(join(args, ' '); octalzero = true)
    put(C, text, newline && !stopped ? "\n" : "")
    0
end

@command "printf" begin
    isempty(C.args) && return (complain(C, "usage: printf format [arg ...]"); 2)
    fmt, args = C.args[1], C.args[2:end]
    status = 0
    first = true
    while first || !isempty(args)
        first = false
        before = length(args)
        i = firstindex(fmt)
        n = ncodeunits(fmt)
        lit = IOBuffer()
        done = false
        flushlit() = (s = cescapes(String(take!(lit)); octalzero = false); put(C, s[1]); s[2])
        while i ≤ n
            c = fmt[i]
            if c ≠ '%'
                print(lit, c)
                if c == '\\' && i < n
                    i = nextind(fmt, i)
                    print(lit, fmt[i])
                end
                i = nextind(fmt, i)
                continue
            end
            m = Base.match(r"^%([-+ #0]*)(\*|\d*)(?:\.(\*|\d*))?[hlLqjzt]*([a-zA-Z%])", SubString(fmt, i))
            if m ≡ nothing
                print(lit, c)
                i = nextind(fmt, i)
                continue
            end
            flushlit() && (done = true; break)
            i += ncodeunits(m.match)
            take() = isempty(args) ? "" : popfirst!(args)
            width = m.captures[2] == "*" ? something(tryparse(Int, take()), 0) : isempty(m.captures[2]) ? 0 : parse(Int, m.captures[2])
            prec = m.captures[3] ≡ nothing ? -1 : m.captures[3] == "*" ? something(tryparse(Int, take()), -1) :
                   isempty(m.captures[3]) ? 0 : parse(Int, m.captures[3])
            conv = m.captures[4][1]
            flags = m.captures[1]
            if conv == '%'
                put(C, "%")
                continue
            end
            a = take()
            if conv ∈ "sbc"
                text = conv == 'c' ? (isempty(a) ? "" : string(Base.first(a))) : a
                if conv == 'b'
                    text, stop = cescapes(a; octalzero = true)
                    stop && (put(C, text); done = true; break)
                end
                prec ≥ 0 && conv == 's' && (text = String(Base.first(text, prec)))
                put(C, '-' ∈ flags || width < 0 ? rpad(text, abs(width)) : lpad(text, width))
            else
                x, ok = printfnumber(a, conv ∈ "eEfFgGaA")
                ok || (complain(C, "$a: expected numeric value"); status = 1)
                S = Spec(conv)
                S.left = '-' ∈ flags || width < 0; S.plus = '+' ∈ flags; S.space = ' ' ∈ flags
                S.alt = '#' ∈ flags; S.zero = '0' ∈ flags
                S.width = abs(width)
                S.haveprec = prec ≥ 0
                S.prec = max(prec, 0)
                out = UInt8[]
                L = NumLocale(false)
                conv ∈ "diuxXo" ? (conv == 'i' && (S.conv = char('d')); writeinteger!(out, Float64(x), S, L)) :
                    (S.haveprec || (S.prec = 6; S.haveprec = true); writefloat!(out, Float64(x), S, L))
                put(C, String(out))
            end
        end
        done || flushlit() || nothing
        (done || length(args) == before) && break
    end
    status
end
function printfnumber(a::String, float::Bool)
    s = strip(a)
    isempty(s) && return (0, true)
    s[1] ∈ "'\"" && ncodeunits(s) > 1 && return (Int(s[nextind(s, 1)]), true)
    x = float ? tryparse(Float64, s) : startswith(s, "0x") ? tryparse(Int, s) :
        length(s) > 1 && s[1] == '0' && all(isdigit, s) ? tryparse(Int, s; base = 8) : tryparse(Int, s)
    x ≡ nothing || return (x, true)
    return (parsenum(String(s))[1], false)
end

@command "yes" begin
    text = (isempty(C.args) ? "y" : join(C.args, ' ')) * "\n"
    block = text^cld(8192, ncodeunits(text))
    while true
        write(C.out.dst, block)
        yield()
    end
end

@command "seq" attempt(C) do
    args = copy(C.args)
    sep = "\n"
    wide = false
    fmt = ""
    while !isempty(args) && Base.match(r"^-[a-z-]", args[1]) ≢ nothing
        a = popfirst!(args)
        if startswith(a, "-s")
            sep = length(a) > 2 ? a[3:end] : popfirst!(args)
        elseif startswith(a, "-f")
            fmt = length(a) > 2 ? a[3:end] : popfirst!(args)
        elseif a == "-w"
            wide = true
        end
    end
    1 ≤ length(args) ≤ 3 || throw(CommandError(isempty(args) ? "missing operand" : "extra operand '$(args[4])'", 1))
    nums = exactnumber.(args)
    lo, step, hi = length(nums) == 1 ? (big(1 // 1), big(1 // 1), nums[1]) : length(nums) == 2 ? (nums[1], big(1 // 1), nums[2]) : nums
    iszero(step) && throw(CommandError("invalid Zero increment value: '$(args[2])'", 1))
    places = maximum(a -> occursin('.', a) ? ncodeunits(a) - findfirst('.', a) : 0, args[1:max(1, end - 1)])
    function text(x)
        s = string(round(BigInt, abs(x) * big(10)^places); pad = places + 1)
        return string(x < 0 ? "-" : "", s[1:end-places], places > 0 ? "." : "", s[end-places+1:end])
    end
    k = floor(Int, (hi - lo) / step)
    items = (text(lo + i * step) for i ∈ 0:k)
    if wide && k ≥ 0
        w = max(ncodeunits(text(lo)), ncodeunits(text(lo + k * step)))
        items = (startswith(s, '-') ? "-" * lpad(s[2:end], w - 1, '0') : lpad(s, w, '0') for s ∈ items)
    end
    n = 0
    for s ∈ items
        n > 0 && put(C, sep)
        if isempty(fmt)
            put(C, s)
        else
            put(C, replace(fmt, r"%[-+ #0]*\d*(\.\d+)?[efgEFG]" => f -> formatone(String(f), parse(Float64, s))))
        end
        n += 1
    end
    n > 0 && put(C, "\n")
    0
end
"The value of a number in decimal notation."
function exactnumber(text::String)
    m = Base.match(r"^([-+]?)(\d*)\.?(\d*)(?:[eE]([-+]?\d{1,4}))?$", text)
    (m ≡ nothing || isempty(m[2] * m[3])) && throw(CommandError("invalid floating point argument: '$text'", 1))
    e = (m[4] ≡ nothing ? 0 : parse(Int, m[4])) - length(m[3])
    x = parse(BigInt, m[2] * m[3]) * (e < 0 ? 1 // big(10)^-e : big(10)^e // 1)
    return m[1] == "-" ? -x : x
end
function formatone(fmt::String, x::Float64)
    m = Base.match(r"^%([-+ #0]*)(\d*)(?:\.(\d+))?([efgEFG])$", fmt)
    S = Spec(m.captures[4][1], m.captures[3] ≡ nothing ? 6 : parse(Int, m.captures[3]))
    S.left = '-' ∈ m.captures[1]; S.plus = '+' ∈ m.captures[1]; S.zero = '0' ∈ m.captures[1]; S.space = ' ' ∈ m.captures[1]
    S.width = isempty(m.captures[2]) ? 0 : parse(Int, m.captures[2])
    return String(writefloat!(UInt8[], x, S, NumLocale(false)))
end

# ----------------------------------------------------------------------------
# reading and passing on

@command "cat" attempt(C) do
    opts, files = takeoptions(C, "nbsAETvetu", "", Dict("number" => 'n', "number-nonblank" => 'b', "squeeze-blank" => 's',
        "show-all" => 'A', "show-ends" => 'E', "show-tabs" => 'T', "show-nonprinting" => 'v'))
    ends = has(opts, 'E') || has(opts, 'A') || has(opts, 'e')
    tabs = has(opts, 'T') || has(opts, 'A') || has(opts, 't')
    marks = has(opts, 'v') || has(opts, 'A') || has(opts, 'e') || has(opts, 't')
    if isempty(opts) || collect(keys(opts)) == ['u']
        return eachinput(C, files) do R
            while true
                R.stop > R.pos || fillbuffer!(R) || break
                buf = R.buf
                GC.@preserve buf unsafe_write(C.out.dst, pointer(buf) + R.pos, UInt(R.stop - R.pos))
                R.pos = R.stop
            end
        end
    end
    k = 0
    blank = false
    eachinput(C, files) do R
        while (s = nextline!(C, R)) ≢ nothing
            if has(opts, 's')
                isempty(s) && blank && continue
                blank = isempty(s)
            end
            if has(opts, 'b') ? !isempty(s) : has(opts, 'n')
                k += 1
                put(C, lpad(string(k), 6), "\t")
            end
            marks && (s = showbytes(s))
            tabs && (s = replace(s, '\t' => "^I"))
            put(C, s, ends ? "\$" : "", R.partial ? "" : "\n")
        end
    end
end
"Text with control characters and bytes above 127 in the notation of `cat -v`."
function showbytes(s::String)
    out = IOBuffer()
    for c ∈ codeunits(s)
        b = c & 0x7f
        c ≥ 0x80 && print(out, "M-")
        c == 0x09 ? write(out, c) : b < 0x20 ? print(out, '^', Char(b + 0x40)) : b == 0x7f ? print(out, "^?") : write(out, b)
    end
    return String(take!(out))
end

@command "tac" attempt(C) do
    lines, status = alllines(C, C.args)
    foreach(s -> putline(C, s), Iterators.reverse(lines))
    status
end
@command "rev" eachinput(C, C.args) do R
    while (s = nextline!(C, R)) ≢ nothing
        put(C, reverse(s), R.partial ? "" : "\n")
    end
end

@command "head" attempt(C) do
    opts, files = takeoptions(C, "qv", "nc", Dict("lines" => 'n', "bytes" => 'c', "quiet" => 'q', "verbose" => 'v'); number = 'n')
    n = wholenumber(value(opts, 'n', "10"), "number of lines")
    first = true
    eachinput(C, files) do R
        if (length(files) > 1 && !has(opts, 'q')) || has(opts, 'v')
            putline(C, first ? "" : "\n", "==> ", R.name == "-" ? "standard input" : R.name, " <==")
            first = false
        end
        if has(opts, 'c')
            left = wholenumber(value(opts, 'c'), "number of bytes")
            while left > 0
                R.stop > R.pos || fillbuffer!(R) || break
                k = min(left, R.stop - R.pos)
                put(C, takebytes(R, R.pos, R.pos + k))
                R.pos += k
                left -= k
            end
        elseif n < 0
            lines = String[]
            while (s = nextline!(C, R)) ≢ nothing
                push!(lines, s)
                length(lines) > -n && putline(C, popfirst!(lines))
            end
        else
            k = 0
            while k < n && (s = nextline!(C, R)) ≢ nothing
                put(C, s, R.partial ? "" : "\n")
                k += 1
            end
        end
    end
end

@command "tail" attempt(C) do
    args = copy(C.args)
    !isempty(args) && Base.match(r"^\+\d+$", args[1]) ≢ nothing && (args[1] = "-n$(args[1])")
    D = Invocation(C.name, args, C.in, C.out, C.err, C.sh)
    opts, files = takeoptions(D, "qvf", "nc", Dict("lines" => 'n', "bytes" => 'c', "quiet" => 'q', "verbose" => 'v'); number = 'n')
    text = value(opts, 'n', "10")
    first = true
    eachinput(C, files) do R
        if (length(files) > 1 && !has(opts, 'q')) || has(opts, 'v')
            putline(C, first ? "" : "\n", "==> ", R.name == "-" ? "standard input" : R.name, " <==")
            first = false
        end
        if has(opts, 'c')
            data = UInt8[]
            while R.stop > R.pos || fillbuffer!(R)
                append!(data, view(R.buf, R.pos+1:R.stop))
                R.pos = R.stop
            end
            v = value(opts, 'c')
            k = abs(wholenumber(v, "number of bytes"))
            put(C, String(startswith(v, '+') ? data[max(1, k):end] : data[max(1, end - k + 1):end]))
            return
        end
        k = abs(wholenumber(text, "number of lines"))
        lines = String[]
        if startswith(text, '+')
            j = 0
            while (s = nextline!(C, R)) ≢ nothing
                j += 1
                j ≥ k && put(C, s, R.partial ? "" : "\n")
            end
        else
            while (s = nextline!(C, R)) ≢ nothing
                push!(lines, s)
                length(lines) > max(k, 1) && popfirst!(lines)
            end
            k == 0 && empty!(lines)
            for (j, s) ∈ enumerate(lines)
                put(C, s, j == length(lines) && R.partial ? "" : "\n")
            end
        end
    end
end

@command "wc" attempt(C) do
    opts, files = takeoptions(C, "lwcmL", "", Dict("lines" => 'l', "words" => 'w', "bytes" => 'c', "chars" => 'm', "max-line-length" => 'L'))
    isempty(opts) && (opts = Dict('l' => [""], 'w' => [""], 'c' => [""]))
    total = zeros(Int, 5)
    rows = Tuple{Vector{Int},String}[]
    status = eachinput(C, files) do R
        t = zeros(Int, 5)
        inword = false
        while R.stop > R.pos || fillbuffer!(R)
            for k ∈ R.pos+1:R.stop
                b = R.buf[k]
                b == 0x0a && (t[1] += 1)
                space = b == 0x20 || 0x09 ≤ b ≤ 0x0d
                !space && !inword && (t[2] += 1)
                inword = !space
                b & 0xc0 ≠ 0x80 && (t[4] += 1)
            end
            t[3] += R.stop - R.pos
            R.pos = R.stop
        end
        push!(rows, (t, R.name == "-" && isempty(files) ? "" : R.name))
        total .+= t
    end
    length(files) > 1 && push!(rows, (total, "total"))
    which = [k for (k, c) ∈ zip((1, 2, 4, 3), "lwmc") if has(opts, c)]
    width = length(which) == 1 && length(rows) == 1 ? 1 : isempty(files) || "-" ∈ files ? 7 :
            maximum(ndigits(t[3]) for (t, _) ∈ rows; init = 1)
    for (t, name) ∈ rows
        putline(C, join((lpad(string(t[k]), width) for k ∈ which), ' '), isempty(name) ? "" : " " * name)
    end
    status
end

@command "tee" attempt(C) do
    opts, files = takeoptions(C, "ai", "", Dict("append" => 'a'))
    outs = []
    status = 0
    for name ∈ files
        io = openoutput(World(C.in, C.out.dst, C.err, C.sh.dir, ENV), name, has(opts, 'a'))
        io isa Int ? (complain(C, "$name: $(errortext(io))"); status = 1) : push!(outs, io)
    end
    R = Reader("-", C.in, false)
    while R.stop > R.pos || fillbuffer!(R)
        data = R.buf[R.pos+1:R.stop]
        write(C.out.dst, data)
        foreach(io -> write(io, data), outs)
        R.pos = R.stop
    end
    foreach(io -> io ≡ C.out.dst || io ≡ C.err || closestream(io), outs)
    status
end

@command "nl" attempt(C) do
    opts, files = takeoptions(C, "p", "bnsvwi", Dict("body-numbering" => 'b', "number-separator" => 's', "number-width" => 'w'))
    all = value(opts, 'b', "t") == "a"
    sep = value(opts, 's', "\t")
    width = wholenumber(value(opts, 'w', "6"))
    k = wholenumber(value(opts, 'v', "1"))
    step = wholenumber(value(opts, 'i', "1"))
    style = value(opts, 'n', "rn")
    eachinput(C, files) do R
        while (s = nextline!(C, R)) ≢ nothing
            if all || !isempty(s)
                t = string(k)
                put(C, style == "ln" ? rpad(t, width) : lpad(t, width, style == "rz" ? '0' : ' '), sep)
                k += step
            else
                put(C, " "^(width + ncodeunits(sep)))
            end
            putline(C, s)
        end
    end
end

# ----------------------------------------------------------------------------
# lines and columns

"Ranges such as `1,3-5,7-` as pairs of numbers."
function ranges(text::String)
    out = Tuple{Int,Int}[]
    for piece ∈ split(text, (',', ' '))
        m = Base.match(r"^(\d*)(-?)(\d*)$", piece)
        (m ≡ nothing || isempty(piece) || piece == "-") && throw(CommandError("invalid field range", 1))
        lo = isempty(m.captures[1]) ? 1 : parse(Int, m.captures[1])
        hi = isempty(m.captures[2]) ? lo : isempty(m.captures[3]) ? typemax(Int) : parse(Int, m.captures[3])
        lo == 0 && throw(CommandError("fields and positions are numbered from 1", 1))
        push!(out, (lo, hi))
    end
    return out
end

@command "cut" attempt(C) do
    opts, files = takeoptions(C, "sn", "dfcbO", Dict("delimiter" => 'd', "fields" => 'f', "characters" => 'c', "bytes" => 'b',
        "only-delimited" => 's', "output-delimiter" => 'O', "complement" => 'n'))
    kind = has(opts, 'f') ? 'f' : has(opts, 'c') ? 'c' : has(opts, 'b') ? 'b' :
           throw(CommandError("you must specify a list of bytes, characters, or fields", 1))
    list = ranges(value(opts, kind))
    other = has(opts, 'n') && "--complement" ∈ C.args
    chosen(k) = any(r -> r[1] ≤ k ≤ r[2], list) ≠ other
    d = value(opts, 'd', "\t")
    isempty(d) && (d = "\0")
    sep = value(opts, 'O', kind == 'f' ? d : "")
    eachinput(C, files) do R
        while (s = nextline!(C, R)) ≢ nothing
            if kind == 'f'
                if !occursin(d, s)
                    has(opts, 's') || putline(C, s)
                    continue
                end
                putline(C, join((x for (k, x) ∈ enumerate(split(s, d)) if chosen(k)), sep))
            elseif kind == 'c'
                putline(C, join(c for (k, c) ∈ enumerate(s) if chosen(k)))
            else
                putline(C, String([b for (k, b) ∈ enumerate(codeunits(s)) if chosen(k)]))
            end
        end
    end
end

@command "paste" attempt(C) do
    opts, files = takeoptions(C, "s", "d", Dict("serial" => 's', "delimiters" => 'd'))
    delims = collect(cescapes(value(opts, 'd', "\t"); octalzero = false)[1])
    isempty(delims) && (delims = [""])
    isempty(files) && (files = ["-"])
    data = Vector{String}[]
    shared = nothing
    for f ∈ files
        if f == "-" && !has(opts, 's') && count(==("-"), files) > 1
            shared ≡ nothing && (shared = alllines(C, ["-"])[1])
            push!(data, String[])
        else
            push!(data, alllines(C, [f])[1])
        end
    end
    if shared ≢ nothing
        which = findall(==("-"), files)
        for (k, s) ∈ enumerate(shared)
            push!(data[which[mod1(k, length(which))]], s)
        end
    end
    if has(opts, 's')
        for lines ∈ data
            for (k, s) ∈ enumerate(lines)
                put(C, s, k < length(lines) ? string(delims[mod1(k, length(delims))]) : "")
            end
            put(C, "\n")
        end
        return 0
    end
    for k ∈ 1:maximum(length, data; init = 0)
        for (j, lines) ∈ enumerate(data)
            put(C, k ≤ length(lines) ? lines[k] : "", j < length(data) ? string(delims[mod1(j, length(delims))]) : "\n")
        end
    end
    0
end

@command "uniq" attempt(C) do
    opts, files = takeoptions(C, "cdui", "fsw", Dict("count" => 'c', "repeated" => 'd', "unique" => 'u', "ignore-case" => 'i',
        "skip-fields" => 'f', "skip-chars" => 's', "check-chars" => 'w'))
    skip = wholenumber(value(opts, 'f', "0"))
    chars = wholenumber(value(opts, 's', "0"))
    width = wholenumber(value(opts, 'w', "-1"))
    function key(s)
        for _ ∈ 1:skip
            s = replace(s, r"^[ \t]*[^ \t]*" => "")
        end
        s = String(chop(s; head = min(chars, length(s)), tail = 0))
        width ≥ 0 && (s = String(first(s, width)))
        return has(opts, 'i') ? lowercase(s) : s
    end
    show(s, n) = (n == 1 ? !has(opts, 'd') : !has(opts, 'u')) && putline(C, has(opts, 'c') ? lpad(string(n), 7) * " " : "", s)
    old = nothing
    oldkey = ""
    n = 0
    status = eachinput(C, files[1:min(1, end)]) do R
        while (s = nextline!(C, R)) ≢ nothing
            k = key(s)
            if old ≢ nothing && k == oldkey
                n += 1
            else
                old ≡ nothing || show(old, n)
                old, oldkey, n = s, k, 1
            end
        end
    end
    old ≡ nothing || show(old, n)
    status
end

@command "comm" attempt(C) do
    opts, files = takeoptions(C, "123", "")
    length(files) == 2 || throw(CommandError("missing operand", 1))
    a, b = alllines(C, files[1:1])[1], alllines(C, files[2:2])[1]
    bytes = byteorder(environment(C.sh))
    key(s) = bytes ? s : collationkey(s)
    disorder = [false, false]
    function check(k, lines, i)                 # line i is about to be passed
        i < length(lines) && key(lines[i+1]) < key(lines[i]) && !disorder[k] || return
        disorder[k] = true
        complain(C, "file $k is not in sorted order")
    end
    lead(k) = k == 1 ? "" : k == 2 ? (has(opts, '1') ? "" : "\t") : (has(opts, '1') ? "" : "\t") * (has(opts, '2') ? "" : "\t")
    show(k, s) = has(opts, Char('0' + k)) || putline(C, lead(k), s)
    i = j = 1
    while i ≤ length(a) || j ≤ length(b)
        c = i > length(a) ? 1 : j > length(b) ? -1 : cmp(key(a[i]), key(b[j]))
        c == 0 ? show(3, a[i]) : c < 0 ? show(1, a[i]) : show(2, b[j])
        c ≤ 0 && (check(1, a, i); i += 1)
        c ≥ 0 && (check(2, b, j); j += 1)
    end
    any(disorder) ? complain(C, "input is not in sorted order") : 0
end

@command "join" attempt(C) do
    opts, files = takeoptions(C, "i", "12tjaveo")
    length(files) == 2 || throw(CommandError("missing operand", 1))
    t = value(opts, 't')
    cutup(s) = isempty(t) ? String.(split(s)) : String.(split(s, t))
    f1 = wholenumber(value(opts, '1', value(opts, 'j', "1")))
    f2 = wholenumber(value(opts, '2', value(opts, 'j', "1")))
    a = cutup.(alllines(C, files[1:1])[1])
    b = cutup.(alllines(C, files[2:2])[1])
    sep = isempty(t) ? " " : t
    at(x, k) = k ≤ length(x) ? x[k] : ""
    others(x, k) = [x[j] for j ∈ eachindex(x) if j ≠ k]
    lonely = haskey(opts, 'a') ? opts['a'] : haskey(opts, 'v') ? opts['v'] : String[]
    used = falses(length(b))
    for x ∈ a
        hits = [j for j ∈ eachindex(b) if at(b[j], f2) == at(x, f1)]
        used[hits] .= true
        has(opts, 'v') || foreach(j -> putline(C, join([at(x, f1); others(x, f1); others(b[j], f2)], sep)), hits)
        isempty(hits) && "1" ∈ lonely && putline(C, join([at(x, f1); others(x, f1)], sep))
    end
    "2" ∈ lonely && foreach(j -> used[j] || putline(C, join([at(b[j], f2); others(b[j], f2)], sep)), eachindex(b))
    0
end

@command "fold" attempt(C) do
    opts, files = takeoptions(C, "sb", "w", Dict("width" => 'w', "spaces" => 's'); number = 'w')
    width = wholenumber(value(opts, 'w', "80"))
    eachinput(C, files) do R
        while (s = nextline!(C, R)) ≢ nothing
            chars = collect(s)
            while length(chars) > width
                k = width
                if has(opts, 's')
                    j = findlast(c -> c == ' ' || c == '\t', view(chars, 1:width))
                    j ≡ nothing || (k = j)
                end
                putline(C, String(chars[1:k]))
                deleteat!(chars, 1:k)
            end
            putline(C, String(chars))
        end
    end
end

@command "expand" attempt(C) do
    opts, files = takeoptions(C, "i", "t"; number = 't')
    width = wholenumber(value(opts, 't', "8"))
    eachinput(C, files) do R
        while (s = nextline!(C, R)) ≢ nothing
            col = 0
            for c ∈ s
                k = c == '\t' ? width - col % width : 1
                put(C, c == '\t' ? " "^k : string(c))
                col += k
            end
            put(C, "\n")
        end
    end
end

"The characters of an operand of `tr`."
function trset(text::String)
    s = collect(cescapes(text; octalzero = false)[1])
    out = Char[]
    i = 1
    while i ≤ length(s)
        rest = String(s[i:end])
        m = Base.match(r"^\[:(\w+):\]", rest)
        r = Base.match(r"^\[(.)\*(\d*)\]", rest)
        if m ≢ nothing
            bit = classbit(String(m.captures[1]))
            append!(out, [c for c ∈ '\0':'\u17f' if charclass(UInt32(c)) & bit ≠ 0])
            i += length(m.match)
        elseif r ≢ nothing
            append!(out, fill(r.captures[1][1], isempty(r.captures[2]) ? 1 : parse(Int, r.captures[2])))
            i += length(r.match)
        elseif i + 2 ≤ length(s) && s[i+1] == '-'
            append!(out, s[i]:s[i+2])
            i += 3
        else
            push!(out, s[i])
            i += 1
        end
    end
    return out
end

@command "tr" attempt(C) do
    opts, sets = takeoptions(C, "cCdst", "", Dict("complement" => 'c', "delete" => 'd', "squeeze-repeats" => 's', "truncate-set1" => 't'))
    isempty(sets) && throw(CommandError("missing operand", 1))
    a = trset(sets[1])
    inverse = has(opts, 'c') || has(opts, 'C')
    member = Set(a)
    inset(c) = (c ∈ member) ≠ inverse
    b = length(sets) > 1 ? trset(sets[2]) : Char[]
    delete = has(opts, 'd')
    squeeze = has(opts, 's')
    map = Dict{Char,Char}()
    if !delete && !isempty(b) && !inverse
        for (k, c) ∈ enumerate(a)
            k > length(b) && has(opts, 't') && break
            map[c] = k ≤ length(b) ? b[k] : b[end]
        end
    end
    again = squeeze ? Set(isempty(b) ? Char[] : b) : Set{Char}()
    last = '\0'
    any = false
    eachinput(C, String[]) do R
        carry = UInt8[]
        while R.stop > R.pos || (flushwriter!(C.out, false); fillbuffer!(R))
            text = String(append!(carry, view(R.buf, R.pos+1:R.stop)))
            R.pos = R.stop
            carry = UInt8[]
            for c ∈ text
                if delete
                    inset(c) && continue
                    squeeze && any && c == last && c ∈ again && continue
                elseif isempty(b)
                    squeeze && any && c == last && inset(c) && continue
                else
                    c = inverse ? (inset(c) ? b[end] : c) : get(map, c, c)
                    squeeze && any && c == last && c ∈ again && continue
                end
                put(C, string(c))
                last = c
                any = true
            end
        end
    end
end

# ----------------------------------------------------------------------------
# order of strings

"Whether the environment asks for the order of bytes."
function byteorder(env)
    for name ∈ ("LC_ALL", "LC_COLLATE", "LANG")
        v = get(env, name, "")
        isempty(v) || return v == "C" || v == "POSIX" || startswith(v, "C.")
    end
    return true
end

"""
    collationkey(s)

A string whose order by bytes is the order of `s` in a language such as English: first
by letters and digits, then by accents, then by case, and last by the other characters.
"""
function collationkey(s::String)
    primary, secondary, tertiary, rest = UInt8[], UInt8[], UInt8[], UInt8[]
    function letter(c::Char, accent::UInt8, upper::Bool)
        'a' ≤ c ≤ 'z' ? push!(primary, 0x30 + 2 * (c - 'a') % UInt8) : isdigit(c) ? push!(primary, 0x20 + (c - '0') % UInt8) :
            append!(primary, codeunits(string(c)))
        push!(secondary, accent)
        push!(tertiary, upper ? 0x03 : 0x02)
        push!(rest, 0xff)
    end
    for c ∈ s
        if 'a' ≤ c ≤ 'z' || isdigit(c)
            letter(c, 0x02, false)
        elseif 'A' ≤ c ≤ 'Z'
            letter(lowercase(c), 0x02, true)
        elseif isascii(c)
            c == '$' ? (push!(primary, 0x1f); push!(rest, 0xff)) : push!(rest, UInt8(c) + 0x01)
        elseif !isvalid(c)
            append!(rest, codeunits(string(c)))
        elseif isletter(c)
            upper = isuppercase(c)
            c = lowercase(c)
            pair = c == 'ß' ? "ss" : c == 'æ' ? "ae" : c == 'œ' ? "oe" : c == 'þ' ? "th" : c == 'ø' ? "o" : c == 'đ' ? "d" : c == 'ł' ? "l" : ""
            if !isempty(pair)
                foreach(x -> letter(x, 0xf0, upper), pair)
            else
                parts = collect(Base.Unicode.normalize(string(c); decompose = true))
                letter(parts[1], length(parts) > 1 ? 0x03 + (UInt32(parts[2]) & 0x7f) % UInt8 : 0x02, upper)
            end
        else
            append!(rest, codeunits(string(c)))
        end
    end
    return String(vcat(primary, 0x01, secondary, 0x01, tertiary, 0x01, rest))
end

struct SortKey
    from::Tuple{Int,Int}        # field and character
    to::Tuple{Int,Int}
    flags::Set{Char}
end

function sortkey(text::String)
    m = Base.match(r"^(\d+)(?:\.(\d+))?([bdfgiMhnRrV]*)(?:,(\d+)(?:\.(\d+))?([bdfgiMhnRrV]*))?$", text)
    m ≡ nothing && throw(CommandError("invalid number at field start: invalid count at start of '$text'"))
    num(k, default) = m.captures[k] ≡ nothing ? default : parse(Int, m.captures[k])
    flags = Set{Char}(string(m.captures[3], something(m.captures[6], "")))
    return SortKey((num(1, 1), num(2, 1)), (num(4, 0), num(5, 0)), flags)
end

"The part of a line that a key refers to."
function keytext(s::String, k::SortKey, t::String, skipblanks::Bool)
    n = ncodeunits(s)
    fields = Tuple{Int,Int}[]                   # start and end offsets
    b = codeunits(s)
    if isempty(t)
        i = 0
        while i < n
            a = i
            while i < n && b[i+1] ∈ b" \t"
                i += 1
            end
            while i < n && !(b[i+1] ∈ b" \t")
                i += 1
            end
            push!(fields, (a, i))
        end
    else
        i = 0
        while true
            j = findnext(==(codeunit(t, 1)), b, i + 1)
            push!(fields, (i, j ≡ nothing ? n : j - 1))
            j ≡ nothing && break
            i = j
        end
    end
    f, c = k.from
    f > length(fields) && return ""
    a = fields[f][1]
    if skipblanks
        while a < n && b[a+1] ∈ b" \t"
            a += 1
        end
    end
    a = min(n, GC.@preserve s skipchars(pointer(s), n, a, c - 1, false))
    f, c = k.to
    z = f == 0 || f > length(fields) ? n : c == 0 ? fields[f][2] :
        GC.@preserve s skipchars(pointer(s), n, fields[f][1], c, false)
    return z > a ? slice(s, a, z) : ""
end

"A number at the start of a text, for comparison: sign, digits before and after the point."
function decimalkey(s::String)
    m = Base.match(r"^[ \t]*(-?)0*(\d*)(?:\.(\d*))?", s)
    whole = m.captures[2]
    frac = rstrip(something(m.captures[3], ""), '0')
    zero = isempty(whole) && isempty(frac)
    return (zero ? 0 : isempty(m.captures[1]) ? 1 : -1, ncodeunits(whole), String(whole), String(frac))
end
function comparedecimal(a, b)
    a[1] ≠ b[1] && return cmp(a[1], b[1])
    c = a[2] ≠ b[2] ? cmp(a[2], b[2]) : a[3] ≠ b[3] ? cmp(a[3], b[3]) : cmp(a[4], b[4])
    return a[1] < 0 ? -c : c
end
function humankey(s::String)
    m = Base.match(r"^[ \t]*(-?\d*\.?\d*)([kKMGTPEZY]?)", s)
    x = something(tryparse(Float64, m.captures[1]), 0.0)
    return (sign(x), sign(x) * (isempty(m.captures[2]) ? 0 : findfirst(m.captures[2][1] == 'k' ? 'K' : m.captures[2][1], "KMGTPEZY")), x)
end
"Pieces of a text for the order of version numbers."
versionkey(s::String) = [isdigit(m.match[1]) ? (0, parse(BigInt, m.match), "") : (1, big(0), String(m.match)) for m ∈ eachmatch(r"\d+|\D+", s)]
const MONTHS = ("JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC")

@command "sort" attempt(C) do
    opts, files = takeoptions(C, "bdfgihMnRrVcCmsuz", "koStT", Dict("ignore-leading-blanks" => 'b', "dictionary-order" => 'd',
        "ignore-case" => 'f', "general-numeric-sort" => 'g', "human-numeric-sort" => 'h', "month-sort" => 'M', "numeric-sort" => 'n',
        "reverse" => 'r', "version-sort" => 'V', "check" => 'c', "key" => 'k', "merge" => 'm', "output" => 'o', "stable" => 's',
        "field-separator" => 't', "unique" => 'u', "zero-terminated" => 'z', "random-sort" => 'R', "buffer-size" => 'S'))
    stop = has(opts, 'z') ? 0x00 : 0x0a
    lines, status = alllines(C, files, stop)
    status == 0 || return 2
    t = value(opts, 't')
    t == "\\0" && (t = "\0")
    bytes = byteorder(environment(C.sh))
    whole = SortKey((1, 1), (0, 0), Set{Char}())
    list = haskey(opts, 'k') ? sortkey.(opts['k']) : [whole]
    general = Set(c for c ∈ "bdfgihMnRrV" if has(opts, c))
    flagsof(k) = isempty(k.flags) ? general : k.flags
    text(s, k, f) = k ≡ whole && 'b' ∉ f ? s : keytext(s, k, t, 'b' ∈ f || !isdisjoint(f, "ngMhV"))
    function prepare(s, k, f)
        x = text(s, k, f)
        'n' ∈ f && return decimalkey(x)
        'g' ∈ f && return (v = parsenum(x)[1]; isnan(v) ? -Inf : v)
        'h' ∈ f && return humankey(x)
        'V' ∈ f && return versionkey(x)
        'M' ∈ f && return something(findfirst(==(uppercase(first(lstrip(x), 3))), MONTHS), 0)
        'R' ∈ f && return hash(x, UInt(getpid()))
        'd' ∈ f && (x = filter(c -> isletter(c) || isdigit(c) || c == ' ' || c == '\t', x))
        'i' ∈ f && (x = filter(isprint, x))
        'f' ∈ f && (x = uppercase(x))
        return bytes ? x : collationkey(x)
    end
    flags = [flagsof(k) for k ∈ list]
    keys = [Any[prepare(s, k, f) for (k, f) ∈ zip(list, flags)] for s ∈ lines]
    if length(list) == 1 && isdisjoint(flags[1], "ngVhMR")
        keys = String[k[1] for k ∈ keys]
        rev = 'r' ∈ flags[1]
        order = (i, j) -> (c = cmp(keys[i], keys[j]); rev ? -c : c)
    else
        order = function (i, j)
            for (x, y, f) ∈ zip(keys[i], keys[j], flags)
                c = 'n' ∈ f ? comparedecimal(x, y) : isless(x, y) ? -1 : isless(y, x) ? 1 : 0
                c == 0 || return 'r' ∈ f ? -c : c
            end
            return 0
        end
    end
    plain = has(opts, 's') || has(opts, 'u')
    total(i, j) = (c = order(i, j); c ≠ 0 || plain ? c : has(opts, 'r') ? cmp(lines[j], lines[i]) : cmp(lines[i], lines[j]))
    if has(opts, 'c') || has(opts, 'C')
        for i ∈ 2:length(lines)
            c = total(i - 1, i)
            if c > 0 || (c == 0 && has(opts, 'u'))
                has(opts, 'c') && complain(C, "$(isempty(files) ? "-" : files[1]):$i: disorder: $(lines[i])")
                return 1
            end
        end
        return 0
    end
    perm = sort!(collect(eachindex(lines)); lt = (i, j) -> total(i, j) < 0, alg = MergeSort)
    has(opts, 'u') && (perm = [perm[k] for k ∈ eachindex(perm) if k == 1 || order(perm[k-1], perm[k]) ≠ 0])
    ending = String([stop])
    if has(opts, 'o')
        write(fullpath(C, value(opts, 'o')), join((lines[i] * ending for i ∈ perm)))
    else
        foreach(i -> put(C, lines[i], ending), perm)
    end
    0
end

# ----------------------------------------------------------------------------
# searching and editing

"A basic regular expression in the notation of extended ones."
function extended(re::String)
    out = IOBuffer()
    s = collect(re)
    i = 1
    n = length(s)
    start = true                                # where `*` stands for itself and `^` is an anchor
    while i ≤ n
        c = s[i]
        if c == '\\' && i < n
            d = s[i+1]
            i += 2
            if d ∈ "(){}|+?"
                print(out, d)
                start = d ∈ "(|"
            elseif d == 'n'
                print(out, "\\n")
                start = false
            else
                print(out, '\\', d)
                start = false
            end
            continue
        elseif c == '['
            j = i + 1
            j ≤ n && s[j] == '^' && (j += 1)
            j ≤ n && s[j] == ']' && (j += 1)
            while j ≤ n && s[j] ≠ ']'
                if s[j] == '[' && j < n && s[j+1] ∈ ":.="
                    k = findnext(==(']'), s, j + 2)
                    k ≡ nothing || (j = k)
                end
                j += 1
            end
            set = String(s[i:min(j, n)])
            print(out, replace(set, "\\" => "\\\\", "\\n" => "\n"))
            i = j + 1
        elseif c ∈ "(){}|+?"
            print(out, '\\', c)
            i += 1
        elseif c == '*' && start
            print(out, "\\*")
            i += 1
        elseif c == '^' && !start
            print(out, "\\^")
            i += 1
        elseif c == '$' && i < n && !(i + 2 ≤ n && s[i+1] == '\\' && s[i+2] ∈ ")|")
            print(out, "\\\$")
            i += 1
        else
            print(out, c)
            i += 1
        end
        start = c == '^' && start
    end
    return String(take!(out))
end

"A pattern of `grep` or `sed`: an `AwkRegex`, or a Julia `Regex` if it refers back to groups."
struct Pattern
    re::Any
    groups::Int
end
function Pattern(text::String; ere::Bool = false, icase::Bool = false)
    source = ere ? text : extended(text)
    if occursin(r"(?<!\\)(\\\\)*\\[1-9]", source)
        return Pattern(Regex(source, icase ? "mi" : "m"), count(==('('), source))
    end
    try
        re = AwkRegex(source; icase, bytemode = false)
        return Pattern(re, re.ngroups)
    catch e
        e isa RegexError || rethrow()
        throw(CommandError(e.msg))
    end
end
"Offsets of the match and its groups at or after `from`, or `nothing`."
function find(p::Pattern, s::String, from::Int)
    if p.re isa AwkRegex
        so, eo = search(p.re, s, from)
        so < 0 && return nothing
        return p.groups == 0 ? [so, eo] : captures(p.re, s, so, eo)
    end
    m = Base.match(p.re, s, thisind(s, min(from + 1, ncodeunits(s) + 1)))
    m ≡ nothing && return nothing
    out = [m.offset - 1, m.offset - 1 + ncodeunits(m.match)]
    for (k, c) ∈ enumerate(m.captures)
        c ≡ nothing ? push!(out, -1, -1) : push!(out, m.offsets[k] - 1, m.offsets[k] - 1 + ncodeunits(c))
    end
    return out
end

@command ("grep", "egrep", "fgrep") attempt(C) do
    opts, args = takeoptions(C, "EFGPvicnlLqsowxhHrRa", "emABCf", Dict("extended-regexp" => 'E', "fixed-strings" => 'F', "invert-match" => 'v',
        "ignore-case" => 'i', "count" => 'c', "line-number" => 'n', "files-with-matches" => 'l', "quiet" => 'q', "silent" => 'q',
        "no-messages" => 's', "only-matching" => 'o', "word-regexp" => 'w', "line-regexp" => 'x', "no-filename" => 'h',
        "with-filename" => 'H', "recursive" => 'r', "regexp" => 'e', "max-count" => 'm', "after-context" => 'A',
        "before-context" => 'B', "context" => 'C', "file" => 'f', "files-without-match" => 'L', "color" => 'a'))
    texts = String[]
    has(opts, 'e') && foreach(x -> append!(texts, split(x, '\n')), opts['e'])
    has(opts, 'f') && append!(texts, alllines(C, opts['f'])[1])
    if !has(opts, 'e') && !has(opts, 'f')
        isempty(args) && throw(CommandError("usage: grep [OPTION]... PATTERNS [FILE]..."))
        append!(texts, split(popfirst!(args), '\n'))
    end
    fixed = has(opts, 'F') || C.name == "fgrep"
    ere = has(opts, 'E') || has(opts, 'P') || C.name == "egrep"
    icase = has(opts, 'i')
    quote_(s) = replace(s, r"[][\\.*^$+?(){}|]" => m -> "\\" * m)
    pats = map(texts) do s
        t = fixed ? quote_(String(s)) : ere ? String(s) : extended(String(s))
        has(opts, 'x') && (t = "^($t)\$")
        Pattern(t; ere = true, icase)
    end
    wordat(s, a, b) = !(a > 0 && isnamebyte(codeunit(s, a))) && !(b < ncodeunits(s) && isnamebyte(codeunit(s, b + 1)))
    function hit(s, from = 0)
        best = nothing
        for p ∈ pats
            i = from
            while true
                m = find(p, s, i)
                m ≡ nothing && break
                if !has(opts, 'w') || wordat(s, m[1], m[2])
                    (best ≡ nothing || m[1] < best[1] || (m[1] == best[1] && m[2] > best[2])) && (best = (m[1], m[2]))
                    break
                end
                i = m[1] + 1
                i > ncodeunits(s) && break
            end
        end
        return best
    end
    files = args
    recursive = has(opts, 'r') || has(opts, 'R')
    if recursive
        roots = isempty(files) ? ["."] : files
        files = String[]
        for root ∈ roots
            isdir(fullpath(C, root)) || (push!(files, root); continue)
            for (dir, _, names) ∈ walkdir(fullpath(C, root)), name ∈ names
                path = joinpath(dir, name)
                push!(files, isabspath(root) || isempty(C.sh.dir) ? path : relpath(path, C.sh.dir))
            end
        end
        isempty(files) && return 1
    end
    named = (length(files) > 1 || recursive || has(opts, 'H')) && !has(opts, 'h')
    limit = wholenumber(value(opts, 'm', string(typemax(Int))))
    after = wholenumber(value(opts, 'A', value(opts, 'C', "0")))
    ahead = wholenumber(value(opts, 'B', value(opts, 'C', "0")))
    any = false
    quiet = Invocation(C.name, C.args, C.in, C.out, has(opts, 's') ? NullIO() : C.err, C.sh)
    status = eachinput(quiet, files) do R
        name = R.name == "-" ? "(standard input)" : R.name
        k = n = 0
        shown = 0
        due = 0
        kept = Tuple{Int,String}[]
        line(j, s, mark) = putline(C, named ? name * mark : "", has(opts, 'n') ? string(j, mark) : "", s)
        while n < limit && (s = nextline!(C, R)) ≢ nothing
            k += 1
            m = hit(s)
            if (m ≡ nothing) == has(opts, 'v')
                n += 1
                any = true
                (has(opts, 'q') || has(opts, 'l') || has(opts, 'L')) && break
                has(opts, 'c') && continue
                if has(opts, 'o')
                    while m ≢ nothing
                        m[2] > m[1] && line(k, slice(s, m[1], m[2]), ":")
                        i = max(m[2], m[1] + 1)
                        i > ncodeunits(s) && break
                        m = hit(s, i)
                    end
                    continue
                end
                (after > 0 || ahead > 0) && shown > 0 && k - length(kept) > shown + 1 && putline(C, "--")
                foreach(x -> line(x[1], x[2], "-"), kept)
                empty!(kept)
                line(k, s, ":")
                shown = k
                due = after
            elseif due > 0
                line(k, s, "-")
                shown = k
                due -= 1
            elseif ahead > 0
                push!(kept, (k, s))
                length(kept) > ahead && popfirst!(kept)
            end
        end
        has(opts, 'c') && !has(opts, 'q') && putline(C, named ? "$name:" : "", string(n))
        has(opts, 'l') && n > 0 && putline(C, name)
        has(opts, 'L') && n == 0 && putline(C, name)
    end
    any ? 0 : status ≠ 0 ? 2 : 1
end

struct SedCommand
    from::Any                   # line number, Pattern, :last or nothing
    to::Any
    negate::Bool
    name::Char
    text::String
    pattern::Any
    flags::Any
    target::Base.RefValue{Int}
    active::Base.RefValue{Int}  # last line of a range that has begun, 0 if none, −1 if open
end

"Read a script of `sed`."
function sedscript(text::String, ere::Bool, last::Base.RefValue{Any})
    s = collect(text)
    i = 1
    n = length(s)
    out = SedCommand[]
    blocks = Int[]
    labels = Dict{String,Int}()
    peek() = i ≤ n ? s[i] : '\0'
    skip(set) = while i ≤ n && s[i] ∈ set
        i += 1
    end
    function delimited(d)                       # text up to the delimiter
        buf = IOBuffer()
        inset = false
        while true
            i ≤ n || throw(CommandError("unterminated `s' or address", 1))
            c = s[i]
            if c == '\\' && i < n
                if s[i+1] == d && d ∉ "()|{}+?"
                    print(buf, d == '/' || !(d ∈ ".*[]^\$&") ? d : "\\" * d)
                else
                    print(buf, c, s[i+1])
                end
                i += 2
                continue
            elseif c == '[' && !inset
                inset = true
                print(buf, c)
                i += 1
                peek() == '^' && (print(buf, '^'); i += 1)
                peek() == ']' && (print(buf, ']'); i += 1)
                continue
            elseif c == ']' && inset
                inset = false
            elseif c == d && !inset
                i += 1
                return String(take!(buf))
            elseif c == '\n' && inset
                inset = false
            end
            print(buf, c)
            i += 1
        end
    end
    function address()
        c = peek()
        if isdigit(c)
            a = i
            skip("0123456789")
            k = parse(Int, String(s[a:i-1]))
            if peek() == '~'
                i += 1
                b = i
                skip("0123456789")
                return (k, something(tryparse(Int, String(s[b:i-1])), 0))
            end
            return k
        elseif c == '$'
            i += 1
            return :last
        elseif c == '/' || c == '\\'
            c == '\\' && (i += 1)
            d = s[i]
            i += 1
            re = delimited(d)
            icase = peek() == 'I' && (i += 1; true)
            isempty(re) && return :same
            return Pattern(re; ere, icase)
        end
        return nothing
    end
    function rest()                             # to the end of the line
        a = i
        while i ≤ n && s[i] ≠ '\n'
            i += 1
        end
        return String(s[a:i-1])
    end
    while true
        skip(" \t\n;")
        i ≤ n || break
        peek() == '#' && (rest(); continue)
        from = address()
        to = nothing
        skip(" \t")
        if peek() == ','
            i += 1
            skip(" \t")
            if peek() == '+' || peek() == '~'
                kind = s[i]
                i += 1
                a = i
                skip("0123456789")
                to = (kind, parse(Int, String(s[a:i-1])))
            else
                to = address()
                to ≡ nothing && throw(CommandError("unexpected `,'", 1))
            end
        end
        skip(" \t")
        negate = false
        while peek() == '!'
            negate = true
            i += 1
            skip(" \t")
        end
        c = peek()
        i += 1
        arg = ""
        pattern = nothing
        flags = nothing
        if c == '{'
            push!(blocks, length(out) + 1)
        elseif c == '}'
            isempty(blocks) && throw(CommandError("unexpected `}'", 1))
            out[pop!(blocks)].target[] = length(out) + 1
        elseif c == 's'
            d = peek()
            i += 1
            re = delimited(d)
            a = IOBuffer()
            while i ≤ n && s[i] ≠ d
                if s[i] == '\\' && i < n
                    s[i+1] == d ? print(a, d == '&' ? "\\&" : d) : print(a, '\\', s[i+1])
                    i += 2
                else
                    print(a, s[i])
                    i += 1
                end
            end
            i ≤ n || throw(CommandError("unterminated `s' command", 1))
            i += 1
            arg = String(take!(a))
            f = Dict{Char,Any}()
            while i ≤ n && s[i] ∈ "gpiIemM0123456789w"
                if isdigit(s[i])
                    b = i
                    skip("0123456789")
                    f['n'] = parse(Int, String(s[b:i-1]))
                elseif s[i] == 'w'
                    i += 1
                    skip(" \t")
                    f['w'] = rest()
                else
                    f[lowercase(s[i])] = true
                    i += 1
                end
            end
            pattern = isempty(re) ? :same : Pattern(re; ere, icase = haskey(f, 'i'))
            flags = f
        elseif c == 'y'
            d = peek()
            i += 1
            a = replace(delimited(d), "\\n" => "\n", "\\\\" => "\\")
            b = replace(delimited(d), "\\n" => "\n", "\\\\" => "\\")
            length(a) == length(b) || throw(CommandError("strings for `y' command are different lengths", 1))
            flags = Dict(zip(a, b))
        elseif c ∈ "aic"
            skip(" \t")
            if peek() == '\\'
                i += 1
                skip(" \t")
                peek() == '\n' && (i += 1)
            end
            buf = IOBuffer()
            while i ≤ n && s[i] ≠ '\n'
                if s[i] == '\\' && i < n
                    i += 1
                end
                print(buf, s[i])
                i += 1
            end
            arg = String(take!(buf)) * "\n"
        elseif c ∈ ":btT"
            skip(" \t")
            a = i
            while i ≤ n && s[i] ∉ (c == ':' ? "\n" : "\n;} \t")
                i += 1
            end
            arg = String(strip(String(s[a:i-1])))
            c == ':' && (labels[arg] = length(out) + 1)
        elseif c ∈ "rw"
            skip(" \t")
            arg = rest()
        elseif c ∈ "qQl"
            skip(" \t")
            a = i
            skip("0123456789")
            arg = String(s[a:i-1])
        elseif c ∉ "=dDgGhHnNpPxz"
            throw(CommandError("unknown command: `$c'", 1))
        end
        push!(out, SedCommand(from, to, negate, c, arg, pattern, flags, Ref(0), Ref(0)))
    end
    isempty(blocks) || throw(CommandError("unmatched `{'", 1))
    for c ∈ out
        if c.name ∈ "btT"
            c.target[] = isempty(c.text) ? length(out) + 1 : get(labels, c.text, 0)
            c.target[] == 0 && throw(CommandError("can't find label for jump to `$(c.text)'", 1))
        end
    end
    return out
end

"What `s` puts in place of a match."
function sedreplacement(text::String, s::String, m::Vector{Int})
    out = IOBuffer()
    mode = ' '
    once = ' '
    function add(x)
        for c ∈ x
            c = once == 'u' ? uppercase(c) : once == 'l' ? lowercase(c) : mode == 'U' ? uppercase(c) : mode == 'L' ? lowercase(c) : c
            once = ' '
            print(out, c)
        end
    end
    t = collect(text)
    i = 1
    while i ≤ length(t)
        c = t[i]
        if c == '\\' && i < length(t)
            d = t[i+1]
            i += 2
            if isdigit(d)
                k = d - '0'
                2k + 2 ≤ length(m) && m[2k+1] ≥ 0 && add(slice(s, m[2k+1], m[2k+2]))
            elseif d ∈ "UL"
                mode = d
            elseif d == 'E'
                mode = ' '
            elseif d ∈ "ul"
                once = d
            else
                add(string(d == 'n' ? '\n' : d == 't' ? '\t' : d))
            end
            continue
        end
        add(c == '&' ? slice(s, m[1], m[2]) : string(c))
        i += 1
    end
    return String(take!(out))
end

@command "sed" attempt(C) do
    opts, args = takeoptions(C, "nErsuz", "ef", Dict("quiet" => 'n', "silent" => 'n', "regexp-extended" => 'E', "expression" => 'e', "file" => 'f',
        "separate" => 's'))
    ere = has(opts, 'E') || has(opts, 'r')
    pieces = String[]
    has(opts, 'e') && append!(pieces, opts['e'])
    has(opts, 'f') && foreach(f -> push!(pieces, join(alllines(C, [f])[1], '\n')), opts['f'])
    isempty(pieces) && (isempty(args) ? throw(CommandError("usage: sed [OPTION]... {script} [input-file]...", 1)) : push!(pieces, popfirst!(args)))
    last = Ref{Any}(nothing)
    script = sedscript(join(pieces, '\n'), ere, last)
    # read one line ahead, to know the last one
    queue = Tuple{String,Bool}[]
    files = isempty(args) ? ["-"] : args
    index = 0
    R = nothing
    status = 0
    function pull()
        while true
            if R ≡ nothing
                index += 1
                index > length(files) && return false
                src = files[index] == "-" ? C.in : openinput(World(C.in, C.out.dst, C.err, C.sh.dir, ENV), files[index])
                if src isa Int
                    complain(C, "can't read $(files[index]): $(errortext(src))")
                    status = 2
                    continue
                end
                R = Reader(files[index], src, src ≢ C.in)
            end
            s = nextline!(C, R)
            if s ≢ nothing
                push!(queue, (s, R.partial))
                return true
            end
            R.owned && closereader!(R)
            R = nothing
        end
    end
    line = 0
    islast() = isempty(queue) && !pull()
    partial = false
    function nextinput()
        isempty(queue) && !pull() && return nothing
        s, partial = popfirst!(queue)
        line += 1
        return s
    end
    find_(p, s, from) = (p ≡ :same ? (p = last[]) : (last[] = p); p ≡ nothing ? throw(CommandError("no previous regular expression", 1)) : find(p, s, from))
    test(a, s) = a isa Int ? line == a : a isa Tuple ? (a[2] == 0 ? line == a[1] : line ≥ a[1] && (line - a[1]) % a[2] == 0) :
                 a ≡ :last ? islast() : find_(a, s, 0) ≢ nothing
    function selected(c, s)
        c.from ≡ nothing && return !c.negate
        c.to ≡ nothing && return test(c.from, s) ≠ c.negate
        hit = false
        if c.active[] == 0
            if test(c.from, s) || (c.from ≡ 0)
                hit = true
                t = c.to
                c.active[] = t isa Int ? (t > line ? t : 0) : t isa Tuple && t[1] == '+' ? (t[2] > 0 ? line + t[2] : 0) :
                             t isa Tuple && t[1] == '~' ? (t[2] > 0 && line % t[2] ≠ 0 ? cld(line, t[2]) * t[2] : 0) : -1
            end
        else
            hit = true
            if c.active[] > 0
                line ≥ c.active[] && (c.active[] = 0)
            elseif test(c.to, s)
                c.active[] = 0
            end
        end
        return hit ≠ c.negate
    end
    hold = ""
    later = String[]
    code = 0
    space = ""
    fresh = true                                # false: go on with what is in the pattern space
    while true
        if fresh
            s = nextinput()
            s ≡ nothing && break
            space = s
        end
        fresh = true
        show = !has(opts, 'n')
        quit = false
        replaced = false
        pc = 1
        while pc ≤ length(script)
            c = script[pc]
            pc += 1
            if !selected(c, space)
                c.name == '{' && (pc = c.target[])
                continue
            end
            k = c.name
            if k == 's'
                f = c.flags
                n = get(f, 'n', 1)
                all = haskey(f, 'g')
                out = IOBuffer()
                i = 0
                seen = made = 0
                stopped = -1
                while true
                    m = find_(c.pattern, space, i)
                    m ≡ nothing && break
                    a, b = m[1], m[2]
                    print(out, slice(space, i, a))
                    if a == b && a == stopped                # an empty match right after another
                        a ≥ ncodeunits(space) && (i = a; break)
                    else
                        seen += 1
                        if seen ≥ n && (all || made == 0)
                            print(out, sedreplacement(c.text, space, m))
                            made += 1
                        else
                            print(out, slice(space, a, b))
                        end
                    end
                    stopped = b
                    i = b
                    if a == b
                        a ≥ ncodeunits(space) && break
                        w = GC.@preserve space charwidth(pointer(space), ncodeunits(space), a, false)
                        print(out, slice(space, a, a + w))
                        i = a + w
                    end
                    made > 0 && !all && break
                end
                if made > 0
                    print(out, slice(space, i, ncodeunits(space)))
                    space = String(take!(out))
                    replaced = true
                    haskey(f, 'p') && putline(C, space)
                    if haskey(f, 'w')
                        f['w'] == "/dev/stdout" ? putline(C, space) : open(io -> println(io, space), fullpath(C, f['w']), "a")
                    end
                end
            elseif k == 'y'
                space = String([get(c.flags, x, x) for x ∈ space])
            elseif k == 'p'
                putline(C, space)
            elseif k == 'd'
                show = false
                break
            elseif k == 'D'
                j = findfirst('\n', space)
                show = false
                j ≡ nothing || (space = space[nextind(space, j):end]; fresh = false)
                break
            elseif k == 'P'
                putline(C, String(first(split(space, '\n'))))
            elseif k == 'h'
                hold = space
            elseif k == 'H'
                hold = hold * "\n" * space
            elseif k == 'g'
                space = hold
            elseif k == 'G'
                space = space * "\n" * hold
            elseif k == 'x'
                space, hold = hold, space
            elseif k == 'n'
                islast() && (quit = true; break)
                show && putline(C, space)
                foreach(t -> put(C, t), later); empty!(later)
                space = nextinput()
            elseif k == 'N'
                islast() && (quit = true; break)
                foreach(t -> put(C, t), later); empty!(later)
                space = space * "\n" * nextinput()
            elseif k == 'a'
                push!(later, c.text)
            elseif k == 'i'
                put(C, c.text)
            elseif k == 'c'
                (c.to ≡ nothing || c.negate || c.active[] == 0) && put(C, c.text)
                show = false
                break
            elseif k == '='
                putline(C, string(line))
            elseif k == 'z'
                space = ""
            elseif k == 'q' || k == 'Q'
                quit = true
                isempty(c.text) || (code = parse(Int, c.text))
                k == 'Q' && (show = false)
                break
            elseif k == 'b'
                pc = c.target[]
            elseif k == 't' || k == 'T'
                replaced == (k == 't') && (pc = c.target[])
                replaced = false
            elseif k == 'r'
                path = fullpath(C, c.text)
                isfile(path) && push!(later, read(path, String))
            elseif k == 'w'
                c.text == "/dev/stdout" ? putline(C, space) : open(io -> println(io, space), fullpath(C, c.text), "a")
            elseif k == 'l'
                putline(C, escape_string(space), "\$")
            end
        end
        show && put(C, space, partial && isempty(queue) && R ≢ nothing ? "" : "\n")
        foreach(t -> put(C, t), later)
        empty!(later)
        quit && break
    end
    R ≡ nothing || R.owned || giveback!(R)
    code ≠ 0 ? code : status
end

@command "xargs" attempt(C) do
    opts = Dict{Char,String}()
    args = copy(C.args)
    while !isempty(args) && startswith(args[1], '-') && length(args[1]) > 1
        a = popfirst!(args)
        if a[2] ∈ "nILdPs"
            opts[a[2]] = length(a) > 2 ? a[3:end] : popfirst!(args)
        else
            foreach(c -> opts[c] = "", a[2:end])
        end
    end
    isempty(args) && (args = ["echo"])
    text = readall(C.in)
    flushwriter!(C.out)
    items = if haskey(opts, 'I')
        [String(strip(x)) for x ∈ split(text, '\n'; keepempty = false)]
    elseif haskey(opts, '0')
        String.(split(text, '\0'; keepempty = false))
    elseif haskey(opts, 'd')
        String.(split(chomp(text), cescapes(opts['d']; octalzero = false)[1]))
    else
        quotedwords(text)
    end
    status = 0
    run_(a) = (s = invoke(C.sh, a); s ≠ 0 && (status = s == 127 ? 127 : 123))
    if haskey(opts, 'I')
        foreach(x -> run_([replace(a, opts['I'] => x) for a ∈ args]), items)
        return status
    end
    isempty(items) && haskey(opts, 'r') && return 0
    n = haskey(opts, 'n') ? wholenumber(opts['n']) : max(1, length(items))
    isempty(items) ? run_(args) : foreach(part -> run_([args; part]), Iterators.partition(items, n))
    status
end
"The words of a text, with quotes as `xargs` treats them."
quotedwords(text::String) = [replace(String(m.match), r"\\(.)" => s"\1", r"\"([^\"]*)\"|'([^']*)'" => s"\1\2")
                             for m ∈ eachmatch(r"(?:\\.|\"[^\"]*\"|'[^']*'|[^\s'\"\\])+", text)]

# ----------------------------------------------------------------------------
# files

@command "ls" attempt(C) do
    opts, args = takeoptions(C, "1aAdfFlhrtSRCxsinpLgoGQbU", "wI", Dict("all" => 'a', "almost-all" => 'A', "directory" => 'd', "reverse" => 'r',
        "recursive" => 'R', "color" => 'G', "human-readable" => 'h', "classify" => 'F'))
    isempty(args) && (args = ["."])
    bytes = byteorder(environment(C.sh))
    key(name) = bytes ? name : collationkey(name)
    status = 0
    info(path) = lstat(fullpath(C, path))
    function arrange!(names, dir)
        has(opts, 'f') || has(opts, 'U') || sort!(names; by = key)
        path(n) = isempty(dir) ? n : joinpath(dir, n)
        has(opts, 't') && sort!(names; by = n -> -mtime(info(path(n))), alg = MergeSort)
        has(opts, 'S') && sort!(names; by = n -> -filesize(info(path(n))), alg = MergeSort)
        has(opts, 'r') && reverse!(names)
        return names
    end
    long = has(opts, 'l') || has(opts, 'n') || has(opts, 'g') || has(opts, 'o')
    K = Clock(environment(C.sh))
    "Inode and size in front of a name."
    function front(s)
        return string(has(opts, 'i') ? "$(Int(s.inode)) " : "", has(opts, 's') ? "$(Int(s.blocks) ÷ 2) " : "")
    end
    function show(names, dir)
        if long
            stats = [info(isempty(dir) ? n : joinpath(dir, n)) for n ∈ names]
            width = maximum(s -> ndigits(filesize(s)), stats; init = 1)
            links = maximum(s -> ndigits(Int(s.nlink)), stats; init = 1)
            for (n, s) ∈ zip(names, stats)
                target = islink(s) ? " -> " * readlink(fullpath(C, isempty(dir) ? n : joinpath(dir, n))) : ""
                when = time() - mtime(s) > 15552000 ? "%b %e  %Y" : "%b %e %H:%M"
                user, group = has(opts, 'n') ? (string(Int(s.uid)), string(Int(s.gid))) : (username(s.uid), groupname(s.gid))
                putline(C, front(s), modetext(s), " ", lpad(string(s.nlink), links), " ", has(opts, 'g') ? "" : user * " ", has(opts, 'o') ? "" : group * " ",
                        lpad(string(filesize(s)), width), " ", formattime(K, when, floor(Int, mtime(s)), false), " ", n, target)
            end
            return
        end
        for n ∈ names
            mark = ""
            if has(opts, 'F') || has(opts, 'p')
                s = info(isempty(dir) ? n : joinpath(dir, n))
                mark = isdir(s) ? "/" : has(opts, 'p') ? "" : islink(s) ? "@" : filemode(s) & 0o111 ≠ 0 ? "*" : ""
            end
            putline(C, has(opts, 'i') || has(opts, 's') ? front(info(isempty(dir) ? n : joinpath(dir, n))) : "", n, mark)
        end
    end
    files = String[]
    dirs = String[]
    for a ∈ args
        path = fullpath(C, a)
        if !ispath(path) && !islink(path)
            complain(C, "cannot access '$a': No such file or directory")
            status = 2
        elseif isdir(path) && !has(opts, 'd')
            push!(dirs, a)
        else
            push!(files, a)
        end
    end
    isempty(files) || show(arrange!(files, ""), "")
    first = isempty(files)
    function list(dir)
        names = readdir(fullpath(C, dir))
        has(opts, 'a') || has(opts, 'f') ? append!(names, [".", ".."]) : has(opts, 'A') || filter!(n -> !startswith(n, '.'), names)
        arrange!(names, dir)
        if length(args) > 1 || has(opts, 'R')
            putline(C, first ? "" : "\n", dir, ":")
        end
        first = false
        (long || has(opts, 's')) && putline(C, "total ", string(sum(n -> Int(info(joinpath(dir, n)).blocks), names; init = 0) ÷ 2))
        show(names, dir)
        has(opts, 'R') && for n ∈ names
            n ∉ (".", "..") && isdir(info(joinpath(dir, n))) && list(joinpath(dir, n))
        end
    end
    foreach(list, arrange!(dirs, ""))
    status
end
function modetext(s)
    m = filemode(s)
    kind = islink(s) ? 'l' : isdir(s) ? 'd' : isfifo(s) ? 'p' : issocket(s) ? 's' : ischardev(s) ? 'c' : isblockdev(s) ? 'b' : '-'
    text = [(m >> (8 - k)) & 1 == 1 ? "rwx"[k%3+1] : '-' for k ∈ 0:8]
    for (bit, k, c) ∈ ((0o4000, 3, 's'), (0o2000, 6, 's'), (0o1000, 9, 't'))
        m & bit ≠ 0 && (text[k] = text[k] == 'x' ? c : uppercase(c))
    end
    return string(kind, text...)
end
"The entry with a number in `/etc/passwd` or `/etc/group`."
function idname(file::String, id::Integer)
    try
        for line ∈ eachline(file)
            f = split(line, ':')
            length(f) > 2 && f[3] == string(id) && return String(f[1])
        end
    catch
    end
    return string(id)
end
username(uid) = idname("/etc/passwd", uid)
groupname(gid) = idname("/etc/group", gid)
function userid(name::String = "Uid")
    ids = processids()
    return haskey(ids, name) ? ids[name][1] : 0
end

"Do something with each file; an error gives a message."
function eachfile(f, C::Invocation, names::Vector{String}, text::String)
    status = 0
    for name ∈ names
        try
            f(name)
        catch e
            (e isa SystemError || e isa Base.IOError) || rethrow()
            complain(C, "$text '$name': $(errortext(errornumber(e)))")
            status = 1
        end
    end
    return status
end

@command "rm" attempt(C) do
    opts, names = takeoptions(C, "rRfidv", "", Dict("recursive" => 'r', "force" => 'f'))
    recursive = has(opts, 'r') || has(opts, 'R')
    force = has(opts, 'f')
    isempty(names) && !force && throw(CommandError("missing operand", 1))
    eachfile(C, names, "cannot remove") do name
        path = fullpath(C, name)
        if !ispath(path) && !islink(path)
            force || throw(SystemError("rm", Libc.ENOENT))
        elseif isdir(path) && !islink(path)
            recursive || (complain(C, "cannot remove '$name': Is a directory"); return)
            normpath(abspath(path)) == "/" && throw(CommandError("it is dangerous to operate recursively on '/'", 1))
            basename(rstrip(path, '/')) ∈ (".", "..") && throw(CommandError("refusing to remove '.' or '..' directory", 1))
            rm(path; recursive = true)
        else
            rm(path)
        end
    end
end
@command "rmdir" attempt(C) do
    eachfile(C, takeoptions(C, "p", "")[2], "failed to remove") do name
        isdir(fullpath(C, name)) || throw(SystemError("rmdir", ispath(fullpath(C, name)) ? Libc.ENOTDIR : Libc.ENOENT))
        isempty(readdir(fullpath(C, name))) || throw(SystemError("rmdir", 39))
        rm(fullpath(C, name))
    end
end
@command "mkdir" attempt(C) do
    opts, names = takeoptions(C, "pv", "m", Dict("parents" => 'p', "mode" => 'm'))
    mode = has(opts, 'm') ? parse(UInt16, value(opts, 'm'); base = 8) : 0o777
    eachfile(C, names, "cannot create directory") do name
        has(opts, 'p') ? mkpath(fullpath(C, name); mode) : mkdir(fullpath(C, name); mode)
    end
end
"Where a file goes that is copied or moved to `target`."
destination(C, from, target) = isdir(fullpath(C, target)) ? joinpath(fullpath(C, target), basename(rstrip(from, '/'))) : fullpath(C, target)
@command "mv" attempt(C) do
    names = takeoptions(C, "fnv", "")[2]
    length(names) < 2 && throw(CommandError("missing file operand", 1))
    target = pop!(names)
    length(names) > 1 && !isdir(fullpath(C, target)) && throw(CommandError("target '$target': No such file or directory", 1))
    eachfile(n -> mv(fullpath(C, n), destination(C, n, target); force = true), C, names, "cannot move")
end
@command "cp" attempt(C) do
    opts, names = takeoptions(C, "rRafpvdn", "")
    length(names) < 2 && throw(CommandError("missing file operand", 1))
    target = pop!(names)
    length(names) > 1 && !isdir(fullpath(C, target)) && throw(CommandError("target '$target': No such file or directory", 1))
    eachfile(C, names, "cannot copy") do n
        from = fullpath(C, n)
        ispath(from) || throw(SystemError("cp", Libc.ENOENT))
        isdir(from) && !(has(opts, 'r') || has(opts, 'R') || has(opts, 'a')) && throw(CommandError("-r not specified; omitting directory '$n'", 1))
        to = destination(C, n, target)
        isfile(from) && isfile(to) ? write(to, read(from)) : cp(from, to; force = true)
    end
end
@command "ln" attempt(C) do
    opts, names = takeoptions(C, "sfnv", "")
    length(names) == 1 && push!(names, ".")
    target = pop!(names)
    eachfile(C, names, "failed to create link") do n
        to = destination(C, n, target)
        has(opts, 'f') && (ispath(to) || islink(to)) && rm(to)
        has(opts, 's') ? symlink(n, to) : hardlink(fullpath(C, n), to)
    end
end
@command "touch" attempt(C) do
    opts, names = takeoptions(C, "camf", "rdt")
    eachfile(C, names, "cannot touch") do n
        has(opts, 'c') && !ispath(fullpath(C, n)) || touch(fullpath(C, n))
    end
end
@command "chmod" attempt(C) do
    isempty(C.args) && throw(CommandError("missing operand", 1))
    text = C.args[1]
    mode = tryparse(UInt16, text; base = 8)
    eachfile(C, C.args[2:end], "cannot access") do n
        path = fullpath(C, n)
        m = mode
        if m ≡ nothing
            m = filemode(path) & 0o7777
            for piece ∈ split(text, ',')
                x = Base.match(r"^([ugoa]*)([-+=])([rwxXst]*)$", piece)
                x ≡ nothing && throw(CommandError("invalid mode: '$text'", 1))
                bits = sum(c -> c == 'r' ? 0o4 : c == 'w' ? 0o2 : c ∈ "xX" ? 0o1 : 0o0, x.captures[3]; init = 0)
                who = isempty(x.captures[1]) || 'a' ∈ x.captures[1] ? "ugo" : x.captures[1]
                for c ∈ who
                    shift = c == 'u' ? 6 : c == 'g' ? 3 : 0
                    x.captures[2] == "=" && (m &= ~(0o7 << shift))
                    m = x.captures[2] == "-" ? m & ~(bits << shift) : m | (bits << shift)
                end
            end
        end
        chmod(path, m)
    end
end
@command "mktemp" attempt(C) do
    opts, names = takeoptions(C, "dqu", "pt")
    path = isempty(names) ? tempname(; cleanup = false) : fullpath(C, replace(names[1], r"X{3,}" => s -> join(rand(['a':'z'; 'A':'Z'; '0':'9'], length(s)))))
    has(opts, 'd') ? mkdir(path) : touch(path)
    putline(C, path)
    0
end
@command "basename" begin
    isempty(C.args) && return complain(C, "missing operand")
    s = rstrip(C.args[1], '/')
    s = isempty(s) ? "/" : String(last(split(s, '/')))
    length(C.args) > 1 && s ≠ C.args[2] && endswith(s, C.args[2]) && (s = String(chopsuffix(s, C.args[2])))
    putline(C, s)
    0
end
@command "dirname" begin
    for a ∈ C.args
        s = rstrip(a, '/')
        j = findlast('/', s)
        putline(C, isempty(s) ? "/" : j ≡ nothing ? "." : (d = rstrip(s[1:prevind(s, j)], '/'); isempty(d) ? "/" : d))
    end
    0
end
@command ("realpath", "readlink") attempt(C) do
    opts, names = takeoptions(C, "femsn", "")
    follow = C.name == "realpath" || !isempty(opts)
    status = 0
    for n ∈ names
        path = fullpath(C, n)
        follow ? (ispath(path) ? putline(C, realpath(path)) : (status = 1)) : islink(path) ? putline(C, readlink(path)) : (status = 1)
    end
    status
end

@command "find" attempt(C) do
    args = copy(C.args)
    roots = String[]
    while !isempty(args) && args[1] ∉ ("(", "!") && !startswith(args[1], '-')
        push!(roots, popfirst!(args))
    end
    isempty(roots) && push!(roots, ".")
    tests = Function[]
    depth = typemax(Int)
    least = 0
    actions = Function[]
    negate = false
    add(f) = (g = negate ? x -> !f(x) : f; negate = false; push!(tests, g))
    while !isempty(args)
        a = popfirst!(args)
        if a == "!" || a == "-not"
            negate = !negate
        elseif a ∈ ("-name", "-iname", "-path", "-wholename")
            p = popfirst!(args)
            fold = a == "-iname"
            pat = Vector{UInt8}(fold ? lowercase(p) : p)
            add(x -> (s = a ∈ ("-path", "-wholename") ? x : basename(x); globmatches(pat, falses(length(pat)) |> collect, fold ? lowercase(s) : s)))
        elseif a == "-type"
            t = popfirst!(args)
            add(x -> (s = lstat(fullpath(C, x)); t == "f" ? isfile(s) : t == "d" ? isdir(s) : t == "l" ? islink(s) : false))
        elseif a == "-maxdepth"
            depth = wholenumber(popfirst!(args))
        elseif a == "-mindepth"
            least = wholenumber(popfirst!(args))
        elseif a == "-empty"
            add(x -> (p = fullpath(C, x); isdir(p) ? isempty(readdir(p)) : filesize(p) == 0))
        elseif a == "-print"
            push!(actions, x -> putline(C, x))
        elseif a == "-print0"
            push!(actions, x -> put(C, x, "\0"))
        elseif a ∈ ("-a", "-and")
            continue
        else
            throw(CommandError("unknown predicate `$a'", 1))
        end
    end
    isempty(actions) && push!(actions, x -> putline(C, x))
    status = 0
    function visit(path, level)
        level ≥ least && all(t -> t(path), tests) && foreach(f -> f(path), actions)
        full = fullpath(C, path)
        level < depth && isdir(full) && !islink(full) || return
        for n ∈ (try readdir(full; sort = false) catch; status = 1; String[] end)
            visit(rstrip(path, '/') * "/" * n, level + 1)
        end
    end
    for r ∈ roots
        ispath(fullpath(C, r)) ? visit(r, 0) : (complain(C, "‘$(r)’: No such file or directory"); status = 1)
    end
    status
end

@command "cmp" attempt(C) do
    opts, names = takeoptions(C, "sl", "", Dict("silent" => 's', "quiet" => 's'))
    length(names) == 1 && push!(names, "-")
    length(names) == 2 || throw(CommandError("missing operand"))
    a, b = map(names) do n
        n == "-" ? Vector{UInt8}(readall(C.in)) : try read(fullpath(C, n)) catch; throw(CommandError("$n: No such file or directory")) end
    end
    a == b && return 0
    k = findfirst(i -> a[i] ≠ b[i], 1:min(length(a), length(b)))
    if !has(opts, 's')
        if k ≡ nothing
            short, m = length(a) < length(b) ? (names[1], length(a)) : (names[2], length(b))
            complain(C, "EOF on $short after byte $m, $(m > 0 && a[m] == 0x0a ? "" : "in ")line $(count(==(0x0a), view(a, 1:m)) + (m > 0 && a[m] ≠ 0x0a))")
        else
            putline(C, "$(names[1]) $(names[2]) differ: char $k, line $(1 + count(==(0x0a), view(a, 1:k-1)))")
        end
    end
    1
end

@command "diff" attempt(C) do
    opts, names = takeoptions(C, "qurbwBiN", "U", Dict("brief" => 'q'))
    length(names) == 2 || throw(CommandError("missing operand"))
    a, b = map(n -> (n == "-" || isfile(fullpath(C, n)) ? alllines(C, [n])[1] : throw(CommandError("$n: No such file or directory"))), names)
    a == b && return 0
    has(opts, 'q') && return (putline(C, "Files $(names[1]) and $(names[2]) differ"); 1)
    # longest common subsequence
    m, n = length(a), length(b)
    L = zeros(Int32, m + 1, n + 1)
    for i ∈ m:-1:1, j ∈ n:-1:1
        L[i, j] = a[i] == b[j] ? L[i+1, j+1] + 1 : max(L[i+1, j], L[i, j+1])
    end
    i = j = 1
    span(x, y) = y ≤ x ? string(y < x ? y : x) : "$x,$y"
    while i ≤ m || j ≤ n
        if i ≤ m && j ≤ n && a[i] == b[j]
            i += 1; j += 1
            continue
        end
        p, q = i, j
        while (i ≤ m || j ≤ n) && !(i ≤ m && j ≤ n && a[i] == b[j])
            i ≤ m && (j > n || L[i+1, j] ≥ L[i, j+1]) ? (i += 1) : (j += 1)
        end
        kind = i == p ? "a" : j == q ? "d" : "c"
        putline(C, kind == "a" ? string(p - 1) : span(p, i - 1), kind, kind == "d" ? string(q - 1) : span(q, j - 1))
        foreach(s -> putline(C, "< ", s), a[p:i-1])
        kind == "c" && putline(C, "---")
        foreach(s -> putline(C, "> ", s), b[q:j-1])
    end
    1
end

@command "od" attempt(C) do
    opts, names = takeoptions(C, "cbxovd", "AtNjw", Dict("address-radix" => 'A', "format" => 't', "read-bytes" => 'N', "width" => 'w'))
    data = UInt8[]
    status = eachinput(C, names) do R
        while R.stop > R.pos || fillbuffer!(R)
            append!(data, view(R.buf, R.pos+1:R.stop))
            R.pos = R.stop
        end
    end
    has(opts, 'j') && deleteat!(data, 1:min(length(data), wholenumber(value(opts, 'j'))))
    has(opts, 'N') && resize!(data, min(length(data), wholenumber(value(opts, 'N'))))
    radix = value(opts, 'A', "o")
    address(k) = radix == "n" ? "" : string(k; base = radix == "x" ? 16 : radix == "d" ? 10 : 8, pad = radix == "x" ? 6 : 7)
    kinds = has(opts, 't') ? opts['t'] : has(opts, 'c') ? ["c"] : has(opts, 'b') ? ["o1"] : has(opts, 'x') ? ["x2"] : has(opts, 'd') ? ["u2"] : ["o2"]
    names_ = Dict(0x00 => "\\0", 0x07 => "\\a", 0x08 => "\\b", 0x0c => "\\f", 0x0a => "\\n", 0x0d => "\\r", 0x09 => "\\t", 0x0b => "\\v")
    width = wholenumber(value(opts, 'w', "16"))
    prev = nothing
    starred = false
    for k ∈ 0:width:length(data)-1
        row = data[k+1:min(end, k + width)]
        if row == prev && length(row) == width && !has(opts, 'v')
            starred || putline(C, "*")
            starred = true
            continue
        end
        starred = false
        prev = row
        for (j, kind) ∈ enumerate(kinds)
            put(C, j == 1 ? address(k) : " "^ncodeunits(address(k)))
            size = something(tryparse(Int, kind[2:end]), kind[1] ∈ "ca" ? 1 : 4)
            for a ∈ 1:size:length(row)
                x = UInt64(0)
                for (s, b) ∈ enumerate(row[a:min(end, a + size - 1)])
                    x |= UInt64(b) << (8 * (s - 1))
                end
                put(C, kind[1] == 'c' ? lpad(haskey(names_, row[a]) ? names_[row[a]] : 0x20 ≤ row[a] < 0x7f ? string(Char(row[a])) : string(row[a]; base = 8, pad = 3), 4) :
                    kind[1] == 'x' ? " " * string(x; base = 16, pad = 2size) : kind[1] == 'o' ? " " * string(x; base = 8, pad = size == 1 ? 3 : size == 2 ? 6 : 11) :
                    lpad(string(kind[1] == 'd' && x ≥ UInt64(1) << (8size - 1) ? signed(x) - (size < 8 ? 1 << 8size : 0) : x), size == 1 ? 4 : size == 2 ? 6 : 11))
            end
            put(C, "\n")
        end
    end
    radix == "n" || putline(C, address(length(data)))
    status
end

"The checksum that POSIX prescribes for `cksum`."
function posixcrc(data::Vector{UInt8})
    crc = 0x00000000
    step(crc, b) = (x = crc ⊻ (UInt32(b) << 24); for _ ∈ 1:8
        x = x & 0x80000000 ≠ 0 ? (x << 1) ⊻ 0x04c11db7 : x << 1
    end; x)
    for b ∈ data
        crc = step(crc, b)
    end
    n = length(data)
    while n > 0
        crc = step(crc, n % UInt8)
        n >>= 8
    end
    return ~crc
end
@command "cksum" eachinput(C, C.args) do R
    data = UInt8[]
    while R.stop > R.pos || fillbuffer!(R)
        append!(data, view(R.buf, R.pos+1:R.stop))
        R.pos = R.stop
    end
    putline(C, string(posixcrc(data)), " ", string(length(data)), R.name == "-" ? "" : " " * R.name)
end

# ----------------------------------------------------------------------------
# the system

@command "sleep" begin
    flushwriter!(C.out)
    units = Dict('s' => 1, 'm' => 60, 'h' => 3600, 'd' => 86400)
    for a ∈ C.args
        m = Base.match(r"^(\d*\.?\d*)([smhd]?)$", a)
        x = m ≡ nothing ? nothing : tryparse(Float64, m.captures[1])
        x ≡ nothing && return complain(C, "invalid time interval '$a'")
        sleep(max(0.001, x * (isempty(m.captures[2]) ? 1 : units[m.captures[2][1]])))
    end
    0
end

@command "date" attempt(C) do
    opts, args = takeoptions(C, "uR", "drI", Dict("utc" => 'u', "universal" => 'u', "date" => 'd', "reference" => 'r', "iso-8601" => 'I', "rfc-email" => 'R'))
    utc = has(opts, 'u')
    now = time()
    K = Clock(environment(C.sh))
    t = has(opts, 'd') ? parsedate(K, value(opts, 'd'), now, utc) : has(opts, 'r') ? mtime(fullpath(C, value(opts, 'r'))) : now
    fmt = !isempty(args) && startswith(args[1], '+') ? args[1][2:end] : has(opts, 'R') ? "%a, %d %b %Y %H:%M:%S %z" :
          has(opts, 'I') ? "%Y-%m-%d" : byteorder(environment(C.sh)) || occursin("UTF-8", get(C.sh.vars, "LC_TIME", "")) && startswith(get(C.sh.vars, "LC_TIME", ""), "C") ?
          "%a %b %e %H:%M:%S %Z %Y" : "%a %b %e %r %Z %Y"
    whole = floor(Int, t)
    nanos = lpad(string(floor(Int, (t - whole) * 1e9)), 9, '0')
    fmt = replace(fmt, "%%" => "%%", r"%(\d?)N" => m -> length(m) == 3 ? nanos[1:parse(Int, m[2])] : nanos)
    putline(C, isempty(fmt) ? "" : formattime(K, fmt, whole, utc))
    0
end
"A date in one of the common notations, relative to `now`, as seconds since 1970."
function parsedate(K::Clock, text::String, now::Float64, utc::Bool)
    s = lowercase(strip(text))
    startswith(s, '@') && return something(tryparse(Float64, s[2:end]), missing) |> x -> x ≡ missing ? throw(CommandError("invalid date '$text'", 1)) : x
    if endswith(s, r"z|utc|gmt")
        utc = true
        s = strip(replace(s, r"(z|utc|gmt)$" => ""))
    end
    tm = utc ? utctime(floor(Int, now)) : localtime(K, floor(Int, now))
    year, month, day = Int(tm.year) + 1900, Int(tm.month) + 1, Int(tm.mday)
    hour, minute, second = Int(tm.hour), Int(tm.min), Int(tm.sec)
    midnight() = (hour = minute = second = 0)
    months = Dict(lowercase(m) => k for (k, m) ∈ enumerate(MONTHS))
    sign_ = endswith(s, "ago") ? -1 : 1
    s = replace(s, r"\bago$" => "", ',' => ' ')
    while !isempty(s)
        s = strip(s)
        isempty(s) && break
        m = Base.match(r"^(\d{4})[-/](\d{1,2})[-/](\d{1,2})(t(?=\d))?", s)
        if m ≢ nothing
            year, month, day = parse.(Int, m.captures[1:3])
            midnight()
        elseif (m = Base.match(r"^(\d{1,2})/(\d{1,2})/(\d{4})", s)) ≢ nothing
            month, day, year = parse.(Int, m.captures)
            midnight()
        elseif (m = Base.match(r"^(\d{1,2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?\s*(am|pm)?", s)) ≢ nothing
            hour, minute = parse(Int, m.captures[1]), parse(Int, m.captures[2])
            second = m.captures[3] ≡ nothing ? 0 : parse(Int, m.captures[3])
            m.captures[4] ≡ nothing || (hour = hour % 12 + (m.captures[4] == "pm" ? 12 : 0))
        elseif (m = Base.match(r"^([a-z]{3})[a-z]*\.?\s+(\d{1,2})(?!\d|:)(?:\s+(\d{4})(?!\d))?", s)) ≢ nothing && haskey(months, m.captures[1])
            month, day = months[m.captures[1]], parse(Int, m.captures[2])
            m.captures[3] ≡ nothing || (year = parse(Int, m.captures[3]))
            midnight()
        elseif (m = Base.match(r"^(\d{1,2})\s+([a-z]{3})[a-z]*\.?(?:\s+(\d{4})(?!\d))?", s)) ≢ nothing && haskey(months, m.captures[2])
            month, day = months[m.captures[2]], parse(Int, m.captures[1])
            m.captures[3] ≡ nothing || (year = parse(Int, m.captures[3]))
            midnight()
        elseif (m = Base.match(r"^(now|today|yesterday|tomorrow|midnight|noon)", s)) ≢ nothing
            w = m.captures[1]
            w == "yesterday" ? (day -= 1) : w == "tomorrow" ? (day += 1) : w == "midnight" ? midnight() : w == "noon" && (midnight(); hour = 12)
        elseif (m = Base.match(r"^([-+]?)\s*(\d+|next|last|an?)\s*(second|sec|minute|min|hour|day|week|fortnight|month|year)s?", s)) ≢ nothing
            w = m.captures[2]
            k = (w == "next" || startswith(w, 'a') ? 1 : w == "last" ? -1 : parse(Int, w)) * (m.captures[1] == "-" ? -1 : 1) * sign_
            u = m.captures[3]
            startswith(u, "sec") ? (second += k) : startswith(u, "min") ? (minute += k) : u == "hour" ? (hour += k) : u == "day" ? (day += k) :
                u == "week" ? (day += 7k) : u == "fortnight" ? (day += 14k) : u == "month" ? (month += k) : (year += k)
        elseif (m = Base.match(r"^(sun|mon|tue|wed|thu|fri|sat)[a-z]*", s)) ≢ nothing
        else
            throw(CommandError("invalid date '$text'", 1))
        end
        s = s[nextind(s, 0, length(m.match) + 1):end]
    end
    return Float64(maketime(K, "$year $month $day $hour $minute $second", utc))
end

@command "hostname" (putline(C, "-s" ∈ C.args ? String(first(split(gethostname(), '.'))) : gethostname()); 0)
@command "whoami" (putline(C, username(userid())); 0)
@command "logname" (putline(C, get(C.sh.vars, "LOGNAME", username(userid()))); 0)
@command "id" attempt(C) do
    opts, _ = takeoptions(C, "ugnGr", "")
    uid, gid = userid(), userid("Gid")
    groups = get(processids(), "Groups", [gid])
    if has(opts, 'u')
        putline(C, has(opts, 'n') ? username(uid) : string(uid))
    elseif has(opts, 'g')
        putline(C, has(opts, 'n') ? groupname(gid) : string(gid))
    elseif has(opts, 'G')
        putline(C, join((has(opts, 'n') ? groupname(g) : string(g) for g ∈ unique([gid; groups])), ' '))
    else
        putline(C, "uid=$uid($(username(uid))) gid=$gid($(groupname(gid))) groups=", join(("$g($(groupname(g)))" for g ∈ unique([gid; groups])), ','))
    end
    0
end
@command "uname" attempt(C) do
    opts, _ = takeoptions(C, "asnrvmpio", "")
    readfirst(f) = try strip(read(f, String)) catch; "" end
    values = ('s' => string(Sys.KERNEL), 'n' => gethostname(), 'r' => readfirst("/proc/sys/kernel/osrelease"),
              'v' => readfirst("/proc/sys/kernel/version"), 'm' => string(Sys.ARCH), 'o' => Sys.islinux() ? "GNU/Linux" : string(Sys.KERNEL))
    putline(C, isempty(opts) ? values[1][2] : join((v for (c, v) ∈ values if has(opts, 'a') || has(opts, c)), ' '))
    0
end
@command "nproc" (putline(C, string(Sys.CPU_THREADS)); 0)
@command "tty" (isterminal(C.in) ? (putline(C, "/dev/tty"); 0) : (putline(C, "not a tty"); 1))
@command "clear" (put(C, "\e[H\e[2J"); 0)

@command "env" begin
    args = copy(C.args)
    env = environment(C.sh)
    while !isempty(args) && (occursin('=', args[1]) || startswith(args[1], '-'))
        a = popfirst!(args)
        if a == "-i" || a == "-"
            empty!(env)
        elseif a == "-u"
            delete!(env, popfirst!(args))
        elseif startswith(a, '-')
            continue
        else
            name, _, v = partition(a, '=')
            env[name] = v
        end
    end
    if isempty(args)
        for k ∈ sort!(collect(keys(env)))
            putline(C, k, "=", env[k])
        end
        return 0
    end
    sh = subshell(C.sh)
    sh.vars = copy(env)
    sh.exported = Set(keys(env))
    invoke(sh, args)
end
@command "printenv" begin
    env = environment(C.sh)
    if isempty(C.args)
        foreach(k -> putline(C, k, "=", env[k]), sort!(collect(keys(env))))
        return 0
    end
    status = 0
    for name ∈ C.args
        haskey(env, name) ? putline(C, env[name]) : (status = 1)
    end
    status
end

@command "expr" attempt(C) do
    a = C.args
    isempty(a) && throw(CommandError("missing operand"))
    i = 1
    peek() = i ≤ length(a) ? a[i] : ""
    num(x) = tryparse(Int, x)
    levels = (("|",), ("&",), ("<", "<=", "=", "==", "!=", ">=", ">"), ("+", "-"), ("*", "/", "%"), (":",))
    function primary()
        i ≤ length(a) || throw(CommandError("syntax error: missing argument after '$(a[end])'"))
        t = a[i]
        i += 1
        if t == "("
            x = binary(1)
            peek() == ")" || throw(CommandError("syntax error: expecting ')' after '$(a[i-1])'"))
            i += 1
            return x
        elseif t == "length" && i ≤ length(a)
            return string(length(primary()))
        elseif t == "substr" && i + 2 ≤ length(a)
            s, p, n = primary(), num(primary()), num(primary())
            return p ≡ nothing || n ≡ nothing || p < 1 || n < 1 ? "" : String(collect(s)[min(p, end + 1):min(end, p + n - 1)])
        elseif t == "index" && i + 1 ≤ length(a)
            s, set = primary(), primary()
            return string(something(findfirst(c -> c ∈ set, collect(s)), 0))
        end
        return t
    end
    function binary(level)
        level > length(levels) && return primary()
        x = binary(level + 1)
        while peek() ∈ levels[level]
            op = a[i]
            i += 1
            y = binary(level + 1)
            falsy(v) = isempty(v) || num(v) == 0
            if op == "|"
                x = falsy(x) ? (falsy(y) ? "0" : y) : x
            elseif op == "&"
                x = falsy(x) || falsy(y) ? "0" : x
            elseif op == ":"
                p = Pattern("^" * extended(y); ere = true)
                m = find(p, x, 0)
                x = m ≡ nothing ? (p.groups > 0 ? "" : "0") : p.groups > 0 ? (m[3] < 0 ? "" : slice(x, m[3], m[4])) : string(charcount(slice(x, 0, m[2]), false))
            elseif op ∈ levels[3]
                c = num(x) ≢ nothing && num(y) ≢ nothing ? cmp(num(x), num(y)) : cmp(x, y)
                x = (op == "<" ? c < 0 : op == "<=" ? c ≤ 0 : op ∈ ("=", "==") ? c == 0 : op == "!=" ? c ≠ 0 : op == ">=" ? c ≥ 0 : c > 0) ? "1" : "0"
            else
                m, n = num(x), num(y)
                (m ≡ nothing || n ≡ nothing) && throw(CommandError("non-integer argument"))
                op ∈ ("/", "%") && n == 0 && throw(CommandError("division by zero"))
                x = string(op == "+" ? m + n : op == "-" ? m - n : op == "*" ? m * n : op == "/" ? m ÷ n : m % n)
            end
        end
        return x
    end
    result = binary(1)
    i > length(a) || throw(CommandError("syntax error: unexpected argument '$(a[i])'"))
    putline(C, result)
    isempty(result) || result == "0" ? 1 : 0
end
