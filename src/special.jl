# Built-in variables, and the arrays SYMTAB, FUNCTAB, PROCINFO and ENVIRON.

const FIXEDNAMES = ("ARGC", "ARGV", "CONVFMT", "ENVIRON", "FILENAME", "FNR", "FS", "NF", "NR", "OFMT", "OFS", "ORS",
                    "RLENGTH", "RS", "RSTART", "SUBSEP")

"The value of a built-in variable."
@inline function readspecial(I::Interp{N}, id::UInt8)::Value{N} where {N}
    id == S_NF && return fieldcount(I)
    id == S_NR && return counter(I, id, I.nr)
    id == S_FNR && return counter(I, id, I.fnr)
    return readcell(I, @inbounds I.special[id])
end

"The value of `NF`; what was assigned to it, such as 2.7 or `2x`, is kept while it still applies."
@inline function fieldcount(I::Interp{N})::Value{N} where {N}
    c = @inbounds I.special[S_NF]
    if I.nf < 0 || toint(I, tonum(I, c.val)) ≠ I.nf
        c.val = number(N, getnf(I))
    end
    return c.val
end

"The value of `NR` or `FNR`; text that was assigned to it is kept while it has the same number."
@inline function counter(I::Interp{Float64}, id::UInt8, k::Int)
    v = @inbounds I.special[id].val
    return tonum(I, v) == k ? v : number(Float64, k)
end

setcounter!(I::Interp{Float64}, ::UInt8, x::Float64) = toint(I, x)
resetfnr!(I::Interp{Float64}) = (I.fnr = 0; nothing)

"Assign to a built-in variable."
@noinline function setspecial!(I::Interp{N}, id::UInt8, v::Value{N}) where {N}
    c = I.special[id]
    c.val.tag == T_ARRAY && fatal(I, "attempt to use array `$(c.name)' in a scalar context")
    if id == S_NF
        setnf!(I, toint(I, tonum(I, v)))
        c.val = v
    elseif id == S_NR
        c.val = v
        I.nr = setcounter!(I, id, tonum(I, v))
    elseif id == S_FNR
        c.val = v
        I.fnr = setcounter!(I, id, tonum(I, v))
    elseif id == S_FS
        getnf(I)
        c.val = v
        lintfs(I, v)
        I.opts.csv ? warnonce(I, :csvfs, "assignment to FS has no effect when using --csv") : choosefs!(I)
        I.opts.csv || setmethod!(I, "FS")
    elseif id == S_RS
        c.val = v
        I.opts.lintext && !I.opts.traditional && (v.tag == T_REGEX || ncodeunits(tostr(I, v)) > 1) &&
            lintonce(I, :rs, "multicharacter value of `RS' is a gawk extension")
        I.opts.csv ? warnonce(I, :csvrs, "assignment to RS has no effect when using --csv") : choosers!(I)
    elseif id == S_OFS
        I.recok || rebuild!(I)
        c.val = v
        I.ofs = tostr(I, v)
    elseif id == S_ORS
        c.val = v
        I.ors = tostr(I, v)
    elseif id == S_SUBSEP
        c.val = v
        I.subsep = tostr(I, v)
    elseif id == S_CONVFMT
        c.val = v
        I.convfmt = checkformat(I, "CONV", tostr(I, v))
    elseif id == S_OFMT
        c.val = v
        I.ofmt = checkformat(I, "O", tostr(I, v))
    elseif id == S_IGNORECASE
        c.val = v
        lintspecial(I, "IGNORECASE")
        I.icase = truthy(I, v)
    elseif id == S_BINMODE
        c.val = v
        lintspecial(I, "BINMODE")
        w = settle(I, v)
        w.tag == T_STR && w.obj ∉ ("0", "1", "2", "3", "r", "w", "rw", "wr") &&
            warn(I, "BINMODE value `$(w.obj)' is invalid, treated as 3")
        I.binmode = I.opts.traditional ? 0 : w.tag ≠ T_STR ? clamp(toint(I, tonum(I, w)), 0, 3) :
                    (k = findfirst(==(w.obj), ("1", "2", "3", "r", "w", "rw")); k ≡ nothing ? (w.obj == "0" ? 0 : 3) : mod1(k, 3))
    elseif id == S_FPAT
        getnf(I)
        c.val = v
        lintspecial(I, "FPAT")
        I.opts.csv ? warnonce(I, :csvfpat, "assignment to FPAT has no effect when using --csv") : choosefpat!(I)
        I.opts.csv || setmethod!(I, "FPAT")
    elseif id == S_FIELDWIDTHS
        getnf(I)
        c.val = v
        lintspecial(I, "FIELDWIDTHS")
        I.opts.csv ? warnonce(I, :csvfw, "assignment to FIELDWIDTHS has no effect when using --csv") : choosewidths!(I)
        I.opts.csv || setmethod!(I, "FIELDWIDTHS")
    elseif id == S_LINT
        c.val = v
        setlint!(I, v)
    elseif id == S_PREC || id == S_ROUNDMODE
        c.val = v
        setarithmetic!(I, id)
    else
        c.val = v
    end
    return
end

function checkformat(I::Interp, which::String, fmt::String)
    I.opts.lint && !isnumberformat(fmt) && lint(I, "bad `$(which)FMT' specification `$fmt'")
    return fmt
end

lintspecial(I::Interp, name::String) =
    I.opts.lintext && lintonce(I, Symbol(name), "`$name' is a gawk extension")

function lintfs(I::Interp, v::Value)
    n = ncodeunits(tostr(I, v))
    I.opts.lintext && n == 0 && lintonce(I, :nullfs, "null string for `FS' is a gawk extension")
    I.opts.lintold && n > 1 && lint(I, "old awk does not support regexps as value of `FS'")
    return
end

"What an assignment to `LINT` does."
function setlint!(I::Interp{N}, v::Value{N}) where {N}
    o = I.opts
    before = o.lint
    v = settle(I, v)
    text = isnumber(v) ? "" : tostr(I, v)
    o.lintfatal = text == "fatal"
    o.lintinvalid = text == "invalid"
    text == "no-ext" && (o.lintext = false)
    o.lint = isnumber(v) ? !iszero(v.num) : text ∉ ("", "no-ext")
    before && !o.lint && warn(I, "turning off `--lint' due to assignment to `LINT'")
    return
end

"Record in PROCINFO how fields are split."
function setmethod!(I::Interp{N}, name::String) where {N}
    v = I.special[S_PROCINFO].val
    v.tag == T_ARRAY && setelement!(v.obj::AwkArray{N}, "FS", string_(N, name))
    return
end

# ----------------------------------------------------------------------------
# SYMTAB and FUNCTAB

@inline keytext(k::Int, s::String) = k ≠ NOINT ? intstring(k) : s

function haselement(I::Interp, A::AwkArray, k::Int, s::String)
    name = keytext(k, s)
    A.special == S_SYMTAB && return issymbol(I, name)
    A.special == S_FUNCTAB && return isfunction(I, name)
    return lookup(A, k, s, false)[2] ≠ 0
end
issymbol(I::Interp, name::String) = name ≠ "SYMTAB" && name ≠ "FUNCTAB" && haskey(I.globals, name)
isfunction(I::Interp, name::String) = haskey(I.funcs, name) || (haskey(BUILTINID, name) && !(I.opts.traditional && name ∈ EXTENSIONS)) ||
                                      isextension(I, name)

"The value of an element of one of the arrays that are not what they seem."
function element(I::Interp{N}, A::AwkArray{N}, k::Int, s::String)::Value{N} where {N}
    name = keytext(k, s)
    if A.special == S_SYMTAB
        issymbol(I, name) || fatal(I, "reference to uninitialized element `SYMTAB[\"$name\"] is not allowed'")
        c = I.globals[name]
        c.val.tag == T_ARRAY && fatal(I, "attempt to use array `SYMTAB[\"$name\"]' in a scalar context")
        return c.special ≠ S_NONE ? readspecial(I, c.special) : readcell(I, c)
    elseif A.special == S_FUNCTAB
        isfunction(I, name) || fatal(I, "reference to uninitialized element `FUNCTAB[\"$name\"] is not allowed'")
        return string_(N, name)
    end
    vec, i = lookup(A, k, s, true)
    v = vec[i]
    v.tag == T_ARRAY && elementisarray(I, A, k, s)
    return v.tag == T_NEW ? uninit(N) : v
end

function elementargument(I::Interp{N}, A::AwkArray{N}, k::Int, s::String)::Value{N} where {N}
    if A.special == S_SYMTAB
        name = keytext(k, s)
        if issymbol(I, name) && I.globals[name].val.tag == T_ARRAY
            return I.globals[name].val
        end
        return element(I, A, k, s)
    elseif A.special == S_FUNCTAB
        return element(I, A, k, s)
    end
    A.stringsonly && k ≠ NOINT && ((k, s) = (NOINT, intstring(k)))
    vec, i = locate(A, k, s, true)
    v = vec[i]
    return v.tag == T_NEW ? Value{N}(T_REF, numzero(N), ElemRef{N}(A, k, s)) : v
end

"A subarray of one of these arrays."
function specialarray(I::Interp{N}, A::AwkArray{N}, k::Int, s::String)::AwkArray{N} where {N}
    name = keytext(k, s)
    if A.special == S_SYMTAB
        issymbol(I, name) || fatal(I, "reference to uninitialized element `SYMTAB[\"$name\"] is not allowed'")
        c = I.globals[name]
        c.val.tag == T_ARRAY && return c.val.obj::AwkArray{N}
        c.val.tag == T_NEW && return makearray!(I, c, false, Op{N}(OP_VAR, 0))
        fatal(I, "attempt to use scalar `SYMTAB[\"$name\"]' as an array")
    elseif A.special == S_FUNCTAB
        fatal(I, "attempt to use scalar `FUNCTAB[\"$name\"]' as an array")
    end
    vec, i = lookup(A, k, s, true)
    v = vec[i]
    v.tag == T_ARRAY && return v.obj::AwkArray{N}
    v.tag == T_NEW || fatal(I, "attempt to use scalar `$(fullname(A))[\"$name\"]' as an array")
    B = AwkArray{N}(name)
    B.parent = A
    vec[i] = Value{N}(T_ARRAY, numzero(N), B)
    return B
end

function assignelement!(I::Interp{N}, A::AwkArray{N}, k::Int, s::String, v::Value{N}) where {N}
    name = keytext(k, s)
    if A.special == S_SYMTAB
        issymbol(I, name) || fatal(I, "cannot assign to arbitrary elements of SYMTAB")
        c = I.globals[name]
        c.val.tag == T_ARRAY && fatal(I, "attempt to use array `SYMTAB[\"$name\"]' in a scalar context")
        c.special ≠ S_NONE ? setspecial!(I, c.special, v) : setcell!(I, c, v)
        return
    elseif A.special == S_FUNCTAB
        fatal(I, "cannot assign to elements of FUNCTAB")
    elseif A.special == S_ARGV
        checkargument(I, v)
    end
    vec, i = lookup(A, k, s, true)
    vec[i].tag == T_ARRAY && elementisarray(I, A, k, s)
    vec[i] = v
    return
end

"With `--sandbox` a program can add assignments to `ARGV`, but no files."
function checkargument(I::Interp, v::Value)
    v.tag ∈ (T_STR, T_INPUT, T_STRNUM) || return
    s = v.obj::String
    (isempty(s) || s ∈ I.given || occursin(r"^[A-Za-z_][A-Za-z_0-9]*(::[A-Za-z_0-9]*)?=", s)) && return
    fatal(I, "cannot add a new file ($s) to ARGV in sandbox mode")
end

"The names in SYMTAB or FUNCTAB, as an array with the same order of elements as gawk's."
function nametable(I::Interp{N}, A::AwkArray{N}) where {N}
    names = if A.special == S_SYMTAB
        I.names
    else
        [filter(k -> !(I.opts.traditional && k ∈ EXTENSIONS), BUILTINNAMES); extensionnames(I); I.prog.funcorder]
    end
    T = AwkArray{N}(A.name)
    for name ∈ names
        if A.special == S_SYMTAB
            c = I.globals[name]
            v = c.val.tag == T_ARRAY || c.val.tag == T_NEW ? c.val :
                c.special == S_NF && I.nf < 0 ? number(N, -1) :             # not counted yet
                c.special ≠ S_NONE ? readspecial(I, c.special) : readcell(I, c)
        else
            v = string_(N, name)
        end
        setelement!(T, name, v)
    end
    return T
end

"The number of elements."
arraylength(I::Interp, A::AwkArray) = A.special ∈ (S_SYMTAB, S_FUNCTAB) ? length(nametable(I, A)) : length(A)

# ----------------------------------------------------------------------------
# starting values

# the order in which gawk makes its variables; it shows in a loop over SYMTAB
const FIRSTNAMES = ["ARGIND", "BINMODE", "CONVFMT", "ERRNO", "FIELDWIDTHS", "FILENAME", "FNR", "FS", "FPAT", "IGNORECASE",
    "LINT", "PREC", "NF", "NR", "OFMT", "OFS", "ORS", "RLENGTH", "ROUNDMODE", "RS", "RSTART", "RT", "SUBSEP", "TEXTDOMAIN",
    "PROCINFO", "ENVIRON"]

"Give the built-in variables their first values."
function initvariables!(I::Interp{N}) where {N}
    o = I.opts
    for name ∈ SPECIALNAMES
        c = I.special[getfield(@__MODULE__, Symbol("S_", name))::UInt8]
        (o.traditional && name ∉ FIXEDNAMES) || (I.globals[name] = c)
    end
    append!(I.names, filter(name -> haskey(I.globals, name), FIRSTNAMES))
    num(id, x) = I.special[id].val = number(N, x)
    str(id, s) = I.special[id].val = string_(N, s)
    num(S_ARGIND, 0); num(S_BINMODE, 0); num(S_FNR, 0); num(S_NR, 0); num(S_NF, 0); num(S_IGNORECASE, 0)
    num(S_LINT, 0); num(S_PREC, 53); num(S_RLENGTH, 0); num(S_RSTART, 0)
    str(S_CONVFMT, "%.6g"); str(S_OFMT, "%.6g"); str(S_FS, " "); str(S_OFS, " "); str(S_ORS, "\n"); str(S_RS, "\n")
    str(S_SUBSEP, "\x1c"); str(S_FPAT, "[^[:space:]]+"); str(S_ROUNDMODE, "N"); str(S_TEXTDOMAIN, "messages")
    str(S_RT, ""); str(S_FIELDWIDTHS, "")
    str(S_ERRNO, ""); str(S_FILENAME, "")
    for id ∈ (S_SYMTAB, S_FUNCTAB)
        A = AwkArray{N}(I.special[id].name)
        A.special = id
        I.special[id].val = Value{N}(T_ARRAY, numzero(N), A)
    end
    o.lint && num(S_LINT, 1)
    choosers!(I)
    return
end

function newarray!(I::Interp{N}, id::UInt8, stringsonly::Bool) where {N}
    A = AwkArray{N}(I.special[id].name; stringsonly = stringsonly || N ≢ Float64)
    I.special[id].val = Value{N}(T_ARRAY, numzero(N), A)
    return A
end

const AWKPATH = ".:/usr/share/awk"
const AWKLIBPATH = "/usr/lib/x86_64-linux-gnu/gawk"

function initenvironment!(I::Interp{N}, args::Vector{String}) where {N}
    A = newarray!(I, S_ENVIRON, true)
    for (k, v) ∈ I.world.env
        setelement!(A, String(k), input(N, String(v)))
    end
    if !I.opts.traditional
        for (name, default) ∈ (("AWKPATH", AWKPATH), ("AWKLIBPATH", AWKLIBPATH))
            v = getelement(A, name)
            (v ≡ nothing || isempty(tostr(I, v))) && setelement!(A, name, input(N, default))
        end
    end
    B = newarray!(I, S_ARGV, false)
    for (i, a) ∈ enumerate(args)
        setelement!(B, i - 1, input(N, a))
    end
    I.special[S_ARGC].val = number(N, length(args))
    push!(I.names, "ARGV", "ARGC")
    if I.opts.sandbox
        B.special = S_ARGV
        union!(I.given, args)
    end
    return
end

"Lines of `/proc/self/status` and `/proc/self/stat`, where there are such files."
function processids()
    out = Dict{String,Vector{Int}}()
    try
        for line ∈ eachline("/proc/self/status")
            name, rest = split(line, ':'; limit = 2)
            name ∈ ("Uid", "Gid", "Groups", "PPid") && (out[name] = [parse(Int, w) for w ∈ split(rest)])
        end
        stat = read("/proc/self/stat", String)
        rest = split(stat[findlast(')', stat)+1:end])
        out["pgrp"] = [parse(Int, rest[3])]
    catch
    end
    return out
end

function initprocinfo!(I::Interp{N}, argv::Vector{String}) where {N}
    A = newarray!(I, S_PROCINFO, true)
    str(k, s) = setelement!(A, k, string_(N, s))
    num(k, x) = setelement!(A, k, number(N, x))
    ids = processids()
    str("version", GAWKVERSION)
    str("strftime", "%a %b %e %H:%M:%S %Z %Y")
    str("platform", Sys.iswindows() ? "mingw" : "posix")
    str("mpfr_version", "GNU MPFR $(Base.MPFR.version())")
    str("gmp_version", "GNU MP $(Base.GMP.version())")
    num("prec_max", 9223372036854775807)
    num("prec_min", 1)
    num("api_major", 4)
    num("api_minor", 0)
    haskey(ids, "pgrp") && num("pgrpid", ids["pgrp"][1])
    num("pid", Int(getpid()))
    haskey(ids, "PPid") && num("ppid", ids["PPid"][1])
    if haskey(ids, "Uid") && haskey(ids, "Gid")
        num("uid", ids["Uid"][1]); num("euid", ids["Uid"][2])
        num("gid", ids["Gid"][1]); num("egid", ids["Gid"][2])
    end
    str("FS", "FS")
    for (i, g) ∈ enumerate(get(ids, "Groups", Int[]))
        num("group$i", g)
    end
    I.opts.csv && num("CSV", 1)
    B = AwkArray{N}("argv")
    B.parent = A
    setelement!(A, "argv", Value{N}(T_ARRAY, numzero(N), B))
    for (i, a) ∈ enumerate(argv)
        setelement!(B, i - 1, input(N, a))
    end
    return
end

"Add the names in the program to PROCINFO."
function initidentifiers!(I::Interp{N}) where {N}
    v = I.special[S_PROCINFO].val
    v.tag == T_ARRAY || return
    A = v.obj::AwkArray{N}
    B = AwkArray{N}("identifiers")
    B.parent = A
    setelement!(A, "identifiers", Value{N}(T_ARRAY, numzero(N), B))
    for k ∈ indices(nametable(I, I.special[S_FUNCTAB].val.obj::AwkArray{N}))
        name = tostr(I, k)
        setelement!(B, name, string_(N, haskey(I.funcs, name) ? "user" : haskey(BUILTINID, name) ? "builtin" : "extension"))
    end
    for k ∈ indices(nametable(I, I.special[S_SYMTAB].val.obj::AwkArray{N}))
        name = tostr(I, k)
        t = I.globals[name].val.tag
        setelement!(B, name, string_(N, t == T_ARRAY ? "array" : t == T_NEW ? "untyped" : "scalar"))
    end
    for name ∈ ("FUNCTAB", "SYMTAB")
        setelement!(B, name, string_(N, "array"))
    end
    return
end
