# Input and output: buffered readers and writers, records, and redirections.

# ----------------------------------------------------------------------------
# pipes in memory

"""
A pipe between two tasks. Writing waits while it is full, reading while it is empty.
"""
mutable struct MemPipe <: IO
    const data::Vector{UInt8}
    pos::Int                                # bytes that have been read
    const change::Condition
    writeclosed::Bool
    readclosed::Bool
end
MemPipe() = MemPipe(UInt8[], 0, Condition(), false, false)
const PIPESIZE = 65536

function Base.unsafe_write(P::MemPipe, p::Ptr{UInt8}, n::UInt)
    done = 0
    while done < n
        P.readclosed && throw(BrokenPipe())
        room = PIPESIZE - (length(P.data) - P.pos)
        if room ≤ 0
            wait(P.change)
            continue
        end
        k = min(room, Int(n) - done)
        if P.pos > PIPESIZE
            deleteat!(P.data, 1:P.pos)
            P.pos = 0
        end
        pushbytes!(P.data, p + done, k)
        done += k
        notify(P.change)
    end
    P.readclosed && throw(BrokenPipe())
    return Int(n)
end
Base.write(P::MemPipe, b::UInt8) = (r = Ref(b); GC.@preserve r unsafe_write(P, Base.unsafe_convert(Ptr{UInt8}, r), UInt(1)))
Base.isopen(P::MemPipe) = !P.writeclosed
Base.isreadable(P::MemPipe) = true
Base.iswritable(P::MemPipe) = !P.writeclosed
Base.flush(::MemPipe) = nothing

function Base.eof(P::MemPipe)
    while length(P.data) == P.pos && !P.writeclosed
        P.readclosed && return true
        wait(P.change)
    end
    return length(P.data) == P.pos
end
function Base.readavailable(P::MemPipe)
    eof(P) && return UInt8[]
    out = P.data[P.pos+1:end]
    empty!(P.data)
    P.pos = 0
    notify(P.change)
    return out
end
closewrite!(P::MemPipe) = (P.writeclosed = true; notify(P.change); nothing)
closeread!(P::MemPipe) = (P.readclosed = true; empty!(P.data); P.pos = 0; notify(P.change); nothing)
Base.close(P::MemPipe) = (closewrite!(P); closeread!(P))

"A source without anything in it, and a sink for what nobody wants."
struct NullIO <: IO end
Base.eof(::NullIO) = true
Base.bytesavailable(::NullIO) = 0
Base.readavailable(::NullIO) = UInt8[]
Base.unsafe_write(::NullIO, ::Ptr{UInt8}, n::UInt) = Int(n)
Base.write(::NullIO, ::UInt8) = 1
Base.flush(::NullIO) = nothing
Base.isopen(::NullIO) = true
Base.close(::NullIO) = nothing

"What takes the place of a stream that was closed with `<&-` or `>&-`."
struct ClosedIO <: IO end
nothinghere(what::String) = throw(SystemError(what, Libc.EBADF))
Base.eof(::ClosedIO) = nothinghere("read")
Base.bytesavailable(::ClosedIO) = 0
Base.readavailable(::ClosedIO) = nothinghere("read")
Base.unsafe_write(::ClosedIO, ::Ptr{UInt8}, n::UInt) = n == 0 ? 0 : nothinghere("write")
Base.write(::ClosedIO, ::UInt8) = nothinghere("write")
Base.flush(::ClosedIO) = nothing
Base.isopen(::ClosedIO) = false
Base.close(::ClosedIO) = nothing

# ----------------------------------------------------------------------------
# the surroundings of a program

"Standard streams, directory and environment of a program or command."
mutable struct World
    stdin::Any
    stdout::Any
    stderr::Any
    dir::String                             # empty: the directory of the Julia process
    env::Any                                # variables of the environment
    terminal::Any                           # what `/dev/tty` stands for: `nothing`, or a source and a sink
    umask::Int                              # bits that new files do not get; -1: as the Julia process
    writers::Vector{Any}                    # commands in the background, see shell.jl
end
World(in, out, err, dir, env, terminal = nothing) = World(in, out, err, dir, env, terminal, -1, [])
World() = World(stdin, stdout, stderr, "", ENV)

inworld(W::World, name::String) = isempty(W.dir) || isabspath(name) ? name : joinpath(W.dir, name)

function printerr(W::World, s::String)
    try
        W.stdout isa IO && W.stderr ≡ W.stdout && flush(W.stdout)
        write(W.stderr, s)
        flush(W.stderr)
    catch e
        e isa InterruptException && rethrow()
    end
    return
end

"The number of the system error behind an exception."
function errornumber(e)
    e isa SystemError && return Int(e.errnum)
    e isa Base.IOError && return systemnumber(Int(e.code))
    e isa BrokenPipe && return Int(Libc.EPIPE)
    return Int(Libc.EIO)
end
"""
The number that the system has for an error of libuv. On Unix libuv has the numbers of the system,
with a minus sign; on Windows it has numbers of its own, and the name of the error tells which one it is.
"""
function systemnumber(code::Int)
    n = abs(code)
    Sys.iswindows() || return n
    name = Symbol(Base.uverrorname(Int32(-n)))
    return isdefined(Libc, name) ? Int(getfield(Libc, name)) : n
end

"What the C library of GNU says about the errors that are met most; on Windows the system has other words, or none."
const ERRORTEXTS = Dict{Int,String}(Int(getfield(Libc, name)) => text for (name, text) ∈ (
    :EPERM => "Operation not permitted", :ENOENT => "No such file or directory", :EIO => "Input/output error",
    :EBADF => "Bad file descriptor", :EAGAIN => "Resource temporarily unavailable", :ENOMEM => "Cannot allocate memory",
    :EACCES => "Permission denied", :EBUSY => "Device or resource busy", :EEXIST => "File exists",
    :EXDEV => "Invalid cross-device link", :ENOTDIR => "Not a directory", :EISDIR => "Is a directory",
    :EINVAL => "Invalid argument", :EMFILE => "Too many open files", :ENOSPC => "No space left on device",
    :ESPIPE => "Illegal seek", :EROFS => "Read-only file system", :EPIPE => "Broken pipe",
    :ENAMETOOLONG => "File name too long", :ENOTEMPTY => "Directory not empty", :ELOOP => "Too many levels of symbolic links",
    :EADDRINUSE => "Address already in use", :EADDRNOTAVAIL => "Cannot assign requested address",
    :ENETUNREACH => "Network is unreachable", :ECONNABORTED => "Software caused connection abort",
    :ECONNRESET => "Connection reset by peer", :ENOTCONN => "Transport endpoint is not connected",
    :ETIMEDOUT => "Connection timed out", :ECONNREFUSED => "Connection refused", :EHOSTUNREACH => "No route to host") if isdefined(Libc, name))

errortext(errnum::Int) = errnum == 0 ? "" : Sys.iswindows() && haskey(ERRORTEXTS, errnum) ? ERRORTEXTS[errnum] : Libc.strerror(errnum)

# ----------------------------------------------------------------------------
# reading

"A source that gives whole records, whatever RS is."
abstract type RecordSource end

mutable struct Reader
    const name::String
    src::Any
    buf::Vector{UInt8}
    pos::Int                                # offset of the next byte; at least 1
    stop::Int                               # offset of the end of the data
    eof::Bool
    first::Bool                             # nothing has been read yet
    errnum::Int
    timeout::Any                            # function that gives the longest time to wait
    waiting::Union{Nothing,Task}            # still waits for data after that time
    owned::Bool                             # to be closed with the reader
    const records::Bool                     # the source gives whole records
    partial::Bool                           # the last line has no newline
    const text::Bool                        # the `\r` of `\r\n` is dropped, see `crlfmode`
    held::Bool                              # a `\r` at the end of what was read waits behind `stop` for what follows it
end
function Reader(name::String, src, owned::Bool = true; text::Bool = false)
    size = 65536
    if src isa IOStream
        len = try filesize(src) catch; 0 end
        0 < len < size && (size = Int(len) + 2)
    elseif !(src isa MemPipe)
        size = 4096
    end
    buf = Vector{UInt8}(undef, size)
    buf[1] = 0x0a
    records = src isa RecordSource
    return Reader(name, src, buf, 1, 1, false, true, 0, nothing, nothing, owned, records, false, text && !records, false)
end

"""
What the variable `AWKALINE_CRLF` of an environment asks of `awk`, `sed` and `grep`: 1 to drop the `\\r` of
`\\r\\n` from what they read, 2 to write `\\r\\n` for `\\n`, 3 for both, and 0, the usual, for neither. A value
that it cannot have gives -1.
"""
function crlfmode(env)
    text = get(env, "AWKALINE_CRLF", "")
    return isempty(text) ? 0 : text == "read" ? 1 : text == "write" ? 2 : text == "both" ? 3 : -1
end
const CRLFVALUES = "AWKALINE_CRLF can be `read', `write' or `both'"

"Whether `\\n` is to be written as `\\r\\n` there: not in a pipe between two commands, and not to the network."
crlfsink(dst) = !(dst isa Union{MemPipe,NullIO,ClosedIO,Connection,Mirror})

"Get more data; returns false when there is none."
function fillbuffer!(R::Reader)
    R.text || return fillraw!(R)
    R.eof && return false
    while true
        back = R.held ? 1 : 0                   # the `\r` that was kept back counts again
        R.held = false
        R.stop += back
        seen = R.stop - R.pos - back
        fillraw!(R) || return back > 0          # at the end it is a byte like any other
        dropreturns!(R, R.pos + seen)
        R.stop - R.pos > seen && return true
    end
end

"Take the `\\r` out of each `\\r\\n` from the offset `from` on. One at the very end is kept back until more is known."
function dropreturns!(R::Reader, from::Int)
    buf = R.buf
    stop = R.stop
    w = stop
    GC.@preserve buf begin
        p = pointer(buf)
        i = findbyte(p, stop, from, 0x0d)
        w = i                                   # where the next byte that stays goes
        while i < stop
            if i + 1 < stop && unsafe_load(p, i + 2) == 0x0a
                i += 1
            else
                unsafe_store!(p, 0x0d, w + 1)
                w += 1
                i += 1
            end
            j = findbyte(p, stop, i, 0x0d)
            j > i && w < i && copyto!(buf, w + 1, buf, i + 1, j - i)
            w += j - i
            i = j
        end
    end
    R.stop = w
    if w > from && buf[w] == 0x0d
        R.stop = w - 1
        R.held = true
    end
    return
end

"""
How many bytes before the position of `src` became the last `n` bytes of a reader that drops the `\\r` of
`\\r\\n`.
"""
function rawlength(src, n::Int)
    at = position(src)
    data = try
        seek(src, max(0, at - 2n))
        read(src, at - max(0, at - 2n))
    finally
        seek(src, at)
    end
    i = length(data)
    while n > 0 && i > 0
        i -= data[i] == 0x0a && i > 1 && data[i-1] == 0x0d ? 2 : 1
        n -= 1
    end
    return length(data) - i
end

function fillraw!(R::Reader)
    R.eof && return false
    left = R.stop - R.pos
    if R.pos > 1
        left > 0 && copyto!(R.buf, 2, R.buf, R.pos + 1, left)
        R.pos = 1
        R.stop = 1 + left
    end
    src = R.src
    k = 0
    try
        if src isa IOStream || src isa Base.Filesystem.File
            if length(R.buf) - R.stop < max(512, length(R.buf) ÷ 4)
                resize!(R.buf, max(4096, 2 * length(R.buf)))
            end
            room = length(R.buf) - R.stop
            dest = view(R.buf, R.stop+1:R.stop+room)
            k = src isa IOStream ? readbytes!(src, dest, room; all = false) : readbytes!(src, dest, room)
            R.stop += k
        else
            if !waitfordata(R)
                R.errnum = Int(Libc.ETIMEDOUT)
                R.eof = true
                return false
            end
            if !eof(src)
                data = readavailable(src)
                k = length(data)
                if R.stop + k > length(R.buf)
                    resize!(R.buf, max(R.stop + k, 2 * length(R.buf)))
                end
                copyto!(R.buf, R.stop + 1, data, 1, k)
                R.stop += k
            end
        end
    catch e
        e isa InterruptException && rethrow()
        (e isa SystemError || e isa Base.IOError || e isa EOFError || e isa ArgumentError) || rethrow()
        R.errnum = e isa EOFError ? 0 : errornumber(e)
        k = 0
    end
    k == 0 && (R.eof = true)
    return k > 0
end

"Wait until something can be read if there is a limit on the time; returns false when that is over."
function waitfordata(R::Reader)
    seconds = R.timeout ≡ nothing ? 0.0 : R.timeout()::Float64
    seconds == 0 && R.waiting ≡ nothing && return true
    src = R.src
    task = @something R.waiting @async(try eof(src) catch; end)
    R.waiting = task
    if seconds > 0
        ready = Channel{Bool}(2)
        timer = Timer(_ -> put!(ready, false), seconds)
        @async (wait(task); put!(ready, true))
        intime = take!(ready)
        close(timer)
        intime || return false
    else
        wait(task)
    end
    R.waiting = nothing
    return true
end

closereader!(R::Reader) = (R.eof = true; R.pos = R.stop = 1;
    if R.src isa Union{MemPipe,Connection}
        closeread!(R.src)
    elseif R.owned
        try close(R.src) catch end
    end; nothing)

@inline setrt!(I::Interp{N}, s::String) where {N} = (I.special[S_RT].val = input(N, s); nothing)

"""
Read a record according to `RS`; the terminator goes into `RT`. Returns `nothing` at
the end of the data.
"""
function readrecord!(I::Interp, R::Reader)
    R.records && return specialrecord!(I, R)
    mode = I.rsmode
    if mode == RS_CHAR
        from = R.pos
        while true
            buf = R.buf
            j = GC.@preserve buf findbyte(pointer(buf), R.stop, from, I.rsbyte)
            if j < R.stop
                s = takebytes(R, R.pos, j)
                R.pos = j + 1
                setrt!(I, I.rsbyte == 0x0a ? "\n" : String(UInt8[I.rsbyte]))
                return s
            end
            seen = R.stop - R.pos
            fillbuffer!(R) || break
            from = R.pos + seen
        end
        R.stop > R.pos || return nothing
        return lastrecord!(I, R)
    elseif mode == RS_PARAGRAPH
        return paragraph!(I, R)
    elseif mode == RS_CSV
        return csvrecord!(I, R)
    end
    return regexrecord!(I, R)
end

@inline takebytes(R::Reader, from::Int, to::Int) =
    (buf = R.buf; GC.@preserve buf unsafe_string(pointer(buf) + from, to - from))

"All that is left, as a record without terminator."
function lastrecord!(I::Interp, R::Reader)
    s = takebytes(R, R.pos, R.stop)
    R.pos = R.stop
    setrt!(I, "")
    return s
end

function paragraph!(I::Interp, R::Reader)
    while true                              # skip newlines
        while R.pos < R.stop && R.buf[R.pos+1] == 0x0a
            R.pos += 1
        end
        R.pos < R.stop && break
        fillbuffer!(R) || return nothing
    end
    from = R.pos
    while true
        buf = R.buf
        j = GC.@preserve buf findbyte(pointer(buf), R.stop, from, 0x0a)
        k = j
        while k < R.stop && buf[k+1] == 0x0a
            k += 1
        end
        if k == R.stop && !R.eof            # may go on
            seen = j - R.pos
            if fillbuffer!(R)
                from = R.pos + seen
                continue
            end
            j = R.pos + seen
            k = R.stop
        end
        if k - j == 1 && k < R.stop         # a newline within the record
            from = k
            continue
        end
        s = takebytes(R, R.pos, j)
        setrt!(I, takebytes(R, j, k))
        R.pos = k
        return s
    end
end

function csvrecord!(I::Interp, R::Reader)
    quoted = false
    from = R.pos
    returns = false
    while true
        buf = R.buf
        i = from
        while i < R.stop
            b = @inbounds buf[i+1]
            if b == UInt8('"')
                quoted = !quoted
            elseif b == 0x0a
                i > R.pos && buf[i] == 0x0d && (returns = true)
                quoted || break
            end
            i += 1
        end
        if i < R.stop
            s = takebytes(R, R.pos, i)
            R.pos = i + 1
            setrt!(I, "\n")
            return returns ? replace(s * "\n", "\r\n" => "\n") |> x -> slice(x, 0, ncodeunits(x) - 1) : s
        end
        seen = i - R.pos
        fillbuffer!(R) || break
        from = R.pos + seen
    end
    R.stop > R.pos || return nothing
    s = lastrecord!(I, R)
    return returns ? replace(s, "\r\n" => "\n") : s
end

function regexrecord!(I::Interp, R::Reader)
    slot = I.rsregex::RegexSlot
    re = getregex(I, slot)
    margin = any(b -> b ∈ b"+*?|{}", codeunits(slot.text)) ? ncodeunits(slot.text) : 0
    if R.pos == R.stop
        fillbuffer!(R) || return nothing
    end
    while true
        atstart = R.first
        R.first = false
        # one byte more in front keeps `^` from matching in the middle of the file
        d = atstart ? 0 : 1
        n = R.stop - R.pos + d
        buf = R.buf
        so = eo = -1
        GC.@preserve buf begin
            p = pointer(buf) + R.pos - d
            i = d
            while true
                so, eo = search(re, p, n, i)
                (so < 0 || eo > so) && break
                so ≥ n && (so = -1; break)
                i = so + charwidth(p, n, so, I.opts.bytemode)
            end
        end
        if so ≥ 0 && (R.eof || margin == 0 || n - eo ≥ margin)
            from = R.pos - d
            s = takebytes(R, R.pos, from + so)
            setrt!(I, takebytes(R, from + so, from + eo))
            R.pos = from + eo
            return s
        end
        if R.eof
            R.stop > R.pos || return nothing
            return lastrecord!(I, R)
        end
        want = 2 * (R.stop - R.pos)
        while fillbuffer!(R) && R.stop - R.pos < want && R.src isa IOStream
        end
        atstart && (R.first = false)
    end
end

"Take over a new value of `RS`."
function choosers!(I::Interp)
    v = I.special[S_RS].val
    text = tostr(I, v)
    if I.opts.csv
        I.rsmode = RS_CSV
    elseif isempty(text)
        I.rsmode = RS_PARAGRAPH
    elseif (ncodeunits(text) > 1 || v.tag == T_REGEX) && !I.opts.traditional
        I.rsregex = v.tag == T_REGEX ? v.obj::RegexSlot : regexslot(I, text)
        I.rsmode = RS_REGEX
    else
        I.rsbyte = codeunit(text, 1)
        I.rsmode = RS_CHAR
    end
    I.splitter.mode ∈ (FS_WIDTHS, FS_PATTERN) || choosefs!(I)
    return
end

# ----------------------------------------------------------------------------
# writing

mutable struct Writer
    const name::String
    dst::Any
    const buf::Vector{UInt8}
    const limit::Int                        # write when there is this much
    eachprint::Bool                         # write after every print statement
    const owned::Bool
    const reversed::Bool                    # turn every piece of output around
    crlf::Bool                              # write `\n` as `\r\n`, see `crlfmode`
end
const WRITESIZE = 65536
Writer(name::String, dst; limit::Int = WRITESIZE, eachprint::Bool = false, owned::Bool = true, reversed::Bool = false,
       crlf::Bool = false) = Writer(name, dst, sizehint!(UInt8[], 1024), limit, eachprint, owned, reversed, crlf)

"The bytes of `buf` with `\\r\\n` for each `\\n`."
function withreturns(buf::Vector{UInt8})
    n = length(buf)
    lines = count(==(0x0a), buf)
    lines == 0 && return buf
    out = Vector{UInt8}(undef, n + lines)
    w = 0
    @inbounds for b ∈ buf
        b == 0x0a && (out[w += 1] = 0x0d)
        out[w += 1] = b
    end
    return out
end

"Pass on what is in the buffer; throws an exception when that fails."
function flushwriter!(w::Writer, deep::Bool = true)
    if !isempty(w.buf)
        buf = w.crlf ? withreturns(w.buf) : w.buf
        n = length(buf)
        k = try
            GC.@preserve buf unsafe_write(w.dst, pointer(buf), UInt(n))
        catch
            empty!(w.buf)
            rethrow()
        end
        empty!(w.buf)
        w.dst isa IOStream && k ≠ n && throw(SystemError("write", Libc.errno()))
    end
    deep && w.dst isa IOStream && flush(w.dst)
    return
end

function closewriter!(w::Writer)
    try
        flushwriter!(w)
    finally
        w.owned && (w.dst isa Union{MemPipe,Connection} ? closewrite!(w.dst) : close(w.dst))
    end
    return
end

isterminal(io) = io isa Base.TTY || (io isa IOContext && isterminal(io.io))

"Flush standard output, before a message or a command."
function flushout(I::Interp)
    w = I.out
    w isa Writer || return
    try
        flushwriter!(w)
    catch e
        e isa InterruptException && rethrow()
        isbroken(e) && throw(BrokenPipe())
    end
    return
end

isbroken(e) = e isa BrokenPipe || (e isa Union{SystemError,Base.IOError} && errornumber(e) == Libc.EPIPE)

"Deal with an error in writing for `who` ( `print`, `printf` )."
@noinline function writeerror(I::Interp, w::Writer, who::String, e)
    e isa InterruptException && rethrow()
    (e isa SystemError || e isa Base.IOError || e isa BrokenPipe || e isa ArgumentError) || rethrow()
    errnum = errornumber(e)
    w ≡ I.out && isbroken(e) && throw(BrokenPipe())
    if isnonfatal(I, w.name) || (w ≡ I.out && isnonfatal(I, "-", "/dev/stdout"))
        seterrno!(I, errnum)
        return
    end
    name = w ≡ I.out ? "standard output" : w.name == "/dev/stderr" ? "standard error" : w.name
    fatal(I, "$who to \"$name\" failed: $(errortext(errnum))")
end

"Called after each print statement."
@inline function finishprint(I::Interp, w::Writer, who::String)
    (w.eachprint || length(w.buf) ≥ w.limit) && flushprint(I, w, who)
    return
end
@noinline function flushprint(I::Interp, w::Writer, who::String)
    try
        flushwriter!(w, w.eachprint)
    catch e
        writeerror(I, w, who, e)
    end
    return
end

function seterrno!(I::Interp{N}, errnum::Int, text::String = errortext(errnum)) where {N}
    I.opts.traditional && return
    I.special[S_ERRNO].val = string_(N, text)
    A = I.special[S_PROCINFO].val
    A.tag == T_ARRAY && setelement!(A.obj::AwkArray{N}, "errno", number(N, errnum))
    return
end

"Whether `PROCINFO[name, \"NONFATAL\"]` or `PROCINFO[\"NONFATAL\"]` exists."
function isnonfatal(I::Interp{N}, names::String...) where {N}
    A = I.special[S_PROCINFO].val
    A.tag == T_ARRAY || return false
    P = A.obj::AwkArray{N}
    getelement(P, "NONFATAL") ≡ nothing || return true
    return any(name -> getelement(P, string(name, I.subsep, "NONFATAL")) ≢ nothing, names)
end

# ----------------------------------------------------------------------------
# redirections

const O_FILE, O_APPEND, O_PIPE, O_TWOWAY, I_FILE, I_PIPE = 1, 2, 3, 4, 5, 6
const REDIRECTIONS = (">", ">>", "|", "|&", "<", "|")

mutable struct Stream
    const name::String
    const kind::Int
    out::Union{Nothing,Writer}
    in::Union{Nothing,Reader}
    job::Any                                # the command at the other end
    ended::Bool                             # end of the input was seen
    used::Bool
    const order::Int
end

mutable struct StreamTable
    const open::Dict{Tuple{Int,String},Stream}
    count::Int
end
StreamTable() = StreamTable(Dict{Tuple{Int,String},Stream}(), 0)

"A file to read from, or the number of the error."
function openinput(W::World, name::String)
    (name == "-" || name == "/dev/stdin" || name == "/dev/fd/0") && return W.stdin
    name == "/dev/tty" && W.terminal ≢ nothing && return W.terminal[1]
    path = inworld(W, name)
    try
        isdir(path) && return Int(Libc.EISDIR)
        return open(path, "r")
    catch e
        e isa InterruptException && rethrow()
        return errornumber(e)
    end
end

"A file to write to, or the number of the error."
function openoutput(W::World, name::String, append::Bool)
    (name == "-" || name == "/dev/stdout" || name == "/dev/fd/1") && return W.stdout
    (name == "/dev/stderr" || name == "/dev/fd/2") && return W.stderr
    name == "/dev/tty" && W.terminal ≢ nothing && return W.terminal[2]
    try
        W.umask ≥ 0 && createfile(inworld(W, name), 0o666 & ~W.umask)
        return open(inworld(W, name), append ? "a" : "w")
    catch e
        e isa InterruptException && rethrow()
        return errornumber(e)
    end
end

"Make an empty file with a certain mode, unless there is something with that name."
function createfile(path::String, mode::Int)
    ispath(path) && return
    F = Base.Filesystem
    close(F.open(path, F.JL_O_WRONLY | F.JL_O_CREAT, mode))
    filemode(path) & 0o777 == mode || chmod(path, mode)
    return
end

"""
Whether what the program opens now is read without the `\\r` of `\\r\\n`. `AWKALINE_CRLF` asks for it, and
`BINMODE` can take it back, for standard input only before the program begins.
"""
textin(I::Interp, src) = I.opts.crlf ≠ 0 && !(src isa Connection) &&
                         (src ≡ I.world.stdin ? I.opts.stdcrlf : I.opts.crlf & ~I.binmode) & 1 ≠ 0
"The same for what is written, with `\\r\\n` for `\\n`."
textout(I::Interp, dst) = I.opts.crlf ≠ 0 && (I.opts.crlf & ~I.binmode) & 2 ≠ 0 && crlfsink(dst)

"""
The stream for a redirection of `print` or `getline`, opened if need be. Returns
`nothing` when that fails and the program goes on.
"""
function redirect!(I::Interp, name::String, kind::Int; reads::Bool = kind ≥ I_FILE)
    I.opts.sandbox && fatal(I, "redirection not allowed in sandbox mode")
    isempty(name) && fatal(I, "expression for `$(REDIRECTIONS[kind])' redirection has null string value")
    key = (kind == O_APPEND ? O_FILE : kind, name)
    T = I.streams::StreamTable
    I.opts.lint && lintredirection(I, name, kind)
    S = get(T.open, key, nothing)
    S ≡ nothing || return S
    T.count += 1
    S = Stream(name, kind, nothing, nothing, nothing, false, false, T.count)
    if kind == O_FILE || kind == O_APPEND
        dst = @something connection(I, name, false, true) openoutput(I.world, name, kind == O_APPEND)
        if dst isa Int
            isnonfatal(I, name) || fatal(I, "cannot redirect to `$name': $(errortext(dst))")
            seterrno!(I, dst)
            return nothing
        end
        S.out = dst ≡ I.world.stdout ? I.out :
                dst ≡ I.world.stderr ? Writer("/dev/stderr", dst; limit = 0, owned = false, crlf = textout(I, dst)) :
                Writer(name, dst; eachprint = isterminal(dst), crlf = textout(I, dst))
        isreversing(I) && (S.out = reversedwriter(I, S.out))
    elseif kind == O_PIPE
        flushall(I)
        pipe = MemPipe()
        S.job = startcommand(I, name, pipe, I.world.stdout)
        S.out = Writer(name, pipe; eachprint = !hasprocinfo(I, name, "BUFFERPIPE"))
    elseif kind == I_FILE
        src = @something connection(I, name, true, false) openinput(I.world, name)
        special = I.extensions ≡ nothing ? nothing : specialreader(I, name, src)
        if src isa Int && special ≡ nothing
            seterrno!(I, src)
            return nothing
        end
        S.in = something(special, Reader(name, src, src ≢ I.world.stdin; text = textin(I, src)))
        S.in.timeout = () -> readtimeout(I, name)
        I.opts.lint && lintfile(I, src, name)
    elseif kind == I_PIPE
        flushall(I)
        pipe = MemPipe()
        S.job = startcommand(I, name, I.world.stdin, pipe)
        S.in = Reader(name, pipe; text = textin(I, pipe))
        S.in.timeout = () -> readtimeout(I, name)
    else
        if name == "/magic/mirror" && I.extensions ≢ nothing && (I.extensions::Extensions).mirror
            M = Mirror(UInt8[])
            S.out = Writer(name, M; eachprint = true, reversed = true)
            S.in = Reader(name, M)
            T.open[key] = S
            return S
        elseif startswith(name, "/inet")
            net = connection(I, name, true, true)
            if net isa Int
                seterrno!(I, net)
                reads || isnonfatal(I, name) || fatal(I, "cannot open two way pipe `$name' for input/output: $(errortext(net))")
                return nothing
            elseif net ≢ nothing
                S.out = Writer(name, net; eachprint = true)
                S.in = Reader(name, net)
                S.in.timeout = () -> readtimeout(I, name)
                T.open[key] = S
                return S
            end
        end
        flushall(I)
        to, from = MemPipe(), MemPipe()
        S.job = startcommand(I, name, to, from; terminal = hasprocinfo(I, name, "pty") ? (to, from) : nothing)
        S.out = Writer(name, to; eachprint = true)
        S.in = Reader(name, from; text = textin(I, from))
        S.in.timeout = () -> readtimeout(I, name)
    end
    T.open[key] = S
    return S
end
"An empty file may be a mistake."
lintfile(I::Interp, src, name::String) =
    src isa IOStream && isfile(src) && filesize(src) == 0 && lint(I, "data file `$name' is empty")

function hasprocinfo(I::Interp{N}, name::String, what::String) where {N}
    A = I.special[S_PROCINFO].val
    A.tag == T_ARRAY || return false
    P = A.obj::AwkArray{N}
    return getelement(P, string(name, I.subsep, what)) ≢ nothing || getelement(P, what) ≢ nothing
end

"Seconds that a read may take, 0 for any time."
function readtimeout(I::Interp{N}, name::String) where {N}
    ms = 0.0
    A = I.special[S_PROCINFO].val
    if A.tag == T_ARRAY
        P = A.obj::AwkArray{N}
        v = getelement(P, string(name, I.subsep, "READ_TIMEOUT"))
        v ≡ nothing && (v = getelement(P, "READ_TIMEOUT"))
        v ≡ nothing || (ms = Float64(tonum(I, v)))
    end
    if ms == 0
        text = get(I.world.env, "GAWK_READ_TIMEOUT", "")
        isempty(text) || (ms = parsenum(String(text))[1])
    end
    return max(ms, 0.0) / 1000
end

"Flush all files and pipes that are open for output."
function flushall(I::Interp)
    status = 0
    w = I.out::Writer
    try
        flushwriter!(w)
    catch e
        e isa InterruptException && rethrow()
        isbroken(e) && throw(BrokenPipe())
        seterrno!(I, errornumber(e))
        status = -1
    end
    for S ∈ values((I.streams::StreamTable).open)
        o = S.out
        (o ≡ nothing || o ≡ w) && continue
        try
            flushwriter!(o)
        catch e
            e isa InterruptException && rethrow()
            n = errornumber(e)
            seterrno!(I, n)
            what = S.kind == O_PIPE ? "pipe flush of" : S.kind == O_TWOWAY ? "co-process flush of pipe to" : "file flush of"
            text = "$what `$(S.name)' failed: $(errortext(n))"
            isnonfatal(I, S.name) ? warn(I, text) : fatal(I, text)
            status = -1
        end
    end
    return status
end

const CLOSE_BOTH, CLOSE_TO, CLOSE_FROM = 0, 1, 2

"The open stream with that name, the one opened last if there are several."
function findstream(I::Interp, name::String)
    found = nothing
    open = (I.streams::StreamTable).open
    for kind ∈ (O_FILE, O_PIPE, O_TWOWAY, I_FILE, I_PIPE)
        S = get(open, (kind, name), nothing)
        S ≡ nothing && continue
        (found ≡ nothing || S.order > found.order) && (found = S)
    end
    return found
end

"Close a stream; returns the exit status of a command, or 0."
function closestream!(I::Interp, S::Stream, how::Int = CLOSE_BOTH)
    status = 0
    w = S.out
    if w ≢ nothing && how ≠ CLOSE_FROM
        if w ≡ I.out || w.name == "/dev/stderr"
            try flushwriter!(w) catch e; writeerror(I, w, "flush", e) end
        else
            try
                closewriter!(w)
            catch e
                e isa InterruptException && rethrow()
                n = errornumber(e)
                if S.kind ∉ (O_PIPE, O_TWOWAY)
                    isnonfatal(I, S.name) || fatal(I, "flush to \"$(S.name)\" failed: $(errortext(n))")
                    seterrno!(I, n)
                    status = -1
                end
            end
        end
        S.out = nothing
    end
    if S.in ≢ nothing && how ≠ CLOSE_TO
        closereader!(S.in)
        S.in = nothing
    end
    if S.out ≡ nothing && S.in ≡ nothing
        if S.job ≢ nothing
            status = waitcommand(S.job)
            S.job = nothing
        end
        if status ≠ 0 && I.opts.lint
            what = S.kind == O_TWOWAY ? "two-way pipe" : S.kind ∈ (O_PIPE, I_PIPE) ? "pipe" : "file"
            lint(I, "failure status ($status) on $what close of `$(S.name)': Success")
        end
        delete!((I.streams::StreamTable).open, (S.kind == O_APPEND ? O_FILE : S.kind, S.name))
    end
    return status
end

"Close everything at the end of the program."
function closeall!(I::Interp)
    open = (I.streams::StreamTable).open
    for S ∈ sort!(collect(values(open)); by = S -> -S.order)
        closestream!(I, S)
        what = S.kind ∈ (O_PIPE, I_PIPE) ? "pipe" : S.kind ≠ O_TWOWAY ? "file" : S.job ≡ nothing && startswith(S.name, "/inet") ? "socket" : "co-process"
        I.opts.lint && warn(I, "no explicit close of $what `$(S.name)' provided")
    end
    return
end

# ----------------------------------------------------------------------------
# the data files

"""
Open the next file named on the command line, after carrying out the assignments that
precede it. Returns false when there are no more.
"""
function openmain!(I::Interp{N}) where {N}
    argv = I.special[S_ARGV].val
    while true
        argc = toint(I, tonum(I, I.special[S_ARGC].val))
        I.argi < argc || break
        i = I.argi
        I.argi += 1
        v = argv.tag == T_ARRAY ? getelement(argv.obj::AwkArray{N}, intstring(i)) : nothing
        v ≡ nothing && continue
        arg = tostr(I, v)
        isempty(arg) && continue
        I.opts.traditional || (I.special[S_ARGIND].val = number(N, i))
        !I.opts.noassign && assignment!(I, arg, false) && continue
        I.noargs = false
        I.special[S_FILENAME].val = v
        resetfnr!(I)
        startfile!(I, arg)
        return true
    end
    I.noargs || return false
    I.noargs = false
    seterrno!(I, 0)
    I.special[S_FILENAME].val = input(N, "-")
    I.input = Reader("-", I.world.stdin, false; text = textin(I, I.world.stdin))
    I.input.timeout = () -> readtimeout(I, "-")
    return true
end

function startfile!(I::Interp, name::String)
    src = @something connection(I, name, true, false) openinput(I.world, name)
    special = I.extensions ≡ nothing ? nothing : specialreader(I, name, src)
    if special ≢ nothing
        seterrno!(I, src isa Int ? src : 0)     # `BEGINFILE` rules see the error for a directory
        I.input = special
        return
    end
    if src isa Int
        R = Reader(name, NullIO())
        R.errnum = src
    else
        R = Reader(name, src, src ≢ I.world.stdin; text = textin(I, src))
        R.timeout = () -> readtimeout(I, name)
        I.opts.lint && lintfile(I, src, name)
    end
    seterrno!(I, R.errnum)
    I.input = R
    return
end

"""
After the `BEGINFILE` rules: a file that could not be opened ends the program, unless
it is a directory, which is skipped.
"""
function checkmain!(I::Interp)
    R = I.input
    R isa Reader && R.src isa NullIO && R.errnum ≠ 0 || return
    I.input = nothing
    seterrno!(I, 0)
    if R.errnum == Libc.EISDIR && !I.opts.traditional
        warn(I, "command line argument `$(R.name)' is a directory: skipped")
        return
    end
    fatal(I, "cannot open file `$(R.name)' for reading: $(errortext(R.errnum))")
end

"The next record of the main input, or `nothing` at its end."
function nextmain!(I::Interp)
    while true
        if I.input ≡ nothing
            openmain!(I) || return nothing
            isempty(I.beginfiles) || runfilerules!(I, true)
            checkmain!(I)
            continue
        end
        R = I.input::Reader
        s = readrecord!(I, R)
        if s ≢ nothing
            I.nr += 1
            I.fnr += 1
            return s
        end
        if R.errnum ≠ 0
            seterrno!(I, R.errnum)
            isempty(I.endfiles) && fatal(I, "error reading input file `$(R.name)': $(errortext(R.errnum))")
        end
        endfile!(I)
    end
end

"Close the current data file and run the `ENDFILE` rules."
function endfile!(I::Interp)
    R = I.input
    R ≡ nothing && return
    closereader!(R::Reader)
    I.input = nothing
    isempty(I.endfiles) || runfilerules!(I, false)
    return
end
