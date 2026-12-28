# The commands of the small shell: the usual tools for text and files, as Julia functions.

"The commands by name. Each is a function of an `Invocation` that returns an exit status."
const COMMANDS = Dict{String,Any}()

findcommand(name::String) = get(COMMANDS, name) do
    # after a `|`, `@sed` is `sed` as `@awk` is `awk`, and `Awkaline.@diff` is `diff`
    plain = macroless(name)
    plain ≢ name && plain ∈ MACRONAMES && return COMMANDS[plain]
    startswith(name, '/') && dirname(name) ∈ ("/bin", "/usr/bin", "/usr/local/bin", "/sbin", "/usr/sbin") ?
        get(COMMANDS, basename(name), nothing) : nothing
end

"The name of a command without the `@` of its macro and the name of the package."
macroless(name::AbstractString) = replace(name, r"^(?:Awkaline\.@|@Awkaline\.|@)" => "")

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

"Write a message of a command. The quotes ‘…’ become plain ones where the locale has no others."
function complain(C::Invocation, text::String)
    flushwriter!(C.out)
    byteorder(environment(C.sh)) && (text = replace(text, r"[‘’]" => "'"))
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

"Where a file is. An empty name stays empty: there is no such file."
fullpath(C::Invocation, name::String) = isabspath(name) || isempty(C.sh.dir) || isempty(name) ? name : joinpath(C.sh.dir, name)
"The world of the command itself, to open files in."
inner(C::Invocation) = World(C.sh, C.in, C.out.dst, C.err)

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
    R.held && (R.held = false; R.stop += 1)
    left = R.stop - R.pos
    src = R.src
    left > 0 || return
    if src isa MemPipe
        data = R.buf[R.pos+1:R.stop]
        prepend!(empty!(src.data), [data; src.data[src.pos+1:end]])
        src.pos = 0
    elseif src isa IOStream || src isa IOBuffer
        try seek(src, position(src) - (R.text ? rawlength(src, left) : left)) catch end
    end
    R.pos = R.stop
    return
end

"Call `f` with a reader for each file; `-` and no file at all mean the standard input."
function eachinput(f, C::Invocation, files::Vector{String}; trouble = (name, why) -> "$name: $why", text::Bool = false)
    status = 0
    for name ∈ (isempty(files) ? ["-"] : files)
        if name == "-"
            R = Reader("-", C.in, false; text)
            f(R)
            giveback!(R)
            continue
        end
        src = isdir(fullpath(C, name)) ? Int(Libc.EISDIR) : openinput(inner(C), name)
        if src isa Int
            complain(C, trouble(name, errortext(src)))
            status = 1
            continue
        end
        R = Reader(name, src, src ≢ C.in; text)
        try
            f(R)
        finally
            R.owned && closereader!(R)
        end
    end
    return status
end
cannotopen(name, why) = "cannot open '$name' for reading: $why"

"""
What `AWKALINE_CRLF` asks of a command, see `crlfmode`; nothing when an option of the command says `binary`.
The standard output of the command is set up for it.
"""
function textmode!(C::Invocation, binary::Bool)
    mode = crlfmode(environment(C.sh))
    mode < 0 && throw(CommandError(CRLFVALUES))
    binary && (mode = 0)
    C.out.crlf = mode & 2 ≠ 0 && crlfsink(C.out.dst)
    return mode
end

"All lines of the files."
function alllines(C::Invocation, files::Vector{String}, stop::UInt8 = 0x0a; keywords...)
    out = String[]
    status = eachinput(C, files; keywords...) do R
        while (s = nextline!(C, R, stop)) ≢ nothing
            push!(out, s)
        end
    end
    return (out, status)
end

"""
Take the options from the arguments of a command. `flags` are the letters of options without a
value, `valued` those with one, and `long` gives the letters of long options, or control characters
for those without a letter. Any other option is an error, and so is a value where none belongs.

- `optional`: letters that have a value only when it is attached to them
- `optionallong`: letters whose long form may have a value, after a `=`
- `valuedlong`: letters whose long form has a value, although the letter itself has none
- `number`: the letter that an option such as `-3` stands for

Returns the values for each letter, and the other arguments. The entry for `'\0'` has the letters
in the order in which they were given.
"""
function takeoptions(C::Invocation, flags::String, valued::String, long::Dict{String,Char} = Dict{String,Char}(); number::Char = '\0',
                     optional::String = "", optionallong::String = "", valuedlong::String = "", args::Vector{String} = C.args, first::Bool = false)
    opts = Dict{Char,Vector{String}}()
    rest = String[]
    i = 1
    function add(c, v)
        push!(get!(() -> String[], opts, c), v)
        push!(get!(() -> String[], opts, '\0'), string(c))
    end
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
                length(unique(long[k] for k ∈ found)) == 1 || throw(CommandError(isempty(found) ? "unrecognized option '$a'" : "option '$a' is ambiguous"))
                name = found[1]
                c = long[name]
            end
            if c ∈ optionallong
                add(c, value)
                continue
            elseif c ∈ valued || c ∈ valuedlong
                if !eq
                    i ≤ length(args) || throw(CommandError("option '--$name' requires an argument"))
                    value = args[i]
                    i += 1
                end
            elseif eq
                throw(CommandError("option '--$name' doesn't allow an argument"))
            end
            add(c, value)
        elseif startswith(a, '-') && length(a) > 1
            if number ≠ '\0' && isdigit(a[2])
                all(isdigit, a[2:end]) || throw(CommandError("invalid option -- '$(a[findfirst(!isdigit, a[2:end])+1])'"))
                add(number, a[2:end])
                continue
            end
            k = 2
            while k ≤ ncodeunits(a)
                c = a[k]
                k = nextind(a, k)
                if c ∈ optional
                    add(c, a[k:end])
                    break
                elseif c ∈ valued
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
        elseif first                            # what follows belongs to another command
            append!(rest, args[i-1:end])
            break
        else
            push!(rest, a)
        end
    end
    return (opts, rest)
end
"An error in the use of a command, or trouble that ends it; status 0 stands for the usual one."
struct CommandError <: Exception
    msg::String
    status::Int
end
CommandError(msg::String) = CommandError(msg, 0)
"The status with which a command reports trouble."
troublestatus(name::String) = name ∈ ("ls", "sort", "grep", "egrep", "fgrep", "diff", "cmp", "expr", "tty", "printenv") ? 2 : name == "env" ? 125 : 1

has(opts, c::Char) = haskey(opts, c)
value(opts, c::Char, default::String = "") = haskey(opts, c) ? last(opts[c]) : default
"Which of these letters was given last, or `'\\0'`."
function lastgiven(opts, letters::String)
    order = get(opts, '\0', String[])
    k = findlast(x -> x[1] ∈ letters, order)
    return k ≡ nothing ? '\0' : order[k][1]
end

"Run the body of a command, turning a `CommandError` into a message and a status."
function attempt(f, C::Invocation)
    try
        return f()
    catch e
        e isa CommandError || rethrow()
        isempty(e.msg) || complain(C, e.msg)
        return e.status == 0 ? troublestatus(C.name) : e.status
    end
end
"At most `n` operands."
atmost(names::Vector{String}, n::Int) = length(names) > n ? throw(CommandError("extra operand ‘$(names[n+1])’")) : names

"A whole number, with a suffix such as `K` or `MB` where sizes are meant."
function wholenumber(s::AbstractString, what::String = "number"; least::Int = typemin(Int), sizes::Bool = false)
    m = Base.match(r"^([-+]?\d+)(b|[kKMGTPE](?:i?B)?)?$", s)
    n = m ≡ nothing || (m[2] ≢ nothing && !sizes) ? nothing : tryparse(Int, m[1])
    n ≡ nothing && throw(CommandError("invalid $what: ‘$(s)’"))
    if m[2] ≢ nothing
        n *= m[2] == "b" ? 512 : (length(m[2]) == 2 ? 1000 : 1024)^findfirst(uppercase(m[2][1]), "KMGTPE")
    end
    n < least && throw(CommandError("invalid $what: ‘$(s)’"))
    return n
end

"The word among `choices` that is the value of an option; its beginning is enough."
function oneof(text::String, option::String, choices::String...; status::Int = 0)
    text ∈ choices && return text
    k = findall(startswith(text), collect(choices))
    length(k) == 1 && return choices[k[1]]
    throw(CommandError("$(isempty(k) ? "invalid" : "ambiguous") argument ‘$(text)’ for ‘$(option)’\nValid arguments are:\n" *
                       join(("  - ‘$(c)’" for c ∈ choices), '\n'), status))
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
    args = !isempty(C.args) && C.args[1] == "--" ? C.args[2:end] : copy(C.args)
    isempty(args) && return (shellmessage(C.sh, "printf: usage: printf format [arg ...]"); 2)
    fmt = popfirst!(args)
    status = 0
    first = true
    while first || !isempty(args)
        first = false
        before = length(args)
        i = firstindex(fmt)
        n = ncodeunits(fmt)
        lit = IOBuffer()
        done = false
        flushlit() = put(C, cescapes(replace(String(take!(lit)), r"\\[\\c]" => x -> x == "\\c" ? "\\\\c" : x); octalzero = false)[1])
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
            flushlit()
            m = Base.match(r"^%([-+ #0]*)(\*|\d*)(?:\.(\*|\d*))?[hlLjzt]*([diouxXeEfFgGaAcsb%])", SubString(fmt, i))
            if m ≡ nothing
                word = Base.match(r"^%[^a-zA-Z]*[a-zA-Z]?", SubString(fmt, i)).match
                flushwriter!(C.out)
                shellmessage(C.sh, length(word) == 1 ? "printf: missing format character" : "printf: $word: invalid directive")
                return 2
            end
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
                if !ok
                    flushwriter!(C.out)
                    shellmessage(C.sh, "printf: $a: $(startswith(strip(a), r"[-+]?\.?[0-9]") ? "not completely converted" : "expected numeric value")")
                    status = 1
                end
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
        done || flushlit()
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
    while !isempty(args) && Base.match(r"^-[^0-9.]", args[1]) ≢ nothing        # -3 is a number
        a = popfirst!(args)
        a == "--" && break
        m = Base.match(r"^(-s|-f|--separator|--format)(.*)$"s, a)
        if m ≢ nothing && (isempty(m[2]) || length(m[1]) == 2 || m[2][1] == '=')
            isempty(m[2]) && isempty(args) && throw(CommandError("option requires an argument -- '$(lstrip(m[1], '-')[1])'"))
            v = isempty(m[2]) ? popfirst!(args) : length(m[1]) == 2 ? String(m[2]) : String(m[2][2:end])
            endswith(m[1], r"-s|-separator") ? (sep = v) : (fmt = v)
        elseif a ∈ ("-w", "--equal-width")
            wide = true
        else
            throw(CommandError(startswith(a, "--") ? "unrecognized option ‘$(a)’" : "invalid option -- ‘$(a[2])’"))
        end
    end
    isempty(fmt) || Base.match(r"^(?:[^%]|%%)*%[-+ #0']*\d*(?:\.\d*)?[aefgAEFG](?:[^%]|%%)*$", fmt) ≢ nothing ||
        throw(CommandError("format ‘$(fmt)’ is not one number"))
    isempty(fmt) || !wide || throw(CommandError("format string may not be specified when printing equal width strings"))
    1 ≤ length(args) ≤ 3 || throw(CommandError(isempty(args) ? "missing operand" : "extra operand ‘$(args[4])’", 1))
    nums = exactnumber.(args)
    lo, step, hi = length(nums) == 1 ? (big(1 // 1), big(1 // 1), nums[1]) : length(nums) == 2 ? (nums[1], big(1 // 1), nums[2]) : nums
    iszero(step) && throw(CommandError("invalid Zero increment value: ‘$(args[2])’", 1))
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
            put(C, replace(fmt, r"%%|%[^a-zA-Z]*[a-zA-Z]" => f -> f == "%%" ? "%" : formatone(replace(f, "'" => ""), parse(Float64, s))))
        end
        n += 1
    end
    n > 0 && put(C, "\n")
    0
end
"The value of a number in decimal notation."
function exactnumber(text::String)
    m = Base.match(r"^([-+]?)(\d*)\.?(\d*)(?:[eE]([-+]?\d{1,4}))?$", text)
    (m ≡ nothing || isempty(m[2] * m[3])) && throw(CommandError("invalid floating point argument: ‘$(text)’", 1))
    e = (m[4] ≡ nothing ? 0 : parse(Int, m[4])) - length(m[3])
    x = parse(BigInt, m[2] * m[3]) * (e < 0 ? 1 // big(10)^-e : big(10)^e // 1)
    return m[1] == "-" ? -x : x
end
function formatone(fmt::String, x::Float64)
    m = Base.match(r"^%([-+ #0]*)(\d*)(?:\.(\d*))?([aefgAEFG])$", fmt)
    S = Spec(m.captures[4][1], m.captures[3] ≡ nothing ? 6 : isempty(m.captures[3]) ? 0 : parse(Int, m.captures[3]))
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
    if keys(opts) ⊆ ('u', '\0')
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
    _, files = takeoptions(C, "", "")
    lines = String[]
    status = eachinput(C, files; trouble = (name, why) -> "failed to open '$name' for reading: $why") do R
        while (s = nextline!(C, R)) ≢ nothing
            push!(lines, R.partial ? s : s * "\n")
        end
        foreach(s -> put(C, s), Iterators.reverse(lines))
        empty!(lines)
    end
    status
end
@command "rev" attempt(C) do
    _, files = takeoptions(C, "", "")
    eachinput(C, files; trouble = (name, why) -> "cannot open $name: $why") do R
        while (s = nextline!(C, R)) ≢ nothing
            put(C, reverse(s), R.partial ? "" : "\n")
        end
    end
end

const HEADOPTIONS = Dict("lines" => 'n', "bytes" => 'c', "quiet" => 'q', "silent" => 'q', "verbose" => 'v', "zero-terminated" => 'z')
"All that is left of an input."
function remainder(R::Reader)
    data = UInt8[]
    while R.stop > R.pos || fillbuffer!(R)
        append!(data, view(R.buf, R.pos+1:R.stop))
        R.pos = R.stop
    end
    return data
end
"Call `f` with a reader for each file, after a title if there are several files."
function titled(f, C::Invocation, opts, files::Vector{String})
    first = true
    eachinput(C, files; trouble = cannotopen) do R
        how = lastgiven(opts, "qv")
        if how == 'v' || (length(files) > 1 && how ≠ 'q')
            putline(C, first ? "" : "\n", "==> ", R.name == "-" ? "standard input" : R.name, " <==")
            first = false
        end
        f(R)
    end
end

@command "head" attempt(C) do
    opts, files = takeoptions(C, "qvz", "nc", HEADOPTIONS; number = 'n')
    bytes = lastgiven(opts, "nc") == 'c'
    n = bytes ? wholenumber(value(opts, 'c'), "number of bytes"; sizes = true) : wholenumber(value(opts, 'n', "10"), "number of lines"; sizes = true)
    drop = startswith(value(opts, bytes ? 'c' : 'n'), '-')      # all but the last
    stop = has(opts, 'z') ? 0x00 : 0x0a
    ending = String([stop])
    titled(C, opts, files) do R
        if bytes && drop
            data = remainder(R)
            put(C, String(data[1:max(0, end + n)]))
        elseif bytes
            left = n
            while left > 0
                R.stop > R.pos || (flushwriter!(C.out, false); fillbuffer!(R)) || break
                k = min(left, R.stop - R.pos)
                put(C, takebytes(R, R.pos, R.pos + k))
                R.pos += k
                left -= k
            end
        elseif drop
            lines = String[]
            while (s = nextline!(C, R, stop)) ≢ nothing
                push!(lines, s)
                length(lines) > -n && put(C, popfirst!(lines), R.partial && isempty(lines) ? "" : ending)
            end
        else
            k = 0
            while k < n && (s = nextline!(C, R, stop)) ≢ nothing
                put(C, s, R.partial ? "" : ending)
                k += 1
            end
        end
    end
end

@command "tail" attempt(C) do
    args = copy(C.args)
    !isempty(args) && Base.match(r"^\+\d+$", args[1]) ≢ nothing && (args[1] = "-n$(args[1])")
    opts, files = takeoptions(C, "qvz", "nc", HEADOPTIONS; number = 'n', args)
    bytes = lastgiven(opts, "nc") == 'c'
    text = value(opts, bytes ? 'c' : 'n', "10")
    k = abs(wholenumber(text, bytes ? "number of bytes" : "number of lines"; sizes = true))
    stop = has(opts, 'z') ? 0x00 : 0x0a
    ending = String([stop])
    titled(C, opts, files) do R
        if bytes
            data = remainder(R)
            put(C, String(startswith(text, '+') ? data[max(1, k):end] : data[max(1, end - k + 1):end]))
        elseif startswith(text, '+')
            j = 0
            while (s = nextline!(C, R, stop)) ≢ nothing
                j += 1
                j ≥ k && put(C, s, R.partial ? "" : ending)
            end
        else
            lines = String[]
            first = 1                           # what comes before is no longer needed
            while (s = nextline!(C, R, stop)) ≢ nothing
                push!(lines, s)
                length(lines) - first + 1 > k && (lines[first] = ""; first += 1)
                first > 4096 && 2first > length(lines) && (deleteat!(lines, 1:first-1); first = 1)
            end
            for j ∈ first:length(lines)
                put(C, lines[j], j == length(lines) && R.partial ? "" : ending)
            end
        end
    end
end

"The columns that a character takes when it is printed at column `col`."
columns(c::Char, col::Int) = c == '\t' ? 8 - col % 8 : isvalid(c) ? textwidth(c) : 0

@command "wc" attempt(C) do
    opts, files = takeoptions(C, "lwcmL", "", Dict("lines" => 'l', "words" => 'w', "bytes" => 'c', "chars" => 'm', "max-line-length" => 'L'))
    isempty(opts) && foreach(c -> opts[c] = [""], "lwc")
    which = [k for (k, c) ∈ enumerate("lwmcL") if has(opts, c)]
    single = bytelocale(environment(C.sh))
    total = zeros(Int, 5)
    # the width is that of the size of all files together, or 7 with a pipe among them
    sizes = [n == "-" ? (C.in isa IOStream ? stat(C.in) : nothing) : (s = stat(fullpath(C, n)); ispath(s) ? s : missing) for n ∈ (isempty(files) ? ["-"] : files)]
    sizes = collect(skipmissing(sizes))
    width = length(which) == 1 && length(files) < 2 ? 1 :
            max(ndigits(sum(s -> s ≢ nothing && isfile(s) ? filesize(s) : 0, sizes; init = 0)), any(s -> s ≡ nothing || !isfile(s), sizes) ? 7 : 1)
    status = eachinput(C, files) do R
        t = zeros(Int, 5)
        inword = false
        name = R.name
        if has(opts, 'L')                       # needs the text itself
            data = remainder(R)
            for s ∈ eachsplit(String(copy(data)), r"[\n\r\f]")
                t[5] = max(t[5], foldl((col, c) -> col + columns(c, col), s; init = 0))
            end
            R = Reader("-", IOBuffer(data), false)
        end
        while R.stop > R.pos || fillbuffer!(R)
            for k ∈ R.pos+1:R.stop
                b = R.buf[k]
                b == 0x0a && (t[1] += 1)
                space = b == 0x20 || 0x09 ≤ b ≤ 0x0d
                !space && !inword && (t[2] += 1)
                inword = !space
                (single || b & 0xc0 ≠ 0x80) && (t[3] += 1)
            end
            t[4] += R.stop - R.pos
            R.pos = R.stop
        end
        total .= [total[1:4] + t[1:4]; max(total[5], t[5])]
        putline(C, join((lpad(string(t[k]), width) for k ∈ which), ' '), isempty(files) ? "" : " " * name)
    end
    length(files) > 1 && putline(C, join((lpad(string(total[k]), width) for k ∈ which), ' '), " total")
    status
end

@command "tee" attempt(C) do
    opts, files = takeoptions(C, "ai", "", Dict("append" => 'a', "ignore-interrupts" => 'i'))   # nothing here is interrupted by -i's signal
    outs = []
    status = 0
    for name ∈ files
        io = openoutput(inner(C), name == "-" ? "./-" : name, has(opts, 'a'))
        io isa Int ? (complain(C, "$name: $(errortext(io))"); status = 1) : push!(outs, io)
    end
    R = Reader("-", C.in, false)
    try
        while R.stop > R.pos || fillbuffer!(R)
            data = R.buf[R.pos+1:R.stop]
            write(C.out.dst, data)
            foreach(io -> write(io, data), outs)
            R.pos = R.stop
        end
    finally
        foreach(io -> io ≡ C.out.dst || io ≡ C.err || closestream(io), outs)
    end
    status
end

@command "nl" attempt(C) do
    opts, files = takeoptions(C, "p", "bdfhilnsvw", Dict("body-numbering" => 'b', "section-delimiter" => 'd', "footer-numbering" => 'f', "header-numbering" => 'h',
        "line-increment" => 'i', "join-blank-lines" => 'l', "number-format" => 'n', "no-renumber" => 'p', "number-separator" => 's',
        "starting-line-number" => 'v', "number-width" => 'w'))
    function style(c, default, what)
        t = value(opts, c, default)
        t ∈ ("a", "t", "n") && return t[1]
        startswith(t, 'p') && return Pattern(String(t[2:end]))
        throw(CommandError("invalid $what numbering style: ‘$(t)’"))
    end
    styles = [style('h', "n", "header"), style('b', "t", "body"), style('f', "n", "footer")]
    d = value(opts, 'd', "\\:")
    length(d) == 1 && (d *= ":")
    sep = value(opts, 's', "\t")
    width = wholenumber(value(opts, 'w', "6"), "line number field width"; least = 1)
    from = wholenumber(value(opts, 'v', "1"), "starting line number")
    step = wholenumber(value(opts, 'i', "1"), "line number increment")
    group = wholenumber(value(opts, 'l', "1"), "line number of blank lines"; least = 1)
    form = value(opts, 'n', "rn")
    form ∈ ("ln", "rn", "rz") || throw(CommandError("invalid line numbering format: ‘$(form)’"))
    k = from
    part = 2
    blanks = 0
    eachinput(C, files) do R
        while (s = nextline!(C, R)) ≢ nothing
            section = isempty(d) ? 0 : s == d^3 ? 1 : s == d^2 ? 2 : s == d ? 3 : 0
            if section > 0
                part = section
                has(opts, 'p') || (k = from)
                put(C, "\n")
                continue
            end
            how = styles[part]
            blanks = isempty(s) ? blanks + 1 : 0
            number = how == 'a' ? !isempty(s) || blanks % group == 0 : how == 't' ? !isempty(s) : how isa Pattern && find(how, s, 0) ≢ nothing
            if number
                t = string(k)
                put(C, form == "ln" ? rpad(t, width) : form == "rn" ? lpad(t, width) : k < 0 ? "-" * lpad(t[2:end], width - 1, '0') : lpad(t, width, '0'), sep)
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

"Ranges such as `1,3-5,7-` as pairs of numbers, in order and without overlap."
function ranges(text::String, what::String)
    out = Tuple{Int,Int}[]
    for piece ∈ split(text, (',', ' ', '\t'))
        m = Base.match(r"^(\d*)(-?)(\d*)$", piece)
        m ≡ nothing && throw(CommandError("invalid $(what == "field" ? "field value" : "byte/character position") ‘$(piece)’"))
        (isempty(piece) || piece == "-") && throw(CommandError(isempty(piece) ? "$(what)s are numbered from 1" : "invalid range with no endpoint: -"))
        lo = isempty(m[1]) ? 1 : parse(Int, m[1])
        hi = isempty(m[2]) ? lo : isempty(m[3]) ? typemax(Int) : parse(Int, m[3])
        lo == 0 && throw(CommandError("$(what)s are numbered from 1"))
        hi < lo && throw(CommandError("invalid decreasing range"))
        push!(out, (lo, hi))
    end
    sort!(out)
    merged = Tuple{Int,Int}[]
    for (lo, hi) ∈ out
        !isempty(merged) && lo ≤ merged[end][2] ? (merged[end] = (merged[end][1], max(hi, merged[end][2]))) : push!(merged, (lo, hi))
    end
    return merged
end

@command "cut" attempt(C) do
    opts, files = takeoptions(C, "snz", "dfcb", Dict("delimiter" => 'd', "fields" => 'f', "characters" => 'c', "bytes" => 'b',
        "only-delimited" => 's', "zero-terminated" => 'z', "output-delimiter" => '\1', "complement" => '\2'); valuedlong = "\1")
    kinds = [c for c ∈ "fcb" if has(opts, c)]
    isempty(kinds) && throw(CommandError("you must specify a list of bytes, characters, or fields"))
    kind = kinds[1]
    (length(kinds) > 1 || length(opts[kind]) > 1) && throw(CommandError("only one list may be specified"))
    kind == 'f' || !has(opts, 'd') || throw(CommandError("an input delimiter may be specified only when operating on fields"))
    kind == 'f' || !has(opts, 's') || throw(CommandError("suppressing non-delimited lines makes sense\n\tonly when operating on fields"))
    list = ranges(value(opts, kind), kind == 'f' ? "field" : "byte/character position")
    if has(opts, '\2')                          # what is not in the list
        gaps, from = Tuple{Int,Int}[], 1
        for (lo, hi) ∈ list
            lo > from && push!(gaps, (from, lo - 1))
            from = hi == typemax(Int) ? 0 : hi + 1
        end
        from > 0 && push!(gaps, (from, typemax(Int)))
        list = gaps
    end
    d = value(opts, 'd', "\t")
    length(d) > 1 && throw(CommandError("the delimiter must be a single character"))
    isempty(d) && (d = "\0")
    sep = value(opts, '\1', kind == 'f' ? d : "")
    stop = has(opts, 'z') ? 0x00 : 0x0a
    ending = String([stop])
    eachinput(C, files) do R
        while (s = nextline!(C, R, stop)) ≢ nothing
            if kind == 'f'
                if !occursin(d, s)
                    has(opts, 's') || put(C, s, ending)
                    continue
                end
                parts = split(s, d)
                put(C, join((parts[k] for (lo, hi) ∈ list for k ∈ lo:min(hi, length(parts))), sep), ending)
            else
                items = kind == 'c' ? collect(s) : Vector{UInt8}(s)
                put(C, join((String(items[lo:min(hi, end)]) for (lo, hi) ∈ list if lo ≤ length(items)), sep), ending)
            end
        end
    end
end

@command "paste" attempt(C) do
    opts, files = takeoptions(C, "sz", "d", Dict("serial" => 's', "delimiters" => 'd', "zero-terminated" => 'z'))
    delims = String[]                           # `\0` is an empty one
    for m ∈ eachmatch(r"\\.|."s, value(opts, 'd', "\t"))
        x = m.match
        push!(delims, length(x) == 1 ? x : x == "\\0" ? "" : cescapes(String(x); octalzero = false)[1])
    end
    isempty(delims) && (delims = [""])
    isempty(files) && (files = ["-"])
    stop = has(opts, 'z') ? 0x00 : 0x0a
    ending = String([stop])
    if has(opts, 's')
        status = 0
        for f ∈ files
            lines, failed = alllines(C, [f], stop)
            status = max(status, failed)
            failed == 0 || continue
            for (k, s) ∈ enumerate(lines)
                put(C, s, k < length(lines) ? delims[mod1(k, length(delims))] : "")
            end
            put(C, ending)
        end
        return status
    end
    # `-` can stand among the files several times: those share the lines
    shared = "-" ∈ files ? alllines(C, ["-"], stop)[1] : String[]
    turns = count(==("-"), files)
    turn = 0
    data = map(files) do f
        f == "-" && return (turn += 1; shared[turn:turns:end])
        lines, failed = alllines(C, [f], stop)
        failed == 0 || throw(CommandError("", 1))
        lines
    end
    for k ∈ 1:maximum(length, data; init = 0)
        for (j, lines) ∈ enumerate(data)
            put(C, k ≤ length(lines) ? lines[k] : "", j < length(data) ? delims[mod1(j, length(delims))] : ending)
        end
    end
    0
end

@command "uniq" attempt(C) do
    opts, files = takeoptions(C, "cdDuiz", "fsw", Dict("count" => 'c', "repeated" => 'd', "unique" => 'u', "ignore-case" => 'i', "skip-fields" => 'f',
        "skip-chars" => 's', "check-chars" => 'w', "zero-terminated" => 'z', "all-repeated" => 'D', "group" => '\1'); optionallong = "D\1", number = 'f')
    atmost(files, 2)
    number(c, what) = has(opts, c) ? (try wholenumber(value(opts, c); least = 0) catch; throw(CommandError("$(value(opts, c)): invalid number of $what")) end) : c == 'w' ? typemax(Int) : 0
    skip, chars, width = number('f', "fields to skip"), number('s', "bytes to skip"), number('w', "bytes to compare")
    grouping = has(opts, '\1') ? (value(opts, '\1') |> x -> isempty(x) ? "separate" : x) : ""
    isempty(grouping) || (grouping = oneof(grouping, "--group", "prepend", "append", "separate", "both"))
    all = has(opts, 'D') ? (value(opts, 'D') |> x -> isempty(x) ? "none" : x) : ""
    isempty(all) || (all = oneof(all, "--all-repeated", "none", "prepend", "separate"))
    isempty(grouping) || !any(c -> has(opts, c), "cdDu") || throw(CommandError("--group is mutually exclusive with -c/-d/-D/-u"))
    isempty(all) || !has(opts, 'c') || throw(CommandError("printing all duplicated lines and repeat counts is meaningless"))
    stop = has(opts, 'z') ? 0x00 : 0x0a
    ending = String([stop])
    function key(s)
        for _ ∈ 1:skip
            s = replace(s, r"^[ \t]*[^ \t]*" => "")
        end
        s = String(chop(s; head = min(chars, length(s)), tail = 0))
        width < typemax(Int) && (s = String(first(s, width)))
        return has(opts, 'i') ? lowercase(s) : s
    end
    D = length(files) == 2 && files[2] ≠ "-" ? Invocation(C.name, C.args, C.in, Writer(files[2], openfile(C, files[2], false)), C.err, C.sh) : C
    shown = 0                                   # groups
    function show(lines)
        n = length(lines)
        if !isempty(grouping) || !isempty(all)
            isempty(grouping) && n == 1 && return
            how = isempty(grouping) ? all : grouping
            (how ∈ ("prepend", "both") || (how == "separate" && shown > 0)) && put(D, how == "both" && shown > 0 ? "" : ending)
            foreach(s -> put(D, s, ending), lines)
            how ∈ ("append", "both") && put(D, ending)
            shown += 1
        elseif n == 1 ? !has(opts, 'd') : !has(opts, 'u')
            put(D, has(opts, 'c') ? lpad(string(n), 7) * " " : "", lines[1], ending)
        end
    end
    group = String[]
    oldkey = ""
    status = eachinput(C, files[1:min(1, end)]) do R
        while (s = nextline!(C, R, stop)) ≢ nothing
            k = key(s)
            if !isempty(group) && k ≠ oldkey
                show(group)
                empty!(group)
            end
            push!(group, s)
            oldkey = k
        end
    end
    isempty(group) || show(group)
    D ≡ C || (flushwriter!(D.out); closestream(D.out.dst))
    status
end

@command "fold" attempt(C) do
    opts, files = takeoptions(C, "sb", "w", Dict("width" => 'w', "spaces" => 's', "bytes" => 'b'); number = 'w')
    width = wholenumber(value(opts, 'w', "80"), "number of columns"; least = 1)
    "The column behind a character that is put at column `col`."
    after(c, col) = has(opts, 'b') ? col + 1 : c == '\b' ? max(0, col - 1) : c == '\r' ? 0 : col + columns(c, col)
    eachinput(C, files) do R
        while (s = nextline!(C, R)) ≢ nothing
            chars = has(opts, 'b') ? Vector{UInt8}(s) : collect(s)
            from = 1
            col = 0
            i = 1
            while i ≤ length(chars)
                next = after(chars[i], col)
                if next > width && i > from
                    cut = i - 1
                    if has(opts, 's')
                        j = findlast(c -> Char(c) ∈ (' ', '\t'), view(chars, from:i-1))
                        j ≡ nothing || (cut = from + j - 1)
                    end
                    putline(C, String(chars[from:cut]))
                    from = cut + 1
                    col = foldl((col, c) -> after(c, col), view(chars, from:i-1); init = 0)
                    continue
                end
                col = next
                i += 1
            end
            put(C, String(chars[from:end]), R.partial ? "" : "\n")
        end
    end
end

"The columns with tabs that `-t` describes: their list, and the distance of those behind it with its start."
function tabstops(text::String)
    stops = Int[]
    every = origin = 0
    for x ∈ split(text, (',', ' '); keepempty = false)
        m = Base.match(r"^([/+]?)(\d+)$", x)
        m ≡ nothing && throw(CommandError("tab size contains invalid character(s): ‘$(x)’"))
        n = parse(Int, m[2])
        n == 0 && throw(CommandError("tab size cannot be 0"))
        if isempty(m[1])
            isempty(stops) || n > stops[end] || throw(CommandError("tab sizes must be ascending"))
            push!(stops, n)
        else
            every, origin = n, m[1] == "+" && !isempty(stops) ? stops[end] : 0
        end
    end
    length(stops) == 1 && every == 0 && return (Int[], stops[1], 0)
    return (stops, isempty(stops) && every == 0 ? 8 : every, origin)
end

@command "expand" attempt(C) do
    args = [Base.match(r"^-\d[\d,]*$", a) ≡ nothing ? a : "-t" * a[2:end] for a ∈ C.args]
    opts, files = takeoptions(C, "i", "t", Dict("initial" => 'i', "tabs" => 't'); args)
    stops, every, origin = tabstops(join(get(opts, 't', ["8"]), ','))
    function next(col)                          # the column that a tab leads to
        k = findfirst(>(col), stops)
        k ≡ nothing || return stops[k]
        return every == 0 ? col + 1 : origin + (fld(col - origin, every) + 1) * every
    end
    eachinput(C, files) do R
        while (s = nextline!(C, R)) ≢ nothing
            col = 0
            leading = true
            for c ∈ s
                leading &= c ∈ (' ', '\t')
                if c == '\t' && (leading || !has(opts, 'i'))
                    put(C, " "^(next(col) - col))
                    col = next(col)
                else
                    put(C, string(c))
                    col = c == '\b' ? max(0, col - 1) : c == '\t' ? next(col) : col + columns(c, col)
                end
            end
            put(C, R.partial ? "" : "\n")
        end
    end
end

"The capital and small letters that belong together, up to U+017F."
const LETTERPAIRS = [(c, lowercase(c)) for c ∈ 'A':'\u17f' if lowercase(c) ≠ c && uppercase(lowercase(c)) == c]
"""
The characters of an operand of `tr`; `[c*]` repeats a character until there are `filled` ones.
With `paired`, `[:upper:]` and `[:lower:]` give their letters in the same order.
"""
function trset(text::String, filled::Int = 0; paired::Bool = false)
    s = collect(cescapes(text; octalzero = false)[1])
    out = Char[]
    i = 1
    while i ≤ length(s)
        rest = String(s[i:end])
        m = Base.match(r"^\[:(\w+):\]", rest)
        r = Base.match(r"^\[(.)\*(\d*)\]"s, rest)
        e = Base.match(r"^\[=(.)=\]"s, rest)
        if e ≢ nothing
            push!(out, e[1][1])
            i += 5
        elseif m ≢ nothing
            m[1] ∈ CLASSNAMES || throw(CommandError("invalid character class ‘$(m[1])’"))
            if paired && m[1] ∈ ("upper", "lower")
                append!(out, [p[m[1] == "upper" ? 1 : 2] for p ∈ LETTERPAIRS])
                i += length(m.match)
                continue
            end
            bit = classbit(String(m.captures[1]))
            append!(out, [c for c ∈ '\0':'\u17f' if charclass(UInt32(c)) & bit ≠ 0])
            i += length(m.match)
        elseif r ≢ nothing
            n = isempty(r[2]) ? 0 : parse(Int, r[2]; base = startswith(r[2], '0') ? 8 : 10)
            append!(out, fill(r[1][1], n > 0 ? n : max(0, filled - length(out))))
            i += length(r.match)
        elseif i + 2 ≤ length(s) && s[i+1] == '-'
            s[i+2] < s[i] && throw(CommandError("range-endpoints of '$(s[i])-$(s[i+2])' are in reverse collating sequence order"))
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
    delete = has(opts, 'd')
    squeeze = has(opts, 's')
    needed = delete == squeeze ? 2 : 1
    isempty(sets) && throw(CommandError("missing operand"))
    length(sets) < needed && throw(CommandError("missing operand after ‘$(sets[1])’\nTwo strings must be given when $(delete ? "both deleting and squeezing repeats" : "translating")."))
    length(sets) > (delete ? needed : 2) && throw(CommandError("extra operand ‘$(sets[end])’" *
        (delete && !squeeze ? "\nOnly one string may be given when deleting without squeezing repeats." : "")))
    paired = !delete && length(sets) > 1
    a = trset(sets[1]; paired)
    inverse = has(opts, 'c') || has(opts, 'C')
    member = Set(a)
    inset(c) = (c ∈ member) ≠ inverse
    b = length(sets) > 1 ? trset(sets[2], length(a); paired) : Char[]
    if length(sets) > 1 && !delete
        any(m -> m[1] ∉ ("upper", "lower"), eachmatch(r"\[:(\w+):\]", sets[2])) &&
            throw(CommandError("when translating, the only character classes that may appear in\nstring2 are 'upper' and 'lower'"))
        isempty(b) && !has(opts, 't') && throw(CommandError("when not truncating set1, string2 must be non-empty"))
    end
    map = Dict{Char,Char}()
    if !delete && !isempty(b) && !inverse
        for (k, c) ∈ enumerate(a)
            k > length(b) && has(opts, 't') && break
            map[c] = k ≤ length(b) ? b[k] : b[end]
        end
    end
    again = squeeze ? Set(isempty(b) ? Char[] : b) : Set{Char}()
    last = '\0'
    begun = false
    eachinput(C, String[]) do R
        carry = UInt8[]
        while R.stop > R.pos || (flushwriter!(C.out, false); fillbuffer!(R))
            text = String(append!(carry, view(R.buf, R.pos+1:R.stop)))
            R.pos = R.stop
            carry = UInt8[]
            for c ∈ text
                if delete
                    inset(c) && continue
                    squeeze && begun && c == last && c ∈ again && continue
                elseif isempty(b)
                    squeeze && begun && c == last && inset(c) && continue
                else
                    c = inverse ? (inset(c) ? b[end] : c) : get(map, c, c)
                    squeeze && begun && c == last && c ∈ again && continue
                end
                put(C, string(c))
                last = c
                begun = true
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

"The accents in the order in which they are sorted: acute, grave, breve, circumflex, caron, ring, diaeresis, ..."
const ACCENTS = (0x01, 0x00, 0x06, 0x02, 0x0c, 0x0a, 0x08, 0x0b, 0x03, 0x07, 0x27, 0x28, 0x04, 0x09, 0x0f, 0x11, 0x1b)
function accentrank(c::Char)::UInt8
    k = findfirst(==((UInt32(c) & 0x7f) % UInt8), ACCENTS)
    return k ≡ nothing ? 0x20 + (UInt32(c) & 0x7f) % UInt8 : 0x02 + k % UInt8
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
        elseif '\u0300' ≤ c ≤ '\u036f' && !isempty(secondary)       # an accent that belongs to the letter before it
            secondary[end] == 0x02 && (secondary[end] = accentrank(c))
            push!(rest, 0xff)
        elseif isletter(c)
            upper = isuppercase(c)
            c = lowercase(c)
            pair = c == 'ß' ? "ss" : c == 'æ' ? "ae" : c == 'œ' ? "oe" : c == 'þ' ? "th" : c == 'ø' ? "o" : c == 'đ' ? "d" : c == 'ł' ? "l" : ""
            if !isempty(pair)
                foreach(x -> letter(x, 0xf0, upper), pair)
            else
                parts = collect(Base.Unicode.normalize(string(c); decompose = true))
                letter(parts[1], length(parts) > 1 ? accentrank(parts[2]) : 0x02, upper)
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
    m ≡ nothing && throw(CommandError(occursin(r"^\d", text) ? "stray character in field spec: invalid field specification ‘$(text)’" :
        "invalid number at field start: invalid count at start of ‘$(text)’"))
    num(k, default) = m.captures[k] ≡ nothing ? default : parse(Int, m.captures[k])
    num(1, 1) == 0 && throw(CommandError("field number is zero: invalid field specification ‘$(text)’"))
    num(2, 1) == 0 && throw(CommandError("character offset is zero: invalid field specification ‘$(text)’"))
    num(4, 1) == 0 && throw(CommandError("field number is zero: invalid field specification ‘$(text)’"))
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
    # `-S`, `-T`, `--parallel` and `--batch-size` say how to go about it: they do not change the result
    opts, files = takeoptions(C, "bdfgihMnRrVcCmsuz", "koStT", Dict("ignore-leading-blanks" => 'b', "dictionary-order" => 'd',
        "ignore-case" => 'f', "general-numeric-sort" => 'g', "ignore-nonprinting" => 'i', "human-numeric-sort" => 'h', "month-sort" => 'M',
        "numeric-sort" => 'n', "reverse" => 'r', "version-sort" => 'V', "check" => 'c', "key" => 'k', "merge" => 'm', "output" => 'o',
        "stable" => 's', "field-separator" => 't', "unique" => 'u', "zero-terminated" => 'z', "random-sort" => 'R', "buffer-size" => 'S',
        "temporary-directory" => 'T', "parallel" => '\1', "batch-size" => '\2', "sort" => '\3'); optionallong = "c", valuedlong = "\1\2\3")
    for x ∈ get(opts, '\3', String[])
        word = oneof(x, "--sort", "general-numeric", "human-numeric", "month", "numeric", "random", "version")
        opts[word == "month" ? 'M' : uppercase(word[1]) ∈ "RV" ? uppercase(word[1]) : word[1]] = [""]
    end
    for x ∈ get(opts, 'c', String[])
        isempty(x) || oneof(x, "--check", "quiet", "silent", "diagnose-first") == "diagnose-first" || (delete!(opts, 'c'); opts['C'] = [""])
    end
    checking = has(opts, 'c') || has(opts, 'C')
    checking && length(files) > 1 && throw(CommandError("extra operand '$(files[2])' not allowed with -$(has(opts, 'c') ? 'c' : 'C')"))
    t = value(opts, 't')
    t == "\\0" && (t = "\0")
    has(opts, 't') && isempty(t) && throw(CommandError("empty tab"))
    length(t) > 1 && throw(CommandError("multi-character tab ‘$(t)’"))
    stop = has(opts, 'z') ? 0x00 : 0x0a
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
    for f ∈ flags
        count(c -> c ∈ f, "nghM") + !isdisjoint(f, "VRdi") > 1 || continue
        throw(CommandError("options '-$(filter(∈(f), "dghiMnRV"))' are incompatible"))
    end
    lines, status = alllines(C, files, stop; trouble = (name, why) -> "cannot read: $name: $why")
    status == 0 || return 2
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
    # lines with equal keys are compared as a whole
    ranks = bytes || plain || (list[1] ≡ whole && isdisjoint(flags[1], "bdfgihMnRV")) ? nothing : collationkey.(lines)
    function total(i, j)
        c = order(i, j)
        (c ≠ 0 || plain) && return c
        c = ranks ≡ nothing ? 0 : cmp(ranks[i], ranks[j])
        c == 0 && (c = cmp(lines[i], lines[j]))
        return has(opts, 'r') ? -c : c
    end
    if checking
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
        io = openoutput(inner(C), value(opts, 'o'), false)
        io isa Int && throw(CommandError("open failed: $(value(opts, 'o')): $(errortext(io))"))
        out = Writer(value(opts, 'o'), io)
        D = Invocation(C.name, C.args, C.in, out, C.err, C.sh)
        foreach(i -> put(D, lines[i], ending), perm)
        flushwriter!(out)
        io ≡ C.out.dst || closestream(io)
    else
        foreach(i -> put(C, lines[i], ending), perm)
    end
    0
end
