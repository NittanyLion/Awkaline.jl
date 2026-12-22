# The built-in functions.

argcheck(I::Interp, name::String, n::Int, lo::Int, hi::Int = lo) =
    lo ≤ n ≤ hi || fatal(I, "$name: called with $n argument$(n == 1 ? "s" : "s")")

"An argument that must be an array."
function arrayargument!(I::Interp{N}, o::Op{N}, text::String)::AwkArray{N} where {N}
    if o.op == OP_VAR || o.op == OP_LVAR || o.op == OP_SVAR
        v = o.op == OP_LVAR ? localcell(I, o.i).val : o.cell.val
        r = resolve(v)
        r.tag == T_ARRAY || r.tag == T_NEW || fatal(I, text)
    elseif o.op == OP_INDEX
        key, s = evkey(I, o.b)
        A = getarray!(I, o.a)
        if A.special == 0
            vec, i = lookup(A, key, s, true)
            v = vec[i]
            v.tag == T_ARRAY || v.tag == T_NEW || fatal(I, text)
        end
        x = Op{N}(OP_INDEX, o.line)             # the subscript is not evaluated again
        x.a = o.a
        x.b = constarg(key ≠ NOINT ? intkey(N, key) : string_(N, s))
        return getarray!(I, x)
    else
        fatal(I, text)
    end
    return getarray!(I, o)
end

evint(I::Interp{N}, o::Op{N}) where {N} = toint(I, evn(I, o))

"Evaluate a call of a built-in function."
@inline evbuiltin(I::Interp{N}, o::Op{N}) where {N} = I.opts.lint ? lintbuiltin(I, o) : callbuiltin(I, o)

function callbuiltin(I::Interp{N}, o::Op{N})::Value{N} where {N}
    id = o.i
    args = o.args
    n = length(args)
    if id == B_length
        return number(N, dolength(I, o))
    elseif id == B_substr
        return dosubstr(I, o)
    elseif id == B_index
        s = evindexarg(I, args[1])
        return number(N, findtext(I, s, evindexarg(I, args[2])))
    elseif id == B_split || id == B_patsplit
        return dosplit!(I, o, id == B_patsplit)
    elseif id == B_sub || id == B_gsub
        return dosub!(I, o, id == B_gsub)
    elseif id == B_gensub
        return dogensub(I, o)
    elseif id == B_match
        return domatch!(I, o)
    elseif id == B_sprintf
        n == 0 && fatal(I, "sprintf: no arguments")
        vals = I.vals
        base = length(vals)
        fmt = evs(I, args[1])
        for k ∈ 2:n
            push!(vals, ev(I, args[k]))
        end
        out = UInt8[]
        formatargs!(out, I, fmt, base)
        resize!(vals, base)
        return string_(N, String(out))
    elseif id == B_tolower || id == B_toupper
        s = evs(I, args[1])
        checktext(I, s)
        return string_(N, mapcase(s, id == B_toupper, I.opts.bytemode))
    elseif id ∈ (B_int, B_sqrt, B_exp, B_log, B_sin, B_cos)
        return mathvalue(I, id, evn(I, args[1]))
    elseif id == B_atan2
        y = evn(I, args[1])
        return arctangent(I, y, evn(I, args[2]))
    elseif id == B_rand
        return number(N, mknum(N, uniform!(I)))
    elseif id == B_srand
        return dosrand!(I, n == 0 ? nothing : evn(I, args[1]))
    elseif id == B_systime
        return number(N, floor(Int, time()))
    elseif id == B_close
        return number(N, doclose!(I, o))
    elseif id == B_system
        return number(N, dosystem!(I, evs(I, args[1])))
    elseif id == B_fflush
        return number(N, dofflush!(I, n == 0 ? nothing : evs(I, args[1])))
    elseif id == B_asort || id == B_asorti
        return sortarray!(I, o, id == B_asorti)
    elseif id == B_strftime
        return dostrftime(I, o)
    elseif id == B_mktime
        s = evs(I, args[1])
        return number(N, maketime(clock(I), s, n == 2 && evb(I, args[2])))
    elseif id == B_typeof
        return dotypeof!(I, o)
    elseif id == B_isarray
        return number(N, typename(I, args[1]) == "array" ? 1 : 0)
    elseif id == B_mkbool
        b = evb(I, args[1])
        return Value{N}(T_BOOL, mknum(N, b), "")
    elseif id == B_strtonum
        return dostrtonum(I, ev(I, args[1]))
    elseif id ∈ (B_and, B_or, B_xor, B_lshift, B_rshift, B_compl)
        vals = N[evn(I, x) for x ∈ args]
        return bitfunction(I, id, vals)
    elseif id == B_dcgettext || id == B_dcngettext || id == B_bindtextdomain
        return dogettext(I, o)
    end
    error("unknown built-in function $id")
end

# ----------------------------------------------------------------------------
# characters and their positions

samestring(a::String, b::String) = pointer(a) == pointer(b) && ncodeunits(a) == ncodeunits(b)

"Take note of a string, so that later questions about it are answered fast."
function remember!(I::Interp, s::String)
    samestring(s, I.laststr) && return
    I.laststr = s
    I.lastcount = charcount(s, I.opts.bytemode)
    I.lastchar = I.lastbyte = 0
    return
end

"The number of characters."
@inline function charlength(I::Interp, s::String)
    n = ncodeunits(s)
    n < 32 && return charcount(s, I.opts.bytemode)
    remember!(I, s)
    return I.lastcount
end

"Offset of character `k`, counted from 0."
function byteoffset(I::Interp, s::String, k::Int)
    n = ncodeunits(s)
    if n < 32
        return GC.@preserve s skipchars(pointer(s), n, 0, k, I.opts.bytemode)
    end
    remember!(I, s)
    I.lastcount == n && return min(k, n)
    k ≥ I.lastcount && return n
    fromchar, frombyte = k ≥ I.lastchar ? (I.lastchar, I.lastbyte) : (0, 0)
    i = GC.@preserve s skipchars(pointer(s), n, frombyte, k - fromchar, I.opts.bytemode)
    I.lastchar, I.lastbyte = k, i
    return i
end

"The number of characters before offset `i`."
charindex(I::Interp, s::String, i::Int) = GC.@preserve s charcount(pointer(s), i, I.opts.bytemode)

"The same for a value of the program."
textlength(I::Interp, s::String) = (checktext(I, s); charlength(I, s))

function dolength(I::Interp{N}, o::Op{N})::Int where {N}
    isempty(o.args) && return textlength(I, tostr(I, fieldvalue(I, 0)))
    x = o.args[1]
    k = x.op
    if k == OP_VAR || k == OP_LVAR || k == OP_SVAR
        c = k == OP_LVAR ? localcell(I, x.i) : x.cell
        v = c.val
        if v.tag == T_BUF
            data = (v.obj::StringBuffer).data
            return GC.@preserve data charcount(pointer(data), length(data), I.opts.bytemode)
        end
        v.tag == T_REF && (v = resolve(v))
        v.tag == T_ARRAY && return lengthofarray(I, v.obj::AwkArray{N})
    elseif k == OP_INDEX
        key, s = evkey(I, x.b)
        A = getarray!(I, x.a)
        if A.special ≠ 0
            v = elementargument(I, A, key, s)
        else
            vec, i = lookup(A, key, s, true)
            v = vec[i]
        end
        v.tag == T_ARRAY && return lengthofarray(I, v.obj::AwkArray{N})
        v.tag == T_REF && return 0
        return textlength(I, tostr(I, v))
    elseif k == OP_CONST && x.val.tag == T_ARRAY
        return lengthofarray(I, x.val.obj::AwkArray{N})
    end
    return textlength(I, evs(I, x))
end
function lengthofarray(I::Interp, A::AwkArray)
    I.opts.posix && fatal(I, "length: received array argument")
    return arraylength(I, A)
end

function dosubstr(I::Interp{N}, o::Op{N}) where {N}
    args = o.args
    s = evs(I, args[1])
    from = Float64(evn(I, args[2]))
    n = ncodeunits(s)
    len = typemax(Int)
    if length(args) == 3
        x = Float64(evn(I, args[3]))
        x ≥ 1 || return string_(N, "")
        x < 9.2e18 && (len = unsafe_trunc(Int, x))
    end
    checktext(I, s)
    from ≥ 1 || (from = 1.0)
    from - 1 ≥ n && return string_(N, "")
    k = unsafe_trunc(Int, from - 1)
    a = byteoffset(I, s, k)
    a ≥ n && return string_(N, "")
    if len ≥ n - a
        return string_(N, a == 0 ? s : slice(s, a, n))
    elseif len == 1
        b = GC.@preserve s a + charwidth(pointer(s), n, a, I.opts.bytemode)
        return string_(N, slice(s, a, b))
    end
    b = GC.@preserve s skipchars(pointer(s), n, a, len, I.opts.bytemode)
    return string_(N, slice(s, a, b))
end
numtext(::NumLocale, x::Float64) = isintegral(x) ? intstring(unsafe_trunc(Int, x)) : isfinite(x) ? shortfloat(x) : nanstring(x)

function evindexarg(I::Interp{N}, o::Op{N}) where {N}
    o.op == OP_REGEXARG && fatal(I, "index: regexp constant as second argument is not allowed")
    return evs(I, o)
end

"The position of `t` in `s` as a number of characters, 0 when it does not occur."
function findtext(I::Interp, s::String, t::String)::Int
    n, m = ncodeunits(s), ncodeunits(t)
    m == 0 && return 1
    checktext(I, s); checktext(I, t)
    if I.icase
        bytemode = I.opts.bytemode
        k = 1
        i = 0
        while i < n
            GC.@preserve s begin
                samefolded(s, i, t, bytemode) && return k
                i += charwidth(pointer(s), n, i, bytemode)
            end
            k += 1
        end
        return 0
    end
    m > n && return 0
    i = GC.@preserve s t findliteral(pointer(s), n, 0, pointer(t), m)
    i < 0 && return 0
    I.opts.bytemode && return i + 1
    if n < 32 || !samestring(s, I.laststr)
        return charindex(I, s, i) + 1
    end
    I.lastcount == n && return i + 1
    if i ≥ I.lastbyte
        k = I.lastchar + GC.@preserve s charcount(pointer(s) + I.lastbyte, i - I.lastbyte, false)
        I.lastchar, I.lastbyte = k, i
        return k + 1
    end
    return charindex(I, s, i) + 1
end

"Whether `t` stands at offset `i` of `s`, apart from the case of letters."
function samefolded(s::String, i::Int, t::String, bytemode::Bool)
    n, m = ncodeunits(s), ncodeunits(t)
    GC.@preserve s t begin
        p, q = pointer(s), pointer(t)
        j = 0
        while j < m
            i < n || return false
            if bytemode
                a, b = UInt32(unsafe_load(p, i + 1)), UInt32(unsafe_load(q, j + 1))
                la = lb = 1
                a < 0x80 && (a = lowercode(a)); b < 0x80 && (b = lowercode(b))
            else
                a, la = decodechar(p, n, i)
                b, lb = decodechar(q, m, j)
                a = lowercode(a); b = lowercode(b)
            end
            a == b || return false
            i += la; j += lb
        end
    end
    return true
end

# ----------------------------------------------------------------------------
# split and patsplit

function dosplit!(I::Interp{N}, o::Op{N}, pattern::Bool) where {N}
    args = o.args
    name = pattern ? "patsplit" : "split"
    s = evs(I, args[1])
    A = arrayargument!(I, args[2], "$name: second argument is not an array")
    given = length(args) ≥ 3
    if given && args[3].op == OP_REGEXARG
        sep = Value{N}(T_REGEX, numzero(N), args[3].obj)
    else
        sep = given ? ev(I, args[3]) : pattern ? readspecial(I, S_FPAT) : uninit(N)
    end
    seps = nothing
    if length(args) == 4
        I.opts.traditional && fatal(I, "$name: fourth argument is a gawk extension")
        seps = arrayargument!(I, args[4], "$name: fourth argument is not an array")
        checktable(I, seps, name, "fourth")
        !pattern && (I.opts.lintext || I.opts.lintold) && lintonce(I, :split4, "split: fourth argument is a gawk extension")
    end
    checktable(I, A, name, "second")
    pattern && isempty(tostr(I, sep)) && fatal(I, "patsplit: third argument must be non-null")
    if seps ≢ nothing
        seps ≡ A && fatal(I, "$name: cannot use the same array for second and fourth args")
        issubarray(seps, A) && fatal(I, "$name: cannot use a subarray of second arg for fourth arg")
        issubarray(A, seps) && fatal(I, "$name: cannot use a subarray of fourth arg for second arg")
        empty!(seps)
    end
    empty!(A)
    isempty(s) && return number(N, 0)
    if pattern
        S = Splitter(FS_PATTERN; regex = sep.tag == T_REGEX ? sep.obj::RegexSlot : regexslot(I, tostr(I, sep)))
    else
        S = splitseparator(I, sep, given, given && args[3].op == OP_REGEXARG)
        I.opts.lint && given && S.mode == FS_EACH &&
            lintonce(I, :splitnull, "split: null string for third arg is a non-standard extension")
    end
    return number(N, splitinto!(I, s, A, seps, S))
end

# ----------------------------------------------------------------------------
# sub, gsub, gensub and match

"What to put in place of a match: literal text, or a part of the match."
struct Replacement
    text::Vector{UInt8}
    parts::Vector{Tuple{Int,Int}}           # first and last byte in `text`, or −1 and the number of a group
end

"Interpret `&` and the backslashes in the replacement text of `sub` and `gsub`."
function replacement(I::Interp, s::String, general::Bool)
    b = codeunits(s)
    n = length(b)
    if findbyte2(b, UInt8('&'), UInt8('\\')) == 0
        return Replacement(b, n == 0 ? Tuple{Int,Int}[] : [(1, n)])
    end
    text = UInt8[]
    parts = Tuple{Int,Int}[]
    from = 1
    function match(k)
        length(text) ≥ from && push!(parts, (from, length(text)))
        push!(parts, (-1, k))
        from = length(text) + 1
    end
    at(i) = i ≤ n ? b[i] : 0x00
    amp, bs = UInt8('&'), UInt8('\\')
    i = 1
    while i ≤ n
        c = b[i]
        if c == amp
            match(0)
        elseif c ≠ bs
            push!(text, c)
        elseif general
            if isdigitbyte(at(i + 1))
                match(Int(b[i+1] - 0x30))
                i += 1
            elseif i == n
                push!(text, bs)
            else
                i += 1
                push!(text, b[i])
            end
        elseif I.opts.posix
            (at(i + 1) == amp || at(i + 1) == bs) && (i += 1)
            push!(text, b[i])
        elseif at(i + 1) == bs && at(i + 2) == bs && (at(i + 3) == amp || at(i + 3) == bs)
            push!(text, bs, b[i+3])
            i += 3
        elseif at(i + 1) == bs && at(i + 2) == amp
            push!(text, bs)
            match(0)
            i += 2
        elseif at(i + 1) == amp
            push!(text, amp)
            i += 1
        else
            push!(text, bs)
        end
        i += 1
    end
    length(text) ≥ from && push!(parts, (from, length(text)))
    return Replacement(text, parts)
end
function findbyte2(b, x::UInt8, y::UInt8)
    for i ∈ eachindex(b)
        @inbounds (b[i] == x || b[i] == y) && return i
    end
    return 0
end

"""
Replace matches of `re` in `s`: all of them if `which` is 0, else only that one.
Returns the new string and the number of replacements.
"""
function substitute(I::Interp, re::AwkRegex, s::String, R::Replacement, which::Int)
    n = ncodeunits(s)
    bytemode = I.opts.bytemode
    so, eo = search(re, s, 0)
    so < 0 && return (s, 0)
    groups = any(p -> p[1] < 0 && p[2] > 0, R.parts)
    out = sizehint!(UInt8[], n + 16)
    made = 0
    seen = 0
    i = 0
    lastend = -1
    GC.@preserve s begin
        p = pointer(s)
        while true
            so > i && pushbytes!(out, p + i, so - i)
            seen += 1
            if which == 0 && so == eo && so == lastend
                # an empty match right after a match is none
            elseif which == 0 || seen == which
                made += 1
                if groups
                    caps = captures(re, s, so, eo)
                    for (a, b) ∈ R.parts
                        if a > 0
                            append!(out, view(R.text, a:b))
                        elseif 2b + 2 ≤ length(caps) && caps[2b+1] ≥ 0
                            pushbytes!(out, p + caps[2b+1], caps[2b+2] - caps[2b+1])
                        end
                    end
                else
                    for (a, b) ∈ R.parts
                        if a > 0
                            text = R.text
                            GC.@preserve text pushbytes!(out, pointer(text, a), b - a + 1)
                        elseif b == 0
                            pushbytes!(out, p + so, eo - so)
                        end
                    end
                end
            else
                pushbytes!(out, p + so, eo - so)
            end
            lastend = eo
            i = eo
            if so == eo
                so < n || break
                w = charwidth(p, n, so, bytemode)
                pushbytes!(out, p + so, w)
                i = so + w
            end
            (which > 0 && seen ≥ which) && break
            i > n && break
            so, eo = search(re, s, i)
            so < 0 && break
        end
        i < n && pushbytes!(out, p + i, n - i)
    end
    return (String(out), made)
end

function dosub!(I::Interp{N}, o::Op{N}, all::Bool)::Value{N} where {N}
    args = o.args
    re = evregex(I, args[1])
    text = evs(I, args[2])
    if length(args) == 2
        s = tostr(I, fieldvalue(I, 0))
        new, k = substitute(I, re, s, replacement(I, text, false), all ? 0 : 1)
        k > 0 && setfield!(I, 0, string_(N, new))
        return number(N, k)
    end
    x = args[3]
    k = x.op
    if k == OP_INDEX                        # the subscript is evaluated once
        key, sub = evkey(I, x.b)
        A = getarray!(I, x.a)
        if A.special ≠ 0
            v = element(I, A, key, sub)
        else
            vec, i = lookup(A, key, sub, true)
            v = vec[i]
            v.tag == T_ARRAY && elementisarray(I, A, key, sub)
        end
        new, made = substitute(I, re, tostr(I, v), replacement(I, text, false), all ? 0 : 1)
        if made > 0
            v = substituted(v, new)
            if A.special ≠ 0
                assignelement!(I, A, key, sub, v)
            else
                vec, i = lookup(A, key, sub, true)
                vec[i] = v
            end
        elseif v.tag == T_NEW
            vec, i = lookup(A, key, sub, true)
            vec[i].tag == T_NEW && (vec[i] = uninit(N))
        end
        return number(N, made)
    elseif k == OP_FIELD || k == OP_FIELDC
        j = k == OP_FIELDC ? x.i : evint(I, x.a)
        v = fieldvalue(I, j)
        new, made = substitute(I, re, tostr(I, v), replacement(I, text, false), all ? 0 : 1)
        made > 0 && setfield!(I, j, substituted(v, new))
        return number(N, made)
    end
    v = ev(I, x)
    new, made = substitute(I, re, tostr(I, v), replacement(I, text, false), all ? 0 : 1)
    made > 0 && k ∈ (OP_VAR, OP_LVAR, OP_SVAR) && assign!(I, x, substituted(v, new))
    return number(N, made)
end
substituted(v::Value{N}, s::String) where {N} = v.tag == T_REGEX ? Value{N}(T_REGEX, numzero(N), RegexSlot(s)) : string_(N, s)

function dogensub(I::Interp{N}, o::Op{N}) where {N}
    args = o.args
    re = evregex(I, args[1])
    text = evs(I, args[2])
    how = settle(I, ev(I, args[3]))
    which = 0
    if !(how.tag == T_STR && startswith(how.obj::String, r"[gG]"))
        x = Float64(tonum(I, how))
        which = x < 1 || isnan(x) ? 1 : x < 9.0e18 ? unsafe_trunc(Int, x) : typemax(Int)
        x ≤ 0 && warn(I, "gensub: third argument `$(tostr(I, how))' treated as 1")
    end
    s = length(args) == 4 ? evs(I, args[4]) : tostr(I, fieldvalue(I, 0))
    return string_(N, substitute(I, re, s, replacement(I, text, true), which)[1])
end

function domatch!(I::Interp{N}, o::Op{N}) where {N}
    args = o.args
    s = evs(I, args[1])
    re = evregex(I, args[2])
    A = nothing
    if length(args) == 3
        A = arrayargument!(I, args[3], "match: third argument is not an array")
        checktable(I, A, "match", "third")
        empty!(A)
    end
    so, eo = search(re, s, 0)
    start, len = 0, -1
    if so ≥ 0
        checktext(I, s)
        start = charindex(I, s, so) + 1
        len = GC.@preserve s charcount(pointer(s) + so, eo - so, I.opts.bytemode)
        if A ≢ nothing
            caps = captures(re, s, so, eo)
            for g ∈ 0:length(caps)÷2-1
                a, b = caps[2g+1], caps[2g+2]
                a < 0 && continue
                setelement!(A, g, input(N, slice(s, a, b)))
                setelement!(A, string(g, I.subsep, "start"), number(N, charindex(I, s, a) + 1))
                setelement!(A, string(g, I.subsep, "length"),
                            number(N, GC.@preserve s charcount(pointer(s) + a, b - a, I.opts.bytemode)))
            end
        end
    end
    I.special[S_RSTART].val = number(N, start)
    I.special[S_RLENGTH].val = number(N, len)
    return number(N, start)
end

# ----------------------------------------------------------------------------
# numbers

function mathvalue(I::Interp{Float64}, id::Int, x::Float64)
    y = if id == B_int
        trunc(x)
    elseif id == B_sqrt
        x < 0 && warn(I, "sqrt: received negative argument $(numtext(I.locale, x))")
        x < 0 ? NEGNAN : sqrt(x)
    elseif id == B_exp
        r = exp(x)
        if isfinite(x) && (isinf(r) || r == 0)
            warn(I, "exp: argument $(numtext(I.locale, x)) is out of range")
        end
        r
    elseif id == B_log
        x < 0 && warn(I, "log: received negative argument $(numtext(I.locale, x))")
        x < 0 ? NEGNAN : log(x)
    elseif isinf(x)
        NEGNAN
    else
        id == B_sin ? sin(x) : cos(x)
    end
    return number(Float64, y)
end
arctangent(::Interp{Float64}, y::Float64, x::Float64) = number(Float64, atan(y, x))

function random(I::Interp{Float64})
    I.random ≡ nothing && (I.random = Random(1))
    return I.random::Random
end
uniform!(I::Interp{Float64}) = uniform!(random(I))

function dosrand!(I::Interp{Float64}, x)
    old = I.seed
    k = x ≡ nothing ? floor(Int, time()) :
        -9.223372036854775808e18 ≤ x < 9.223372036854775808e18 ? unsafe_trunc(Int, x) : typemin(Int)
    I.seed = Float64(k)
    seed!(random(I), k)
    return number(Float64, old)
end

function bitfunction(I::Interp{Float64}, id::Int, x::Vector{Float64})
    name = BUILTINNAMES[id]
    if id == B_compl
        v = x[1]
        v < 0 && fatal(I, "compl($(sixdigits(v))): negative value is not allowed")
        return number(Float64, cutinteger(~touint(v)))
    elseif id == B_lshift || id == B_rshift
        (x[1] < 0 || x[2] < 0) && fatal(I, "$name($(sixdigits(x[1])), $(sixdigits(x[2]))): negative values are not allowed")
        a, k = touint(x[1]), touint(x[2]) & 0x3f    # as the processor does it
        return number(Float64, cutinteger(id == B_lshift ? a << k : a >> k))
    end
    length(x) < 2 && fatal(I, "$name: called with less than two arguments")
    r = zero(UInt64)
    for (i, v) ∈ enumerate(x)
        v < 0 && fatal(I, "$name: argument $i negative value $(numtext(I.locale, v)) is not allowed")
        u = touint(v)
        r = i == 1 ? u : id == B_and ? r & u : id == B_or ? r | u : r ⊻ u
    end
    return number(Float64, cutinteger(r))
end
touint(x::Float64) = x < 1.8446744073709552e19 ? unsafe_trunc(UInt64, x) : 0x0000000000000000
sixdigits(x::Float64) = isfinite(x) ? (x < 0 ? "-" : "") * String(fixeddigits(abs(x), 6)) : nanstring(x)[2:end]

"An integer with more bits than a floating point number can hold loses the highest ones."
function cutinteger(u::UInt64)
    bits = 64 - leading_zeros(u) - trailing_zeros(u)
    if u ≠ 0 && bits > 53
        u &= (UInt64(1) << (trailing_zeros(u) + 53)) - 1
    end
    return Float64(u)
end

function dostrtonum(I::Interp{Float64}, v::Value{Float64})
    v = settle(I, v)
    isnumber(v) && v.tag ≠ T_STRNUM && return number(Float64, v.num)
    s = tostr(I, v)
    n = ncodeunits(s)
    x = GC.@preserve s begin
        p = pointer(s)
        numberbase(p, 0, n) ≠ 10 ? nondecimal(p, 0, n)[1] : parsenum(s, I.mode)[1]
    end
    return number(Float64, x)
end

# ----------------------------------------------------------------------------
# time

function dostrftime(I::Interp{N}, o::Op{N}) where {N}
    args = o.args
    n = length(args)
    if n > 0
        format = evs(I, args[1])
    else
        P = I.special[S_PROCINFO].val
        v = P.tag == T_ARRAY ? getelement(P.obj::AwkArray{N}, "strftime") : nothing
        format = v ≡ nothing ? "%a %b %e %H:%M:%S %Z %Y" : tostr(I, v)
    end
    t = n ≥ 2 ? Float64(evn(I, args[2])) : floor(time())
    utc = n == 3 && evb(I, args[3])
    isempty(format) && return string_(N, "")
    -9.2e18 < t < 9.2e18 || return string_(N, "")
    return string_(N, formattime(clock(I), format, unsafe_trunc(Int, t), utc))
end

"Local time according to `ENVIRON[\"TZ\"]`, which the program can change."
function clock(I::Interp{N}) where {N}
    v = I.special[S_ENVIRON].val
    if I.opts.traditional || v.tag ≠ T_ARRAY
        name = get(I.world.env, "TZ", nothing)
    else
        x = getelement(v.obj::AwkArray{N}, "TZ")
        name = x ≡ nothing || x.tag == T_ARRAY ? nothing : tostr(I, x)
    end
    I.clock ≡ nothing && (I.clock = Clock(I.world.env))
    K = I.clock::Clock
    if name ≠ K.name
        K.zone = readzone(name, get(I.world.env, "TZDIR", ""))
        K.name = name
    end
    return K
end

# ----------------------------------------------------------------------------
# types

"The kind of value of a node, without changing it."
function typename(I::Interp{N}, o::Op{N})::String where {N}
    k = o.op
    if k == OP_VAR || k == OP_LVAR || k == OP_SVAR
        c = k == OP_LVAR ? localcell(I, o.i) : o.cell
        v = resolve(c.val)
        (k == OP_SVAR && v.tag ≠ T_ARRAY) && (v = readspecial(I, o.i % UInt8))
    elseif k == OP_INDEX
        key, s = evkey(I, o.b)
        A = getarray!(I, o.a)
        if A.special ≠ 0
            v = elementargument(I, A, key, s)
            v.tag == T_REF && (v = untyped(N))
            A.special == S_SYMTAB && v.tag == T_UNINIT && I.globals[keytext(key, s)].val.tag == T_NEW && (v = untyped(N))
        else
            vec, i = lookup(A, key, s, true)
            v = vec[i]
        end
    elseif k == OP_REGEXARG
        return "number"
    elseif k == OP_CONST
        v = o.val
    else
        v = ev(I, o)
    end
    return kindname(I, v)
end
function kindname(I::Interp{N}, v::Value{N}) where {N}
    v = settle(I, v)
    t = v.tag
    return t == T_ARRAY ? "array" : t == T_NUM ? "number" : t == T_STR || t == T_INTKEY || t == T_BUF ? "string" :
           t == T_STRNUM ? "strnum" : t == T_REGEX ? "regexp" : t == T_BOOL ? "number|bool" :
           t == T_NEW ? "untyped" : "unassigned"
end

function dotypeof!(I::Interp{N}, o::Op{N}) where {N}
    args = o.args
    B = length(args) == 2 ? arrayargument!(I, args[2], "typeof: second argument is not an array") : nothing
    B ≡ nothing || empty!(B)
    kind = typename(I, args[1])
    if B ≢ nothing
        if kind == "array"
            A = getarray!(I, args[1])
            setelement!(B, "array_type", string_(N, arraykind(I, A)))
        elseif kind ∉ ("untyped", "unassigned")
            setelement!(B, "flags", string_(N, kind == "string" ? "MALLOC|STRING|STRCUR" : kind == "strnum" ? "MALLOC|STRCUR|NUMCUR|NUMBER" :
                kind == "regexp" ? "MALLOC|STRCUR|REGEX" : "MALLOC|NUMCUR|NUMBER"))
        end
    end
    return string_(N, kind)
end

"What gawk would say about how the elements of an array are stored."
function arraykind(I::Interp, A::AwkArray)
    keys = indices(A)
    isempty(keys) && return "null"
    all(k -> k.tag == T_INTKEY, keys) || return "str"
    return all(k -> tonum(I, k) < 0, keys) ? "int" : "cint"
end

# ----------------------------------------------------------------------------
# files and commands

function doclose!(I::Interp{N}, o::Op{N}) where {N}
    name = evs(I, o.args[1])
    how = CLOSE_BOTH
    if length(o.args) == 2
        word = lowercase(evs(I, o.args[2]))
        how = word == "to" ? CLOSE_TO : word == "from" ? CLOSE_FROM : fatal(I, "close: second argument must be `to' or `from'")
    end
    S = findstream(I, name)
    if S ≡ nothing
        I.opts.lint && lint(I, "close: `$name' is not an open file, pipe or co-process")
        seterrno!(I, 0, "close of redirection that was never opened")
        return -1
    end
    if how ≠ CLOSE_BOTH && S.kind ≠ O_TWOWAY
        I.opts.lint && lint(I, "close: redirection `$name' not opened with `|&', second argument ignored")
        how = CLOSE_BOTH
    end
    flushout(I)
    status = closestream!(I, S, how)
    return I.opts.posix ? 0 : status
end

function dosystem!(I::Interp, command::String)
    I.opts.sandbox && fatal(I, "'system' function not allowed in sandbox mode")
    flushall(I)
    isempty(command) && return 0
    job = startcommand(I, command, I.world.stdin, I.world.stdout)
    status = waitcommand(job)
    I.opts.posix && return status < 256 ? 256 * status : status - 256
    I.opts.traditional && return status < 256 ? status : (status - 256) / 256
    return status
end

function dofflush!(I::Interp, name::Union{Nothing,String})
    (name ≡ nothing || isempty(name)) && return flushall(I)
    if name == "/dev/stdout"
        flushout(I)
        return 0
    elseif name == "/dev/stderr"
        return 0
    end
    S = findstream(I, name)
    if S ≡ nothing
        warn(I, "fflush: `$name' is not an open file, pipe or co-process")
        return -1
    elseif S.out ≡ nothing
        warn(I, S.kind == O_TWOWAY ? "fflush: cannot flush: two-way pipe `$name' has closed write end" :
                "fflush: cannot flush: $(S.kind == I_PIPE ? "pipe" : "file") `$name' opened for reading, not writing")
        return -1
    end
    try
        flushwriter!(S.out)
    catch e
        e isa InterruptException && rethrow()
        n = errornumber(e)
        isnonfatal(I, name) || fatal(I, "fflush: cannot flush file `$name': $(errortext(n))")
        seterrno!(I, n)
        return -1
    end
    return 0
end

# ----------------------------------------------------------------------------
# indirect calls

"`@f(...)` where the value of `f` names a built-in function."
function indirectbuiltin(I::Interp{N}, name::String, o::Op{N}) where {N}
    args = o.args
    n = length(args)
    if name == "sub" || name == "gsub"
        n == 2 || fatal(I, "$name: can be called indirectly only with two arguments")
    elseif name == "gensub"
        3 ≤ n ≤ 4 || fatal(I, "indirect call to gensub requires three or four arguments")
    elseif name == "match"
        2 ≤ n ≤ 3 || fatal(I, "indirect call to match requires two or three arguments")
    elseif name == "split" || name == "patsplit"
        2 ≤ n ≤ 4 || fatal(I, "indirect call to $name requires two to four arguments")
    else
        lo, hi = name == "length" ? (1, 1) : BUILTINS[name]
        lo ≤ n ≤ hi || name ∈ ("close", "sprintf") || fatal(I, "$name: called with $n arguments")
        name == "close" && n > 2 && return number(N, -1)
    end
    x = Op{N}(OP_BUILTIN, o.line)
    x.i = BUILTINID[name]
    for a ∈ args
        plain = a.op ∈ (OP_VAR, OP_LVAR, OP_SVAR, OP_INDEX)
        push!(x.args, plain ? a : constarg(ev(I, a)))
    end
    return evbuiltin(I, x)
end
