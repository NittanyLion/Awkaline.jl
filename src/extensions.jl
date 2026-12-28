# The libraries that gawk loads with `@load` or option `-l`, written in Julia.
#
# `fork` is missing, as nothing here starts a process, and so are libraries of others:
# they are compiled C code.

"A function of a library; `call` gets the program and the values of the arguments."
struct ExtFunction
    name::String
    least::Int                              # number of arguments
    most::Int
    call::Function
end

struct Library
    version::String
    functions::Vector{ExtFunction}
    start::Function                         # called before the program runs
end

const LIBRARIES = Dict{String,Library}()

"The libraries of a program, and what they need to remember."
mutable struct Extensions
    const functions::Dict{String,ExtFunction}
    const names::Vector{String}
    directories::Bool                       # directories can be read
    override::String                        # such a record whose fields do not depend on FS
    wholefiles::Bool
    reversing::Bool
    mirror::Bool
    edited::String                          # temporary file that gets the output
    saved::Any                              # standard output, and its writer, until then
    const leftover::Vector{Any}             # files to be closed at the end
end
Extensions() = Extensions(Dict{String,ExtFunction}(), String[], false, "", false, false, false, "", nothing, [])

"The name of the library in a file name, or `nothing` if there is no such library."
function libraryname(name::String)
    name = String(chopsuffix(basename(name), ".so"))
    return haskey(LIBRARIES, name) ? name : nothing
end
extensionfunctions(lib::String) = [f.name for f ∈ LIBRARIES[lib].functions]

function loadextensions!(I::Interp)
    isempty(I.prog.loads) && return
    X = I.extensions = Extensions()
    for name ∈ I.prog.loads
        lib = LIBRARIES[libraryname(name)::String]
        for f ∈ lib.functions
            haskey(X.functions, f.name) || push!(X.names, f.name)
            X.functions[f.name] = f
        end
        lib.start(I, X)
    end
    return
end

isextension(I::Interp, name::String) = (X = I.extensions; X isa Extensions && haskey(X.functions, name))
extensionnames(I::Interp) = (X = I.extensions; X isa Extensions ? X.names : String[])

"Call a function of a library; returns `nothing` when there is none with that name."
@noinline function callextension(I::Interp{N}, name::String, o::Op{N}) where {N}
    X = I.extensions
    X isa Extensions || return nothing
    f = get(X.functions, name, nothing)
    f ≡ nothing && return nothing
    args = Value{N}[evargument(I, x) for x ∈ o.args]
    I.line = o.line
    n = length(args)
    n < f.least && fatal(I, "$name: called with $n arguments, expecting at least $(f.least)")
    n > f.most && I.opts.lint && lint(I, "$name: called with $n arguments, expecting no more than $(f.most)")
    return Base.invokelatest(f.call, I, args)::Value{N}
end

"Give a global variable a value, whether the program mentions it or not."
function setglobal!(I::Interp{N}, name::String, v::Value{N}) where {N}
    c = get!(I.globals, name) do
        push!(I.names, name)
        Cell{N}(name)
    end
    c.val = v
    return
end
variable(I::Interp, name::String) = (c = get(I.globals, name, nothing); c ≡ nothing ? nothing : c.val)

# arguments: `nothing` when they are of the wrong kind
referred(v::Value) = v.tag == T_REF ? resolve(v) : v

function scalarargument(I::Interp{N}, v::Value{N}) where {N}
    r = referred(v)
    r.tag == T_ARRAY && return nothing
    if r.tag == T_NEW
        v.tag == T_REF && setreferred!(v, uninit(N))
        return uninit(N)
    end
    return r
end
textargument(I::Interp, v::Value) = (r = scalarargument(I, v); r ≡ nothing ? nothing : tostr(I, r))
numberargument(I::Interp, v::Value) = (r = scalarargument(I, v); r ≡ nothing ? nothing : tonum(I, r))

"An array, which a variable without a value becomes."
function tableargument(I::Interp{N}, v::Value{N}) where {N}
    r = referred(v)
    r.tag == T_ARRAY && return r.obj::AwkArray{N}
    v.tag == T_REF && r.tag == T_NEW || return nothing
    c = Cell{N}("")
    c.val = v
    return makearray!(I, c, true, Op{N}(OP_LVAR, I.line))
end

num(I::Interp{N}, x::Integer) where {N} = number(N, mknum(N, x))
num(I::Interp{N}, x::Real) where {N} = number(N, mknum(N, Float64(x)))

"Report wrong arguments of a library function."
failed(I::Interp, text::String, errnum::Int = 0) = (warn(I, text); errnum == 0 || seterrno!(I, errnum); num(I, -1))

"Clear an array and check that it is an ordinary one."
function fresh!(I::Interp, A::AwkArray, who::String)
    A.special ∈ (S_SYMTAB, S_FUNCTAB) && fatal(I, "$who: cannot use $(A.name) as an argument")
    return empty!(A)
end

nostart(I, X) = nothing

"What is known of a file, or `nothing` and the number of the error."
function filestatus(path::String, follow::Bool)
    st = try
        follow ? Base.stat(path) : Base.lstat(path)
    catch e
        e isa InterruptException && rethrow()
        return (nothing, errornumber(e))
    end
    ispath(st) && return (st, 0)
    if hasfield(typeof(st), :ioerrno)
        code = Int(getfield(st, :ioerrno))
        code ≠ 0 && return (nothing, abs(code))
    end
    parent = dirname(rstrip(path, '/'))
    return (nothing, Int(!isempty(parent) && ispath(parent) && !isdir(parent) ? Libc.ENOTDIR : Libc.ENOENT))
end

# ----------------------------------------------------------------------------
# filefuncs: `chdir`, `stat`, `statvfs` and `fts`

function filetype(st)
    return isfile(st) ? "file" : isdir(st) ? "directory" : islink(st) ? "symlink" : ischardev(st) ? "chardev" :
           isblockdev(st) ? "blockdev" : isfifo(st) ? "fifo" : issocket(st) ? "socket" : "unknown"
end

"""
Put what is known of a file into an array. The time of the last access is not among it,
since Julia does not tell.
"""
function describefile!(I::Interp{N}, A::AwkArray{N}, name::String, path::String, st) where {N}
    set(key, x::Union{Integer,Float64}) = setelement!(A, key, num(I, x))
    set(key, x::String) = setelement!(A, key, string_(N, x))
    set("name", name)
    set("dev", st.device)
    set("ino", st.inode)
    set("mode", st.mode)
    set("nlink", st.nlink)
    set("uid", st.uid)
    set("gid", st.gid)
    set("size", st.size)
    set("blocks", st.blocks)
    set("mtime", floor(Int, st.mtime))
    set("ctime", floor(Int, st.ctime))
    if isblockdev(st) || ischardev(st)
        set("rdev", st.rdev)
        set("major", ((st.rdev >> 8) & 0xfff) | ((st.rdev >> 32) & ~UInt(0xfff)))
        set("minor", (st.rdev & 0xff) | ((st.rdev >> 12) & ~UInt(0xff)))
    end
    set("blksize", st.blksize)
    set("devbsize", 512)
    set("pmode", modetext(st))
    if islink(st)
        try
            set("linkval", readlink(path))
        catch e
            e isa InterruptException && rethrow()
            warn(I, "stat: unable to read symbolic link `$path'")
        end
    end
    set("type", filetype(st))
    return
end

function extchdir(I::Interp, args)
    dir = textargument(I, args[1])
    dir ≡ nothing && return num(I, -1)
    path = isempty(dir) ? "" : inworld(I.world, dir)
    st, errnum = isempty(path) ? (nothing, Int(Libc.ENOENT)) : filestatus(joinpath(path, "."), true)
    if st ≡ nothing
        seterrno!(I, errnum)
        return num(I, -1)
    end
    I.world.dir = realpath(path)
    return num(I, 0)
end

function extstat(I::Interp, args)
    name = textargument(I, args[1])
    name ≡ nothing && return failed(I, "stat: first argument is not a string")
    A = tableargument(I, args[2])
    A ≡ nothing && return failed(I, "stat: second argument is not an array")
    fresh!(I, A, "stat")
    path = inworld(I.world, name)
    st, errnum = filestatus(path, length(args) > 2)
    if st ≡ nothing
        seterrno!(I, errnum)
        return num(I, -1)
    end
    describefile!(I, A, name, path, st)
    return num(I, 0)
end

"The size of a file system; its number and its flags remain unknown."
function extstatvfs(I::Interp, args)
    name = textargument(I, args[1])
    A = name ≡ nothing ? nothing : tableargument(I, args[2])
    A ≡ nothing && return failed(I, "stat: bad parameters")
    fresh!(I, A, "statvfs")
    path = inworld(I.world, name)
    st, errnum = filestatus(path, true)
    d = try
        st ≡ nothing ? nothing : diskstat(path)
    catch e
        e isa InterruptException && rethrow()
        errnum = errornumber(e)
        nothing
    end
    if d ≡ nothing
        seterrno!(I, errnum)
        return num(I, -1)
    end
    for (key, x) ∈ (("bsize", d.bsize), ("frsize", d.bsize), ("blocks", d.blocks), ("bfree", d.bfree), ("bavail", d.bavail),
                    ("files", d.files), ("ffree", d.ffree), ("favail", d.ffree), ("namemax", 255))
        setelement!(A, key, num(I, x))
    end
    return num(I, 0)
end

const FTS_COMFOLLOW, FTS_LOGICAL, FTS_NOCHDIR, FTS_PHYSICAL, FTS_SEEDOT, FTS_XDEV, FTS_SKIP = 1, 2, 4, 16, 32, 64, 512

"Walk through file trees and describe them in arrays of arrays."
function extfts(I::Interp{N}, args) where {N}
    invalid = Int(Libc.EINVAL)
    P = tableargument(I, args[1])
    P ≡ nothing && return failed(I, "fts: first argument is not an array", invalid)
    x = numberargument(I, args[2])
    x ≡ nothing && return failed(I, "fts: second argument is not a number", invalid)
    A = tableargument(I, args[3])
    A ≡ nothing && return failed(I, "fts: third argument is not an array", invalid)
    flags = toint(I, x)
    if count(f -> flags & f ≠ 0, (FTS_PHYSICAL, FTS_LOGICAL)) ≠ 1
        seterrno!(I, invalid)
        return num(I, -1)
    end
    roots = String[]
    for k ∈ indices(P)
        v = getelement(P, tostr(I, k))
        v.tag == T_ARRAY || push!(roots, tostr(I, v))
    end
    fresh!(I, A, "fts")
    for root ∈ roots
        j = findlast('/', root)
        name = j ≡ nothing || root == "/" ? root : root[j+1:end]
        walktree!(I, A, root, name, flags, Tuple{UInt,UInt}[])
    end
    return num(I, 0)
end

function walktree!(I::Interp{N}, A::AwkArray{N}, path::String, name::String, flags::Int, above::Vector{Tuple{UInt,UInt}}) where {N}
    root = isempty(above)
    full = inworld(I.world, path)
    follow = flags & FTS_LOGICAL ≠ 0 || (root && flags & FTS_COMFOLLOW ≠ 0)
    st, errnum = filestatus(full, follow)
    st ≡ nothing && follow && (st = filestatus(full, false)[1])
    st ≡ nothing && return describeentry!(I, A, name, path, full, nothing, errnum)
    isdir(st) || return describeentry!(I, A, name, path, full, st, 0)
    id = (UInt(st.device), UInt(st.inode))
    id ∈ above && return describeentry!(I, A, name, path, full, nothing, 0)
    D = subarray!(A, name)
    if !(flags & FTS_SKIP ≠ 0 && root) && !(flags & FTS_XDEV ≠ 0 && !root && id[1] ≠ above[1][1])
        names = try
            readdir(full)
        catch e
            e isa InterruptException && rethrow()
            return describeentry!(I, D, name, path, full, nothing, errornumber(e))
        end
        base = endswith(path, '/') ? path : path * "/"
        flags & FTS_SEEDOT ≠ 0 && pushfirst!(names, "..")
        push!(above, id)
        for s ∈ names
            if s == ".."
                describeentry!(I, D, s, base * s, joinpath(full, s), filestatus(joinpath(full, s), false)...)
            else
                walktree!(I, D, base * s, s, flags, above)
            end
        end
        pop!(above)
    end
    return describeentry!(I, D, ".", path, full, st, 0; name)
end

function describeentry!(I::Interp{N}, A::AwkArray{N}, key::String, path::String, full::String, st, errnum::Int; name::String = key) where {N}
    E = subarray!(A, key)
    setelement!(E, "path", string_(N, path))
    if st ≡ nothing
        setelement!(E, "error", string_(N, Libc.strerror(errnum)))
    else
        describefile!(I, subarray!(E, "stat"), name, full, st)
    end
    return
end

"Make an element that is an empty array."
function subarray!(A::AwkArray{N}, key::String) where {N}
    B = AwkArray{N}(key)
    B.parent = A
    setelement!(A, key, Value{N}(T_ARRAY, numzero(N), B))
    return B
end

function startfilefuncs(I, X)
    for (name, x) ∈ (("FTS_COMFOLLOW", FTS_COMFOLLOW), ("FTS_LOGICAL", FTS_LOGICAL), ("FTS_NOCHDIR", FTS_NOCHDIR),
                     ("FTS_PHYSICAL", FTS_PHYSICAL), ("FTS_SEEDOT", FTS_SEEDOT), ("FTS_XDEV", FTS_XDEV), ("FTS_SKIP", FTS_SKIP))
        setglobal!(I, name, num(I, x))
    end
end

LIBRARIES["filefuncs"] = Library("filefuncs extension: version 1.0", [ExtFunction("chdir", 1, 1, extchdir),
    ExtFunction("stat", 2, 3, extstat), ExtFunction("fts", 3, 3, extfts), ExtFunction("statvfs", 2, 2, extstatvfs)], startfilefuncs)

# ----------------------------------------------------------------------------
# fnmatch

const FNM_PATHNAME, FNM_NOESCAPE, FNM_PERIOD, FNM_LEADING_DIR, FNM_CASEFOLD = 1, 2, 4, 8, 16

function characters(s::String)
    out = UInt32[]
    n = ncodeunits(s)
    i = 0
    GC.@preserve s while i < n
        c, w = decodechar(pointer(s), n, i)
        push!(out, c)
        i += w
    end
    return out
end

"Whether the rest of the pattern matches the rest of the file name."
function wildmatch(p::Vector{UInt32}, i::Int, s::Vector{UInt32}, j::Int, flags::Int)::Bool
    has(flag) = flags & flag ≠ 0
    fold(c) = has(FNM_CASEFOLD) ? lowercode(c) : c
    np, ns = length(p), length(s)
    while i ≤ np
        c = p[i]
        dot = has(FNM_PERIOD) && j ≤ ns && s[j] == UInt32('.') && (j == 1 || (has(FNM_PATHNAME) && s[j-1] == UInt32('/')))
        slash = has(FNM_PATHNAME) && j ≤ ns && s[j] == UInt32('/')
        if c == UInt32('?')
            j ≤ ns && !dot && !slash || return false
            i += 1; j += 1
            continue
        elseif c == UInt32('*')
            dot && return false
            while i ≤ np && p[i] == UInt32('*')
                i += 1
            end
            for k ∈ j:ns+1
                wildmatch(p, i, s, k, flags) && return true
                k ≤ ns && has(FNM_PATHNAME) && s[k] == UInt32('/') && break
            end
            return false
        elseif c == UInt32('[')
            next, hit = j ≤ ns ? wildset(p, i, s[j], flags) : (0, false)
            if next > 0
                hit && !dot && !slash || return false
                i = next; j += 1
                continue
            end
        elseif c == UInt32('\\') && !has(FNM_NOESCAPE)
            i += 1
            i ≤ np || return false
            c = p[i]
        end
        j ≤ ns && fold(s[j]) == fold(c) || return false
        i += 1; j += 1
    end
    return j == ns + 1 || (has(FNM_LEADING_DIR) && s[j] == UInt32('/'))
end

"Where a set in brackets ends, 0 if it does not, and whether the character is in it."
function wildset(p::Vector{UInt32}, i::Int, x::UInt32, flags::Int)
    fold(c) = flags & FNM_CASEFOLD ≠ 0 ? lowercode(c) : c
    np = length(p)
    k = i + 1
    negate = k ≤ np && p[k] ∈ (UInt32('!'), UInt32('^'))
    negate && (k += 1)
    from = k
    hit = false
    function member()                       # a character, possibly quoted or as `[.x.]`
        c = p[k]
        if c == UInt32('\\') && flags & FNM_NOESCAPE == 0 && k < np
            c = p[k+1]
            k += 2
        elseif c == UInt32('[') && k + 4 ≤ np && p[k+1] ∈ (UInt32('.'), UInt32('=')) && p[k+3] == p[k+1] && p[k+4] == UInt32(']')
            c = p[k+2]
            k += 5
        else
            k += 1
        end
        return c
    end
    while true
        k ≤ np || return (0, false)
        p[k] == UInt32(']') && k > from && return (k + 1, hit ≠ negate)
        if p[k] == UInt32('[') && k < np && p[k+1] == UInt32(':')
            z = findnext(==(UInt32(':')), p, k + 2)
            if z ≢ nothing && z < np && p[z+1] == UInt32(']')
                name = String(UInt8[c % UInt8 for c ∈ p[k+2:z-1]])
                flags & FNM_CASEFOLD ≠ 0 && name ∈ ("upper", "lower") && (name = "alpha")
                charclass(x) & classbit(name) ≠ 0 && (hit = true)
                k = z + 2
                continue
            end
        end
        lo = member()
        hi = lo
        if k < np && p[k] == UInt32('-') && p[k+1] ≠ UInt32(']')
            k += 1
            hi = member()
        end
        (lo ≤ x ≤ hi || fold(lo) ≤ fold(x) ≤ fold(hi)) && (hit = true)
    end
end

function extfnmatch(I::Interp, args)
    p = textargument(I, args[1])
    p ≡ nothing && return failed(I, "fnmatch: could not get first argument")
    s = textargument(I, args[2])
    s ≡ nothing && return failed(I, "fnmatch: could not get second argument")
    x = numberargument(I, args[3])
    x ≡ nothing && return failed(I, "fnmatch: could not get third argument")
    return num(I, wildmatch(characters(p), 1, characters(s), 1, toint(I, x)) ? 0 : 1)
end

function startfnmatch(I::Interp{N}, X) where {N}
    setglobal!(I, "FNM_NOMATCH", num(I, 1))
    A = AwkArray{N}("FNM")
    for (key, x) ∈ (("CASEFOLD", FNM_CASEFOLD), ("FILE_NAME", FNM_PATHNAME), ("LEADING_DIR", FNM_LEADING_DIR),
                    ("NOESCAPE", FNM_NOESCAPE), ("PATHNAME", FNM_PATHNAME), ("PERIOD", FNM_PERIOD))
        setelement!(A, key, num(I, x))
    end
    setglobal!(I, "FNM", Value{N}(T_ARRAY, numzero(N), A))
end

LIBRARIES["fnmatch"] = Library("fnmatch extension: version 1.0", [ExtFunction("fnmatch", 3, 3, extfnmatch)], startfnmatch)

# ----------------------------------------------------------------------------
# ordchr, time, intdiv

function extord(I::Interp, args)
    s = textargument(I, args[1])
    if s ≡ nothing
        I.opts.lint && lint(I, "ord: first argument is not a string")
        return num(I, -1)
    end
    return num(I, isempty(s) ? 0 : Int(codeunit(s, 1)))
end

function extchr(I::Interp{N}, args) where {N}
    x = numberargument(I, args[1])
    x ≡ nothing && I.opts.lint && lint(I, "chr: first argument is not a number")
    return string_(N, String(UInt8[x ≡ nothing ? 0x00 : toint(I, x) % UInt8]))
end

LIBRARIES["ordchr"] = Library("ordchr extension: version 1.0", [ExtFunction("ord", 1, 1, extord), ExtFunction("chr", 1, 1, extchr)], nostart)

function extsleep(I::Interp, args)
    x = numberargument(I, args[1])
    text = x ≡ nothing ? "sleep: missing required numeric argument" : x < 0 ? "sleep: argument is negative" : ""
    if !isempty(text)
        seterrno!(I, 0, text)
        return num(I, -1)
    end
    flushout(I)
    sleep(Float64(x))
    return num(I, 0)
end

"The time that a text gives according to a format, in seconds since 1970."
function extstrptime(I::Interp, args)
    for (j, v) ∈ enumerate(args[1:2])
        scalarargument(I, v) ≡ nothing || continue
        printerr(I.world, "do_strptime: argument $j is not a string\n")
        seterrno!(I, Int(Libc.EINVAL))
        return num(I, 0)
    end
    text, format = textargument(I, args[1]), textargument(I, args[2])
    t = try
        tm = Libc.strptime(format, text)
        localseconds(clock(I), tm.year + 1900, Int(tm.month), Int(tm.mday), Int(tm.hour), Int(tm.min), Int(tm.sec), -1)
    catch e
        e isa InterruptException && rethrow()
        -1
    end
    return num(I, t)
end

LIBRARIES["time"] = Library("time extension: version 1.2", [ExtFunction("gettimeofday", 0, 0, (I, args) -> num(I, time())),
    ExtFunction("sleep", 1, 1, extsleep), ExtFunction("strptime", 2, 2, extstrptime)], nostart)

"Quotient and remainder of a division of whole numbers."
function extintdiv(I::Interp{N}, args) where {N}
    a = numberargument(I, args[1])
    a ≡ nothing && return failed(I, "intdiv: first argument must be numeric")
    b = numberargument(I, args[2])
    b ≡ nothing && return failed(I, "intdiv: second argument must be numeric")
    A = tableargument(I, args[3])
    A ≡ nothing && return failed(I, "intdiv: third argument must be an array")
    fresh!(I, A, "intdiv")
    if N ≡ Big && isfinite(a) && isfinite(b)
        x, y = BigInt(trunc(a)), BigInt(trunc(b))
        iszero(y) && return failed(I, "intdiv: division by zero attempted")
        q, r = divrem(x, y)
    else
        x, y = trunc(Float64(a)), trunc(Float64(b))
        y == 0 && return failed(I, "intdiv: division by zero attempted")
        q, r = trunc(x / y), rem(x, y)
    end
    setelement!(A, "quotient", num(I, q))
    setelement!(A, "remainder", num(I, r))
    return num(I, 0)
end

LIBRARIES["intdiv"] = Library("intdiv extension: version 1.0", [ExtFunction("intdiv", 3, 3, extintdiv)], nostart)

# ----------------------------------------------------------------------------
# readfile and readdir

"The entries of a directory."
mutable struct DirectoryRecords <: RecordSource
    const items::Vector{String}
    next::Int
    const override::Bool
end

"A file that is one record."
mutable struct WholeFile <: RecordSource
    const src::Any
    done::Bool
end

Base.close(::DirectoryRecords) = nothing
Base.close(F::WholeFile) = F.src isa IOStream ? close(F.src) : nothing

"A special reader for a file or directory that is about to be read, or `nothing`."
function specialreader(I::Interp{N}, name::String, src) where {N}
    X = I.extensions::Extensions
    if src isa Int
        src == Libc.EISDIR && X.directories || return nothing
        path = inworld(I.world, name)
        names = try
            readdir(path)
        catch e
            e isa InterruptException && rethrow()
            return nothing
        end
        items = String[]
        for s ∈ [".."; "."; names]
            st, _ = filestatus(joinpath(path, s), false)
            letter = st ≡ nothing ? 'u' : isfile(st) ? 'f' : isdir(st) ? 'd' : islink(st) ? 'l' : isfifo(st) ? 'p' :
                     issocket(st) ? 's' : ischardev(st) ? 'c' : isblockdev(st) ? 'b' : 'u'
            push!(items, string(st ≡ nothing ? 0 : Int(st.inode), "/", s, "/", letter))
        end
        return Reader(name, DirectoryRecords(items, 1, hasprocinfo(I, "readdir_override")))
    end
    X.wholefiles && hasprocinfo(I, "readfile") && return Reader(name, WholeFile(src, false), src ≢ I.world.stdin)
    return nothing
end

"The next record of such a source."
function specialrecord!(I::Interp, R::Reader)
    F = R.src
    if F isa DirectoryRecords
        F.next > length(F.items) && return nothing
        s = F.items[F.next]
        F.next += 1
        F.override && ((I.extensions::Extensions).override = s)
    elseif F isa WholeFile
        F.done && return nothing
        F.done = true
        s = readall(F.src)
    else
        data = (F::Mirror).data
        F.data = UInt8[]
        if !isempty(data) && data[end] == 0x0a
            pop!(data)
            setrt!(I, "\n")
            return String(data)
        end
        s = String(data)
    end
    setrt!(I, "")
    return s
end

"Whether `PROCINFO` has an element with that name."
hasprocinfo(I::Interp{N}, what::String) where {N} =
    (A = I.special[S_PROCINFO].val; A.tag == T_ARRAY && getelement(A.obj::AwkArray{N}, what) ≢ nothing)

"The contents of a file."
function extreadfile(I::Interp{N}, args) where {N}
    name = textargument(I, args[1])
    if name ≡ nothing
        I.opts.lint && lint(I, "readfile: called with wrong kind of argument")
        return string_(N, "")
    end
    path = inworld(I.world, name)
    try
        isdir(path) && throw(SystemError("read", Libc.EINVAL))
        return string_(N, read(path, String))
    catch e
        e isa InterruptException && rethrow()
        seterrno!(I, errornumber(e))
    end
    return string_(N, "")
end

LIBRARIES["readfile"] = Library("readfile extension: version 2.0", [ExtFunction("readfile", 1, 1, extreadfile)],
    (I, X) -> (X.wholefiles = true))
LIBRARIES["readdir"] = Library("readdir extension: version 3.0", ExtFunction[], (I, X) -> (X.directories = true))

"Divide a record that describes an entry of a directory, if its fields do not depend on `FS`."
@noinline function splitentry!(I::Interp{N}) where {N}
    X = I.extensions
    s = I.record
    X isa Extensions && !isempty(X.override) && X.override == s || return false
    a, b = findfirst('/', s)::Int, findlast('/', s)::Int
    length(I.starts) < 3 && growfields!(I, 3)
    for (j, from, to) ∈ ((1, 0, a - 1), (2, a, b - 1), (3, b, ncodeunits(s)))
        I.starts[j], I.stops[j] = from, to
        I.fields[j] = absent(N)
    end
    I.parsed = I.nf = 3
    return true
end

# ----------------------------------------------------------------------------
# revoutput and revtwoway: every piece of output is turned around

"The far side of `/magic/mirror`."
mutable struct Mirror <: RecordSource
    data::Vector{UInt8}
end
Base.unsafe_write(M::Mirror, p::Ptr{UInt8}, n::UInt) = (append!(M.data, unsafe_wrap(Vector{UInt8}, p, n)); Int(n))
Base.write(M::Mirror, b::UInt8) = (push!(M.data, b); 1)
Base.close(::Mirror) = nothing

"Whether output to files that are opened now is to be reversed."
function isreversing(I::Interp)
    X = I.extensions
    X isa Extensions && X.reversing || return false
    v = variable(I, "REVOUT")
    return v ≢ nothing && v.tag ≠ T_ARRAY && tonum(I, v) ≠ 0
end

"The same writer, but one that turns everything around."
reversedwriter(I::Interp, w::Writer) = Writer(w.name, w.dst, w.buf, w.limit, w.eachprint, w.owned && w ≢ I.out, true, w.crlf)

LIBRARIES["revoutput"] = Library("revoutput extension: version 1.1", ExtFunction[],
    (I, X) -> (X.reversing = true; v = variable(I, "REVOUT"); (v ≡ nothing || v.tag == T_NEW) && setglobal!(I, "REVOUT", num(I, 0))))
LIBRARIES["revtwoway"] = Library("revtwoway extension: version 1.0", ExtFunction[], (I, X) -> (X.mirror = true))

# ----------------------------------------------------------------------------
# inplace

"What `-i inplace` includes when no file of that name is found."
const INPLACE = """
# edit the files named on the command line in place
@load "inplace"
@namespace "inplace"

function finish()
{
    if (filename != "")
        end(filename, suffix ? suffix : awk::INPLACE_SUFFIX)
    filename = ""
}

BEGIN { enable = 1 }

BEGINFILE {
    finish()
    if (enable)
        begin(filename = FILENAME, suffix ? suffix : awk::INPLACE_SUFFIX)
}

END { finish() }
"""

"From now on standard output goes to `dst`."
function changeoutput!(I::Interp, dst, w::Writer)
    old = I.out
    I.world.stdout = dst
    I.out = w
    for S ∈ values((I.streams::StreamTable).open)
        S.out ≡ old && (S.out = w)
    end
    return
end

function extbegin(I::Interp, args)
    X = I.extensions::Extensions
    flushout(I)
    isempty(X.edited) || fatal(I, "inplace::begin: in-place editing already active")
    name = textargument(I, args[1])
    name ≡ nothing && fatal(I, "inplace::begin: cannot retrieve 1st argument as a string filename")
    problem = ""
    if isempty(name) || name == "-"
        problem = "disabling in-place editing for invalid FILENAME `$name'"
    else
        path = inworld(I.world, name)
        st, errnum = filestatus(path, true)
        if st ≡ nothing
            problem = "Cannot stat `$name' ($(errortext(errnum)))"
        elseif !isfile(st)
            problem = "`$name' is not a regular file"
        end
        isempty(problem) || seterrno!(I, errnum)
    end
    isempty(problem) || return failed(I, "inplace::begin: $problem")
    letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    temp = ""
    file = nothing
    try
        while true
            temp = string(path, ".gawk.", (letters[Libc.rand()%length(letters)+1] for _ ∈ 1:6)...)
            ispath(temp) || break
        end
        file = open(temp, "w")
        try chown(temp, Int(st.uid), Int(st.gid)) catch end
        chmod(temp, Int(st.mode & 0o7777))
    catch e
        e isa InterruptException && rethrow()
        file ≡ nothing || (close(file); rm(temp; force = true))
        fatal(I, "inplace::begin: cannot make a temporary file for `$name' ($(errortext(errornumber(e))))")
    end
    X.edited = temp
    X.saved = (I.world.stdout, I.out)
    changeoutput!(I, file, Writer("/dev/stdout", file; owned = false, crlf = textout(I, file)))
    return num(I, 0)
end

function extend(I::Interp, args)
    X = I.extensions::Extensions
    name = textargument(I, args[1])
    name ≡ nothing && fatal(I, "inplace::end: cannot retrieve 1st argument as a string filename")
    suffix = textargument(I, args[2])
    if isempty(X.edited)
        isempty(name) || name == "-" || warn(I, "inplace::end: in-place editing not active")
        return num(I, 0)
    end
    flushout(I)
    file = I.world.stdout
    changeoutput!(I, X.saved...)
    # a command may still write to it
    any(S -> S.job ≢ nothing, values((I.streams::StreamTable).open)) ? push!(X.leftover, file) : close(file)
    path = inworld(I.world, name)
    if suffix ≢ nothing && !isempty(suffix)
        try
            rm(path * suffix; force = true)
            hardlink(path, path * suffix)
        catch e
            e isa InterruptException && rethrow()
            fatal(I, "inplace::end: link(`$name', `$name$suffix') failed ($(errortext(errornumber(e))))")
        end
    end
    try
        Base.Filesystem.rename(X.edited, path)
    catch e
        e isa InterruptException && rethrow()
        fatal(I, "inplace::end: rename(`$(X.edited)', `$name') failed ($(errortext(errornumber(e))))")
    end
    X.edited = ""
    return num(I, 0)
end

"Leave no temporary files behind."
function closeextensions!(I::Interp)
    X = I.extensions
    X isa Extensions || return
    foreach(close, X.leftover)
    empty!(X.leftover)
    if !isempty(X.edited)
        flushout(I)
        close(I.world.stdout)
        changeoutput!(I, X.saved...)
        rm(X.edited; force = true)
        X.edited = ""
    end
    return
end

LIBRARIES["inplace"] = Library("inplace extension: version 1.0", [ExtFunction("inplace::begin", 2, 2, extbegin),
    ExtFunction("inplace::end", 2, 2, extend)], nostart)

# ----------------------------------------------------------------------------
# rwarray: arrays in files, in the format of gawk's library

const RW_MAGIC = "awkrulz\n"
const RW_MAJOR, RW_MINOR = 4, 1
const RW_STRING, RW_NUMBER, RW_INTEGER, RW_FLOAT, RW_ARRAY, RW_REGEX, RW_STRNUM, RW_BOOL, RW_UNDEFINED = 1, 2, 3, 4, 5, 6, 7, 8, 20

put32(io::IO, x::Integer) = write(io, hton(x % UInt32))
puttext(io::IO, s::String) = (put32(io, ncodeunits(s)); write(io, s))

function writearray(I::Interp{N}, io::IO, A::AwkArray{N}) where {N}
    if A.special ∈ (S_SYMTAB, S_FUNCTAB)
        A = nametable(I, A)
    end
    keys = indices(A)
    put32(io, length(keys))
    for k ∈ keys
        key = tostr(I, k)
        puttext(io, key)
        writevalue(I, io, getelement(A, key))
    end
    return
end

function writevalue(I::Interp{N}, io::IO, v::Value{N}) where {N}
    v = settle(I, v)
    t = v.tag
    if t == T_ARRAY
        put32(io, RW_ARRAY)
        writearray(I, io, v.obj::AwkArray{N})
    elseif t == T_NUM
        writenumber(io, v.num)
    elseif t == T_BOOL
        put32(io, RW_BOOL)
        puttext(io, v.num ≠ 0 ? "TRUE" : "FALSE")
    elseif t == T_REGEX
        put32(io, RW_REGEX)
        puttext(io, (v.obj::RegexSlot).text)
    elseif t == T_UNINIT || t == T_NEW
        put32(io, RW_UNDEFINED)
        put32(io, 0)
    else
        put32(io, t == T_STRNUM ? RW_STRNUM : RW_STRING)
        puttext(io, tostr(I, v))
    end
    return
end

function writenumber(io::IO, x::Float64)
    put32(io, RW_NUMBER)
    puttext(io, longnumber(x) * "\0")
end

function writenumber(io::IO, x::BigInt)
    put32(io, RW_INTEGER)
    data = reverse!(digits(UInt8, abs(x); base = 256))
    iszero(x) && empty!(data)
    put32(io, x < 0 ? -length(data) : length(data))
    write(io, data)
end

function writenumber(io::IO, x::BigFloat)
    put32(io, RW_FLOAT)
    write(io, base62(x), " ")
end

"A number of arbitrary precision with digits 0-9, A-Z and a-z, and a power of 62 after `@`."
function base62(x::BigFloat)
    isnan(x) && return "@NaN@"
    sign = signbit(x) ? "-" : ""
    isinf(x) && return sign * "@Inf@"
    iszero(x) && return sign * "0"
    m = 1 + ceil(Int, precision(x) / log2(62))
    r = abs(Rational{BigInt}(x))
    e = floor(Int, log2(abs(x)) / log2(62))
    scaled(e) = round(BigInt, m - 1 ≥ e ? r * big(62)^(m - 1 - e) : r / big(62)^(e - m + 1))
    d = scaled(e)
    while d ≥ big(62)^m
        d = scaled(e += 1)
    end
    while d < big(62)^(m - 1)
        d = scaled(e -= 1)
    end
    s = string(d; base = 62)
    return string(sign, s[1:1], ".", s[2:end], "@", e)
end

"The file has the wrong form, or ends too early."
struct BadDump <: Exception end

get32(io::IO) = (data = read(io, 4); length(data) == 4 || throw(BadDump()); Int(ntoh(reinterpret(UInt32, data)[1])))
gettext(io::IO) = (n = get32(io); data = read(io, n); length(data) == n || throw(BadDump()); String(data))

function readarray!(I::Interp{N}, io::IO, A::AwkArray{N}) where {N}
    for _ ∈ 1:get32(io)
        key = gettext(io)
        v = readvalue(I, io, key)
        v.tag == T_ARRAY && ((v.obj::AwkArray{N}).parent = A)
        setelement!(A, key, v)
    end
    return
end

function readvalue(I::Interp{N}, io::IO, key::String)::Value{N} where {N}
    code = get32(io)
    if code == RW_ARRAY
        A = AwkArray{N}(key)
        readarray!(I, io, A)
        return Value{N}(T_ARRAY, numzero(N), A)
    elseif code == RW_NUMBER
        s = chopsuffix(gettext(io), "\0")
        return num(I, something(tryparse(Float64, s), 0.0))
    elseif code == RW_INTEGER || code == RW_FLOAT
        N ≡ Big || fatal(I, "awk_value_to_node: not in MPFR mode")
        code == RW_FLOAT && return number(N, frombase62(readuntil(io, ' ')))
        n = reinterpret(Int32, get32(io) % UInt32)
        x = foldl((x, b) -> 256x + b, read(io, abs(Int(n))); init = big(0))
        return number(N, n < 0 ? -x : x)
    end
    s = gettext(io)
    code == RW_REGEX && return Value{N}(T_REGEX, numzero(N), regexslot(I, s))
    code == RW_STRNUM && return settle(I, input(N, s))
    code == RW_UNDEFINED && return uninit(N)
    code == RW_BOOL && return Value{N}(T_BOOL, mknum(N, s == "TRUE"), "")
    code == RW_STRING || warn(I, "treating recovered value with unknown type code $code as a string")
    return string_(N, s)
end

function frombase62(s::AbstractString)
    negative = startswith(s, '-')
    s = chopprefix(s, "-")
    s == "@NaN@" && return BigFloat(NaN)
    s == "@Inf@" && return BigFloat(negative ? -Inf : Inf)
    m = Base.match(r"^([0-9A-Za-z])(?:\.([0-9A-Za-z]*))?(?:@(-?[0-9]+))?$", s)
    m ≡ nothing && throw(BadDump())
    fraction = something(m[2], "")
    d = parse(BigInt, m[1] * fraction; base = 62)
    e = (m[3] ≡ nothing ? 0 : parse(Int, m[3])) - length(fraction)
    x = BigFloat(e ≥ 0 ? d * big(62)^e // 1 : d // big(62)^-e)
    return negative ? -x : x
end

"Write an array to a file."
function dumparray(I::Interp, args, A, who::String)
    name = textargument(I, args[1])
    errnum = Int(Libc.EINVAL)
    if name ≡ nothing
        warn(I, "$who: first argument is not a string")
    elseif A ≡ nothing
        warn(I, "$who: second argument is not an array")
    else
        try
            data = IOBuffer()
            write(data, RW_MAGIC)
            put32(data, RW_MAJOR)
            put32(data, RW_MINOR)
            writearray(I, data, A)
            write(inworld(I.world, name), take!(data))
            return num(I, 1)
        catch e
            e isa Union{SystemError,Base.IOError} || rethrow()
            errnum = errornumber(e)
        end
    end
    seterrno!(I, errnum)
    return num(I, 0)
end

"Read such a file; `take` gets the stream at the start of the elements."
function loadarray(take, I::Interp, args, who::String)
    name = textargument(I, args[1])
    errnum = Int(Libc.EINVAL)
    if name ≡ nothing
        warn(I, "$who: first argument is not a string")
    else
        try
            io = IOBuffer(read(inworld(I.world, name)))
            errnum = Int(Libc.EBADF)
            if read(io, ncodeunits(RW_MAGIC)) == codeunits(RW_MAGIC) && get32(io) == RW_MAJOR && get32(io) == RW_MINOR
                take(io)
                return num(I, 1)
            end
        catch e
            e isa Union{SystemError,Base.IOError,BadDump,EOFError} || rethrow()
            e isa Union{SystemError,Base.IOError} && (errnum = errornumber(e))
        end
    end
    seterrno!(I, errnum)
    return num(I, 0)
end

extwritea(I, args) = dumparray(I, args, tableargument(I, args[2]), "writea")
extwriteall(I::Interp{N}, args) where {N} = dumparray(I, args, I.special[S_SYMTAB].val.obj::AwkArray{N}, "writeall")

function extreada(I::Interp, args)
    A = tableargument(I, args[2])
    if A ≡ nothing
        warn(I, "reada: second argument is not an array")
        seterrno!(I, Int(Libc.EINVAL))
        return num(I, 0)
    end
    return loadarray(I, args, "read") do io
        fresh!(I, A, "reada")
        readarray!(I, io, A)
    end
end

"Give the variables that have no value yet the values in a file."
function extreadall(I::Interp{N}, args) where {N}
    return loadarray(I, args, "readall") do io
        for _ ∈ 1:get32(io)
            name = gettext(io)
            v = readvalue(I, io, name)
            old = variable(I, name)
            v.tag ≠ T_UNINIT && (old ≡ nothing || old.tag == T_NEW || old.tag == T_UNINIT) && setglobal!(I, name, v)
        end
    end
end

LIBRARIES["rwarray"] = Library("rwarray extension: version 2.1", [ExtFunction("writea", 2, 2, extwritea),
    ExtFunction("reada", 2, 2, extreada), ExtFunction("writeall", 1, 1, extwriteall), ExtFunction("readall", 1, 1, extreadall)], nostart)
