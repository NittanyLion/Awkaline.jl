# Executing a program.
#
# An expression can be evaluated in four ways: `ev` gives a value, `evn` a number,
# `evs` a string and `evb` a truth value. Each kind of node has one of these as its
# natural result; the others convert it. `exec` carries out a statement.

# ----------------------------------------------------------------------------
# arithmetic

@inline modulo(x::Float64, y::Float64) = rem(x, y)

"`x^y` as awk computes it: by multiplication when `y` is an integer."
function power(x::Float64, y::Float64)
    if trunc(y) == y && abs(y) < 9.0e18
        k = unsafe_trunc(Int, y)
        k == 0 && return 1.0
        p = intpower(x, abs(k))
        return k > 0 ? p : 1.0 / p
    end
    x < 0 && isfinite(y) && isfinite(x) && return NEGNAN
    return x^y
end
function intpower(x::Float64, k::Int)
    m = 1.0
    while k > 1
        isodd(k) && (m *= x)
        x *= x
        k ÷= 2
    end
    return m * x
end

@inline function arith(::Interp{Float64}, op::Int32, x::Float64, y::Float64)
    return op == OP_ADD ? x + y : op == OP_SUB ? x - y : op == OP_MUL ? x * y :
           op == OP_DIV ? x / y : op == OP_MOD ? modulo(x, y) : power(x, y)
end

@inline negate(::Interp{Float64}, x::Float64) = -x
@inline plus(::Interp{Float64}, x::Float64) = x

@noinline divbyzero(I::Interp, what::String = "") = fatal(I, "division by zero attempted" * what)
@noinline zerodivision(I::Interp{Float64}, op::Int32, assign::Bool, x::Float64, y::Float64) =
    divbyzero(I, assign ? (op == OP_DIV ? " in `/='" : " in `%='") : op == OP_DIV ? "" : " in `%'")

# ----------------------------------------------------------------------------
# variables

@inline localcell(I::Interp{N}, k::Int) where {N} = @inbounds I.stack[I.base+k]

"The value of a variable used as a scalar."
@inline function readcell(I::Interp{N}, c::Cell{N}) where {N}
    v = c.val
    T_NUM ≤ v.tag ≤ T_BOOL && return v
    return readcellslow(I, c)
end
@noinline function readcellslow(I::Interp{N}, c::Cell{N})::Value{N} where {N}
    t = c.val.tag
    if t == T_UNINIT
        I.opts.lint && c.val.obj ≢ nothing && lintvariable(I, c)
    elseif t == T_BUF
        c.val = string_(N, tostring(c.val.obj::StringBuffer))
    elseif t == T_ARRAY
        fatal(I, "attempt to use array `$(arrayname(I, c))' in a scalar context")
    elseif t == T_REF
        I.opts.lint && lintvariable(I, c)
        scalarref!(I, c)
        c.val = uninit(N)
    else
        I.opts.lint && lintvariable(I, c)
        c.val = uninit(N)
    end
    return c.val
end

"A parameter is used as a scalar: the caller's variable cannot become an array any more."
function scalarref!(I::Interp{N}, c::Cell{N}) where {N}
    v = resolve(c.val)
    if v.tag == T_ARRAY
        fatal(I, "attempt to use array `$(arrayname(I, c))' in a scalar context")
    elseif v.tag == T_NEW
        setreferred!(c.val, uninit(N))
    end
    return
end
function setreferred!(ref::Value{N}, v::Value{N}) where {N}
    r = ref.obj
    if r isa Cell{N}
        r.val.tag == T_REF ? setreferred!(r.val, v) : (r.val = v)
    else
        e = r::ElemRef{N}
        vec, i = locate(e.array, e.k, e.s, true)
        vec[i] = v
    end
    return
end

@inline function setcell!(I::Interp{N}, c::Cell{N}, v::Value{N}) where {N}
    c.val.tag ≥ T_ARRAY && checkcell(I, c)
    c.val = v
    return
end
@noinline function checkcell(I::Interp, c::Cell)
    c.val.tag == T_ARRAY && fatal(I, "attempt to use array `$(arrayname(I, c))' in a scalar context")
    c.val.tag == T_REF && scalarref!(I, c)
    return
end

"The array that the node names; a variable without a value becomes an array."
function getarray!(I::Interp{N}, o::Op{N})::AwkArray{N} where {N}
    k = o.op
    if k == OP_VAR || k == OP_SVAR
        c = o.cell
        c.val.tag == T_ARRAY && return c.val.obj::AwkArray{N}
        return makearray!(I, c, false, o)
    elseif k == OP_LVAR
        c = localcell(I, o.i)
        c.val.tag == T_ARRAY && return c.val.obj::AwkArray{N}
        return makearray!(I, c, true, o)
    elseif k == OP_INDEX
        k_, s = evkey(I, o.b)
        A = getarray!(I, o.a)
        I.opts.lint && lintelement(I, A, k_, s, true)
        A.special ≠ 0 && return specialarray(I, A, k_, s)
        vec, i = lookup(A, k_, s, true)
        v = vec[i]
        v.tag == T_ARRAY && return v.obj::AwkArray{N}
        name = k_ ≠ NOINT ? intstring(k_) : s
        v.tag == T_NEW || fatal(I, "attempt to use scalar `$(fullname(A))[\"$name\"]' as an array")
        B = AwkArray{N}(name)
        B.parent = A
        vec[i] = Value{N}(T_ARRAY, numzero(N), B)
        return B
    elseif k == OP_CONST && o.val.tag == T_ARRAY        # an argument passed on
        return o.val.obj::AwkArray{N}
    end
    ev(I, o)
    fatal(I, "attempt to use a scalar value as array")
end

@noinline function makearray!(I::Interp{N}, c::Cell{N}, isparam::Bool, o::Op{N}) where {N}
    v = c.val
    if v.tag == T_NEW
        A = AwkArray{N}(isparam ? o.obj::String : c.name)
        c.val = Value{N}(T_ARRAY, numzero(N), A)
        return A
    elseif v.tag == T_REF
        r = resolve(v)
        if r.tag == T_NEW
            t = v.obj
            while t isa Cell{N} && t.val.tag == T_REF
                t = t.val.obj
            end
            if t isa Cell{N}
                A = AwkArray{N}(t.name)
                for j ∈ length(I.active):-1:1           # an array that is local to a caller
                    for i ∈ eachindex(I.active[j].params)
                        I.stack[I.bases[j]+i] ≡ t && (A = AwkArray{N}(I.active[j].params[i]); @goto named)
                    end
                end
                @label named
            else
                e = t::ElemRef{N}
                A = AwkArray{N}(e.k ≠ NOINT ? intstring(e.k) : e.s)
                A.parent = e.array
            end
            r = Value{N}(T_ARRAY, numzero(N), A)
            setreferred!(v, r)
        end
        if r.tag == T_ARRAY
            c.val = r
            return r.obj::AwkArray{N}
        end
    end
    name = isparam ? o.obj::String : c.name
    fatal(I, "attempt to use scalar $(isparam ? "parameter " : "")`$name' as an array")
end

"Like `locate`, for any array."
@inline function lookup(A::AwkArray{N}, k::Int, s::String, create::Bool) where {N}
    A.stringsonly && k ≠ NOINT && return locate(A, NOINT, intstring(k), create)
    return locate(A, k, s, create)
end

"The index that a value gives, as an integer or, with `NOINT`, as a string."
@inline function valuekey(I::Interp{N}, v::Value{N})::Tuple{Int,String} where {N}
    t = v.tag
    if t == T_NUM && N ≡ Float64
        x = v.num
        trunc(x) == x && -2147483648.0 ≤ x ≤ 2147483647.0 && return (unsafe_trunc(Int, x), "")
    elseif t == T_INTKEY
        return (keyint(v), "")
    end
    s = tostr(I, v)
    return (canonicalint(s), s)
end

function evkey(I::Interp{N}, o::Op{N})::Tuple{Int,String} where {N}
    if o.op == OP_CONST
        return o.i ≠ NOINT ? (o.i, "") : valuekey(I, o.val)
    elseif o.op == OP_FIELDC && 0 < o.i ≤ I.parsed && @inbounds(I.fields[o.i].tag) == T_ABSENT
        r = I.record
        a = I.starts[o.i]
        k = GC.@preserve r canonicalint(pointer(r) + a, I.stops[o.i] - a)
        k ≠ NOINT && return (k, "")
    end
    return valuekey(I, ev(I, o))
end

"Assign to a variable, element or field."
function assign!(I::Interp{N}, lhs::Op{N}, v::Value{N}) where {N}
    k = lhs.op
    if k == OP_VAR
        setcell!(I, lhs.cell, v)
    elseif k == OP_LVAR
        setcell!(I, localcell(I, lhs.i), v)
    elseif k == OP_INDEX
        key, s = evkey(I, lhs.b)
        A = getarray!(I, lhs.a)
        I.opts.lint && lintelement(I, A, key, s, false)
        A.special ≠ 0 && return assignelement!(I, A, key, s, v)
        vec, i = lookup(A, key, s, true)
        @inbounds vec[i].tag == T_ARRAY && elementisarray(I, A, key, s)
        @inbounds vec[i] = v
    elseif k == OP_FIELDC
        setfield!(I, lhs.i, v)
    elseif k == OP_FIELD
        setfield!(I, toint(I, evn(I, lhs.a)), v)
    elseif k == OP_SVAR
        setspecial!(I, lhs.i % UInt8, v)
    end
    return
end
@noinline elementisarray(I::Interp, A::AwkArray, k::Int, s::String) =
    fatal(I, "attempt to use array `$(fullname(A))[\"$(k ≠ NOINT ? intstring(k) : s)\"]' in a scalar context")

"""
Combine a variable, element or field with the number `x`; returns its old and its new
value. This is used for `+=` and the like and for `++` and `--`.
"""
function update!(I::Interp{N}, lhs::Op{N}, op::Int32, x::N)::Tuple{N,N} where {N}
    k = lhs.op
    if k == OP_VAR || k == OP_LVAR
        c = k == OP_VAR ? lhs.cell : localcell(I, lhs.i)
        old = tonum(I, readcell(I, c))
        new = combine(I, op, old, x)
        c.val = number(N, new)
        return (old, new)
    elseif k == OP_INDEX
        key, s = evkey(I, lhs.b)
        A = getarray!(I, lhs.a)
        I.opts.lint && lintelement(I, A, key, s, true)
        if A.special ≠ 0
            old = tonum(I, element(I, A, key, s))
            new = combine(I, op, old, x)
            assignelement!(I, A, key, s, number(N, new))
            return (old, new)
        end
        vec, i = lookup(A, key, s, true)
        v = @inbounds vec[i]
        v.tag == T_ARRAY && elementisarray(I, A, key, s)
        old = tonum(I, v)
        new = combine(I, op, old, x)
        @inbounds vec[i] = number(N, new)
        return (old, new)
    elseif k == OP_FIELDC || k == OP_FIELD
        j = k == OP_FIELDC ? lhs.i : toint(I, evn(I, lhs.a))
        old = tonum(I, fieldvalue(I, j))
        new = combine(I, op, old, x)
        setfield!(I, j, number(N, new))
        return (old, new)
    end
    old = tonum(I, readspecial(I, lhs.i % UInt8))
    new = combine(I, op, old, x)
    setspecial!(I, lhs.i % UInt8, number(N, new))
    return (old, new)
end
@inline function combine(I::Interp{N}, op::Int32, a::N, b::N)::N where {N}
    if op == OP_DIV || op == OP_MOD
        iszero(b) && zerodivision(I, op, true, a, b)
    end
    return arith(I, op, a, b)
end

# ----------------------------------------------------------------------------
# expressions

"Evaluate an expression that gives a number."
function evn(I::Interp{N}, o::Op{N})::N where {N}
    k = o.op
    if k == OP_CONST
        return tonum(I, o.val)
    elseif k == OP_LVAR
        return tonum(I, readcell(I, localcell(I, o.i)))
    elseif k == OP_VAR
        return tonum(I, readcell(I, o.cell))
    elseif k == OP_ADD
        a = evn(I, o.a)
        return arith(I, OP_ADD, a, evn(I, o.b))
    elseif k == OP_SUB
        a = evn(I, o.a)
        return arith(I, OP_SUB, a, evn(I, o.b))
    elseif k == OP_MUL
        a = evn(I, o.a)
        return arith(I, OP_MUL, a, evn(I, o.b))
    elseif k == OP_DIV
        a = evn(I, o.a)
        b = evn(I, o.b)
        iszero(b) && (I.line = o.line; zerodivision(I, OP_DIV, false, a, b))
        return arith(I, OP_DIV, a, b)
    elseif k == OP_MOD
        a = evn(I, o.a)
        b = evn(I, o.b)
        iszero(b) && (I.line = o.line; zerodivision(I, OP_MOD, false, a, b))
        return arith(I, OP_MOD, a, b)
    elseif k == OP_POW
        a = evn(I, o.a)
        return arith(I, OP_POW, a, evn(I, o.b))
    elseif k == OP_NEG
        return negate(I, evn(I, o.a))
    elseif k == OP_POS
        return plus(I, evn(I, o.a))
    elseif k == OP_FIELDC
        return fieldnumber(I, o.i)
    elseif k == OP_FIELD
        return fieldnumber(I, toint(I, evn(I, o.a)))
    elseif k == OP_INCR
        return update!(I, o.a, OP_ADD, mknum(N, o.i))[2]
    elseif k == OP_POSTINC
        return update!(I, o.a, OP_ADD, mknum(N, o.i))[1]
    elseif k == OP_OPASSIGN
        b = evn(I, o.b)
        return update!(I, o.a, o.i % Int32, b)[2]
    elseif OP_GETLINE ≤ k ≤ OP_GETCOPROC
        return mknum(N, evgetline(I, o))
    elseif k < OP_LASTTRUTH
        return mknum(N, evb(I, o))
    end
    return tonum(I, ev(I, o))
end

"Evaluate an expression as a condition."
function evb(I::Interp{N}, o::Op{N})::Bool where {N}
    k = o.op
    if k == OP_REL
        return evrelation(I, o)
    elseif k == OP_MATCHREC
        I.recok || rebuild!(I)
        return matches(getregex(I, o.obj::RegexSlot), I.recok && I.rec.obj ≡ I.record ? I.record : tostr(I, I.rec))
    elseif k == OP_AND
        return evb(I, o.a) && evb(I, o.b)
    elseif k == OP_OR
        return evb(I, o.a) || evb(I, o.b)
    elseif k == OP_NOT
        return !evb(I, o.a)
    elseif k == OP_MATCH
        return evmatch(I, o)
    elseif k == OP_IN
        key, s = evkey(I, o.b)
        A = getarray!(I, o.a)
        A.special ≠ 0 && return haselement(I, A, key, s)
        return lookup(A, key, s, false)[2] ≠ 0
    elseif k < OP_LASTNUM
        return !iszero(evn(I, o))
    end
    return truthy(I, ev(I, o))
end

function evrelation(I::Interp{N}, o::Op{N})::Bool where {N}
    l, r = o.a, o.b
    if N ≡ Float64 && l.op == OP_FIELDC && r.op == OP_CONST && l.i > 0
        # compare the text of the record in place
        k = l.i
        k > I.parsed && I.nf < 0 && splitrecord!(I, k)
        if k ≤ I.parsed && @inbounds(I.fields[k].tag) == T_ABSENT && !I.icase
            s = I.record
            a = I.starts[k]
            n = I.stops[k] - a
            if r.val.tag == T_NUM
                x, isnum = GC.@preserve s parsenum(pointer(s) + a, n, I.mode)
                isnum && return relation(o.i, x, r.val.num)
            elseif r.val.tag == T_STR && (o.i == R_EQ || o.i == R_NE)
                t = r.val.obj::String
                same = n == ncodeunits(t) && GC.@preserve s t samebytes(pointer(s) + a, pointer(t), n)
                return same == (o.i == R_EQ)
            end
        end
    end
    x = ev(I, l)
    return compare(I, x, ev(I, r), o.i)
end

@inline function samebytes(p::Ptr{UInt8}, q::Ptr{UInt8}, n::Int)
    for i ∈ 1:n
        unsafe_load(p, i) == unsafe_load(q, i) || return false
    end
    return true
end

function evmatch(I::Interp{N}, o::Op{N})::Bool where {N}
    if o.a.op == OP_FIELDC && o.b.op == OP_REGEXARG && o.a.i > 0
        k = o.a.i
        k > I.parsed && I.nf < 0 && splitrecord!(I, k)
        if k ≤ I.parsed && @inbounds(I.fields[k].tag) == T_ABSENT
            s = I.record
            a = I.starts[k]
            re = getregex(I, o.b.obj::RegexSlot)
            return GC.@preserve s matches(re, pointer(s) + a, I.stops[k] - a)
        end
    end
    s = evs(I, o.a)
    return matches(evregex(I, o.b), s)
end

"The regular expression that an argument gives."
function evregex(I::Interp{N}, o::Op{N}) where {N}
    o.op == OP_REGEXARG && return getregex(I, o.obj::RegexSlot)
    v = ev(I, o)
    return getregex(I, valueslot(I, o, v))
end
function valueslot(I::Interp{N}, o::Op{N}, v::Value{N})::RegexSlot where {N}
    v.tag == T_REGEX && return v.obj::RegexSlot
    s = tostr(I, v)
    old = o.op == OP_LVAR || o.op == OP_CALL || o.op == OP_INDIRECT || o.op == OP_CONCAT ? nothing : o.obj
    old isa RegexSlot && old.text == s && return old
    slot = regexslot(I, s)
    (o.op == OP_VAR || o.op == OP_INDEX || o.op == OP_CONST && !(o.obj isa String)) && (o.obj = slot)
    return slot
end

"Evaluate an expression that gives a string."
function evs(I::Interp{N}, o::Op{N})::String where {N}
    k = o.op
    if k == OP_CONST
        s = o.obj
        s isa String && return s
        return tostr(I, o.val)
    elseif k == OP_CONCAT
        return evconcat(I, o.args)
    elseif k == OP_JOIN
        return evjoin(I, o.args)
    elseif k == OP_INTL
        return translate(I, o.obj::String)
    end
    return tostr(I, ev(I, o))
end

function evconcat(I::Interp{N}, args::Vector{Op{N}}) where {N}
    n = length(args)
    if n == 2
        a = evs(I, @inbounds args[1])
        b = evs(I, @inbounds args[2])
        na, nb = ncodeunits(a), ncodeunits(b)
        nb == 0 && return a
        na == 0 && return b
        out = Base._string_n(na + nb)
        GC.@preserve a b out begin
            p = pointer(out)
            unsafe_copyto!(p, pointer(a), na)
            unsafe_copyto!(p + na, pointer(b), nb)
        end
        return out
    elseif n == 3
        a = evs(I, @inbounds args[1])
        b = evs(I, @inbounds args[2])
        c = evs(I, @inbounds args[3])
        na, nb, nc = ncodeunits(a), ncodeunits(b), ncodeunits(c)
        out = Base._string_n(na + nb + nc)
        GC.@preserve a b c out begin
            p = pointer(out)
            unsafe_copyto!(p, pointer(a), na)
            unsafe_copyto!(p + na, pointer(b), nb)
            unsafe_copyto!(p + na + nb, pointer(c), nc)
        end
        return out
    end
    parts = Vector{String}(undef, n)
    total = 0
    for i ∈ 1:n
        s = evs(I, @inbounds args[i])
        @inbounds parts[i] = s
        total += ncodeunits(s)
    end
    return joinparts(parts, "", total)
end

function joinparts(parts::Vector{String}, sep::String, total::Int)
    ns = ncodeunits(sep)
    out = Base._string_n(total + ns * (length(parts) - 1))
    GC.@preserve out sep begin
        p = pointer(out)
        for i ∈ eachindex(parts)
            if i > 1 && ns > 0
                unsafe_copyto!(p, pointer(sep), ns)
                p += ns
            end
            s = parts[i]
            m = ncodeunits(s)
            GC.@preserve s unsafe_copyto!(p, pointer(s), m)
            p += m
        end
    end
    return out
end

"Several subscripts as one index."
function evjoin(I::Interp{N}, args::Vector{Op{N}}) where {N}
    parts = Vector{String}(undef, length(args))
    total = 0
    for i ∈ eachindex(args)
        s = evs(I, args[i])
        parts[i] = s
        total += ncodeunits(s)
    end
    return joinparts(parts, I.subsep, total)
end

"Evaluate an expression; the result is always a scalar."
function ev(I::Interp{N}, o::Op{N})::Value{N} where {N}
    k = o.op
    if k == OP_CONST
        return o.val
    elseif k == OP_LVAR
        return readcell(I, localcell(I, o.i))
    elseif k == OP_VAR
        return readcell(I, o.cell)
    elseif k == OP_FIELDC
        return fieldvalue(I, o.i)
    elseif k == OP_FIELD
        return fieldvalue(I, toint(I, evn(I, o.a)))
    elseif k == OP_INDEX
        return evelement(I, o)
    elseif k == OP_ASSIGN
        v = ev(I, o.b)
        assign!(I, o.a, v)
        return o.a.op == OP_SVAR ? readspecial(I, o.a.i % UInt8) : v
    elseif k < OP_LASTNUM
        return number(N, evn(I, o))
    elseif k < OP_LASTTRUTH
        return truth(N, evb(I, o))
    elseif k < OP_LASTSTRING
        return string_(N, evs(I, o))
    elseif k == OP_COND
        return evb(I, o.a) ? ev(I, o.b) : ev(I, o.c)
    elseif k == OP_CALL
        return evcall(I, o)
    elseif k == OP_BUILTIN
        return evbuiltin(I, o)
    elseif k == OP_SVAR
        return readspecial(I, o.i % UInt8)
    elseif k == OP_APPEND
        appendvalue!(I, o)
        return ev(I, o.a)
    elseif k == OP_INDIRECT
        return evindirect(I, o)
    elseif k == OP_REGEXARG
        return truth(N, matches(getregex(I, o.obj::RegexSlot), tostr(I, fieldvalue(I, 0))))
    elseif k == OP_LINT
        return evlint(I, o)
    end
    error("cannot evaluate node $k")
end

function evelement(I::Interp{N}, o::Op{N})::Value{N} where {N}
    key, s = evkey(I, o.b)
    A = getarray!(I, o.a)
    I.opts.lint && lintelement(I, A, key, s, true)
    A.special ≠ 0 && return element(I, A, key, s)
    vec, i = lookup(A, key, s, true)
    v = @inbounds vec[i]
    v.tag ≤ T_BOOL && return v
    v.tag == T_ARRAY && elementisarray(I, A, key, s)
    o.i == 1 && (@inbounds vec[i] = uninit(N))
    return uninit(N)
end

"`s = s x`: long strings are extended in place."
function appendvalue!(I::Interp{N}, o::Op{N}) where {N}
    c = o.a.op == OP_VAR ? o.a.cell : localcell(I, o.a.i)
    v = c.val
    if v.tag == T_STR && ncodeunits(v.obj::String) ≥ 256
        s = v.obj::String
        v = Value{N}(T_BUF, numzero(N), StringBuffer(sizehint!(Vector{UInt8}(codeunits(s)), 2 * ncodeunits(s))))
    elseif v.tag ≠ T_BUF
        setcell!(I, c, string_(N, evconcat(I, o.b.args)))
        return
    end
    data = (v.obj::StringBuffer).data
    for x ∈ o.args
        pushstring!(data, evs(I, x))
    end
    c.val = v
    return
end

"Evaluate for the side effects only."
function evdrop(I::Interp{N}, o::Op{N}) where {N}
    k = o.op
    if k == OP_ASSIGN
        assign!(I, o.a, ev(I, o.b))
    elseif k == OP_INCR || k == OP_POSTINC
        update!(I, o.a, OP_ADD, mknum(N, o.i))
    elseif k == OP_OPASSIGN
        b = evn(I, o.b)
        update!(I, o.a, o.i % Int32, b)
    elseif k == OP_APPEND
        appendvalue!(I, o)
    elseif k < OP_LASTNUM
        evn(I, o)
    else
        ev(I, o)
    end
    return
end

# ----------------------------------------------------------------------------
# functions

"""
Evaluate an argument of a user function. Arrays are passed as they are; something of
which not even the type is known is passed by reference, as it may become an array.
"""
function evargument(I::Interp{N}, o::Op{N})::Value{N} where {N}
    k = o.op
    if k == OP_VAR || k == OP_LVAR || (k == OP_SVAR && o.cell.val.tag == T_ARRAY)
        c = k == OP_LVAR ? localcell(I, o.i) : o.cell
        v = c.val
        t = v.tag
        0x01 ≤ t ≤ T_BOOL && return v
        t == T_ARRAY && return v
        t == T_NEW && return Value{N}(T_REF, numzero(N), c)
        if t == T_REF
            r = resolve(v)
            r.tag == T_ARRAY && return r
            r.tag == T_NEW && return v
        end
        return readcell(I, c)
    elseif k == OP_INDEX
        key, s = evkey(I, o.b)
        A = getarray!(I, o.a)
        I.opts.lint && lintelement(I, A, key, s, true)
        A.special ≠ 0 && return elementargument(I, A, key, s)
        vec, i = lookup(A, key, s, true)
        v = @inbounds vec[i]
        v.tag == T_NEW || return v
        A.stringsonly && key ≠ NOINT && ((key, s) = (NOINT, intstring(key)))
        return Value{N}(T_REF, numzero(N), ElemRef{N}(A, key, s))
    end
    return ev(I, o)
end

@noinline function growstack!(I::Interp{N}, need::Int) where {N}
    while length(I.stack) < need
        push!(I.stack, Cell{N}(""))
    end
    return
end

"Call a user function; the value it returns is in `I.retval`."
function call!(I::Interp{N}, f::Func{N}, o::Op{N}, args::Vector{Op{N}})::Int where {N}
    np = length(f.params)
    na = length(args)
    base = I.top
    base + np > length(I.stack) && growstack!(I, base + np)
    I.top = base + np
    refs = false
    for j ∈ 1:min(na, np)
        v = evargument(I, @inbounds args[j])
        v.tag == T_REF && (refs = true)
        @inbounds I.stack[base+j].val = v
    end
    if na > np
        for j ∈ np+1:na
            evargument(I, args[j])
        end
        warn(I, "function `$(f.name)' called with more arguments than declared")
    end
    for j ∈ na+1:np
        @inbounds I.stack[base+j].val = untyped(N)
    end
    if refs                                 # evaluating later arguments may have settled the type
        for j ∈ 1:min(na, np)
            c = I.stack[base+j]
            if c.val.tag == T_REF
                r = resolve(c.val)
                r.tag == T_ARRAY ? (c.val = r) : r.tag == T_NEW || (c.val = uninit(N))
            end
        end
    end
    push!(I.calls, o)
    push!(I.active, f)
    push!(I.bases, base)
    savebase, savesrc, saveline = I.base, I.src, I.line
    I.base = base
    I.src = f.src
    f.count += 1
    isdefined(f, :body) || error("function without body")
    code = exec(I, f.body)
    code == X_RETURN || (I.retval = uninit(N))
    I.base = savebase
    I.src = savesrc
    I.line = saveline
    pop!(I.calls)
    pop!(I.active)
    pop!(I.bases)
    for j ∈ 1:np
        @inbounds I.stack[base+j].val = uninit(N)
    end
    I.top = base
    return code == X_RETURN ? X_NORMAL : code
end

function evcall(I::Interp{N}, o::Op{N})::Value{N} where {N}
    f = o.obj
    if !(f isa Func{N})
        v = callextension(I, f::String, o)
        v ≡ nothing || return v
        undefinedfunction(I, o)
    end
    code = call!(I, f, o, o.args)
    code == X_NORMAL || throw(Leave(code))
    return I.retval
end
@noinline undefinedfunction(I::Interp, o::Op) = (I.line = o.line; fatal(I, "function `$(o.obj)' not defined"))

"`@f(...)`: call the function whose name is the value of `f`."
function evindirect(I::Interp{N}, o::Op{N})::Value{N} where {N}
    v = o.a.op == OP_LVAR ? localcell(I, o.a.i).val : o.a.cell.val
    v.tag == T_REF && (v = resolve(v))
    v.tag == T_ARRAY && fatal(I, "indirect function call requires a simple scalar value")
    name = tostr(I, ev(I, o.a))
    startswith(name, "awk::") && (name = String(chopprefix(name, "awk::")))
    f = get(I.funcs, name, nothing)
    if f ≢ nothing
        code = call!(I, f, o, o.args)
        code == X_NORMAL || throw(Leave(code))
        return I.retval
    end
    ext = callextension(I, name, o)
    ext ≡ nothing || return ext
    if haskey(BUILTINID, name) && !(I.opts.traditional && name ∈ EXTENSIONS)
        return indirectbuiltin(I, name, o)
    end
    fatal(I, "function called indirectly through `$(o.obj)' does not exist")
end

# ----------------------------------------------------------------------------
# statements

"Carry out a statement; the result tells how to go on."
function exec(I::Interp{N}, o::Op{N})::Int where {N}
    k = o.op
    I.line = o.line
    o.count += 1
    if k == OP_EXPR
        x = o.a
        if x.op == OP_CALL && x.obj isa Func{N}
            return call!(I, x.obj::Func{N}, x, x.args)
        end
        evdrop(I, x)
        return X_NORMAL
    elseif k == OP_BLOCK
        for s ∈ o.args
            r = exec(I, s)
            r == X_NORMAL || return r
        end
        return X_NORMAL
    elseif k == OP_IF
        if evb(I, o.a)
            return exec(I, o.b)
        end
        return o.i == 3 ? exec(I, o.c) : X_NORMAL
    elseif k == OP_PRINT
        execprint(I, o)
        return X_NORMAL
    elseif k == OP_PRINTF
        execprintf(I, o)
        return X_NORMAL
    elseif k == OP_WHILE
        while evb(I, o.a)
            r = exec(I, o.b)
            if r ≠ X_NORMAL && r ≠ X_CONTINUE
                r == X_BREAK && break
                return r
            end
            I.line = o.line
            GC.safepoint()
        end
        return X_NORMAL
    elseif k == OP_FOR
        exec(I, @inbounds o.args[1])
        I.line = o.line
        while o.i == 0 || evb(I, o.a)
            r = exec(I, o.b)
            if r ≠ X_NORMAL && r ≠ X_CONTINUE
                r == X_BREAK && break
                return r
            end
            exec(I, @inbounds o.args[2])
            I.line = o.line
            GC.safepoint()
        end
        return X_NORMAL
    elseif k == OP_DO
        while true
            r = exec(I, o.b)
            if r ≠ X_NORMAL && r ≠ X_CONTINUE
                r == X_BREAK && break
                return r
            end
            I.line = o.line
            GC.safepoint()
            evb(I, o.a) || break
        end
        return X_NORMAL
    elseif k == OP_FORIN
        return execforin(I, o)
    elseif k == OP_RETURN
        I.retval = o.i == 1 ? ev(I, o.a) : uninit(N)
        return X_RETURN
    elseif k == OP_NEXT
        I.rulekind == :main || fatal(I, "`next' cannot be called from a `$(ruletitle(I.rulekind))' rule")
        return X_NEXT
    elseif k == OP_BREAK
        return X_BREAK
    elseif k == OP_CONTINUE
        return X_CONTINUE
    elseif k == OP_DELETE
        x = o.a
        key, s = evkey(I, x.b)
        A = getarray!(I, x.a)
        (A.special == S_SYMTAB || A.special == S_FUNCTAB) &&
            fatal(I, "`delete' is not allowed with $(A.name)")
        A.stringsonly && key ≠ NOINT && ((key, s) = (NOINT, intstring(key)))
        remove!(A, key, s) || !I.opts.lint || lint(I, "delete: index `$(keytext(key, s))' not in array `$(fullname(A))'")
        return X_NORMAL
    elseif k == OP_DELETEALL
        A = getarray!(I, o.a)
        empty!(A)
        return X_NORMAL
    elseif k == OP_SWITCH
        return execswitch(I, o)
    elseif k == OP_EXIT
        o.i == 1 && (I.exitcode = toint(I, evn(I, o.a)))
        I.incompare && fatal(I, "`exit' cannot be called in the current context")
        I.exiting = true
        return X_EXIT
    elseif k == OP_NEXTFILE
        I.rulekind ∈ (:main, :beginfile) || fatal(I, "`nextfile' cannot be called from a `$(ruletitle(I.rulekind))' rule")
        return X_NEXTFILE
    end
    error("cannot execute node $k")
end

function execforin(I::Interp{N}, o::Op{N})::Int where {N}
    I.opts.lint && lintloop(I, o.b)
    A = getarray!(I, o.b)
    keys = loopindices(I, A)
    if o.i == 1 && A.special == 0
        isempty(keys) || assign!(I, o.a, keys[1])
        empty!(A)
        return X_NORMAL
    end
    for key ∈ keys
        assign!(I, o.a, key)
        r = exec(I, o.c)
        if r ≠ X_NORMAL && r ≠ X_CONTINUE
            r == X_BREAK && break
            return r
        end
        I.line = o.line
        GC.safepoint()
    end
    I.opts.lint && length(A) ≠ length(keys) && A.special == 0 &&
        lint(I, "for loop: array `$(fullname(A))' changed size from $(length(keys)) to $(length(A)) during loop execution")
    return X_NORMAL
end

function execswitch(I::Interp{N}, o::Op{N})::Int where {N}
    v = ev(I, o.a)
    at = 0
    for (j, c) ∈ enumerate(o.args)
        isdefined(c, :a) || continue
        x = c.a
        hit = x.op == OP_REGEXARG || x.val.tag == T_REGEX ? matches(evregex(I, x), tostr(I, v)) : compare(I, v, x.val, R_EQ)
        if hit
            at = j
            break
        end
    end
    at == 0 && (at = o.i)
    at == 0 && return X_NORMAL
    for j ∈ at:length(o.args)
        o.args[j].count += 1
        r = exec(I, o.args[j].b)
        r == X_NORMAL && continue
        return r == X_BREAK ? X_NORMAL : r
    end
    return X_NORMAL
end

"Append the text of a value as `print` shows it."
@inline function appendprint!(out::Vector{UInt8}, I::Interp{N}, v::Value{N}) where {N}
    if v.tag == T_NUM && !(N ≡ Float64 && isintegral(v.num))
        pushstring!(out, numtext(I, v.num, I.ofmt))
    else
        appendtext!(out, I, v)
    end
    return
end

"The writer that a print statement goes to, or `nothing` if it could not be opened."
function printwriter(I::Interp{N}, o::Op{N}, target::Value{N}, who::String) where {N}
    kind = o.i
    I.opts.lint && isnumber(settle(I, target)) && lint(I, "expression in `$(REDIRECTIONS[kind])' redirection is a number")
    S = redirect!(I, tostr(I, target), kind)
    S ≡ nothing && return nothing
    if S.out ≡ nothing
        if isnonfatal(I, S.name)
            seterrno!(I, Int(Libc.EBADF))
            return nothing
        end
        closestream!(I, S)
        fatal(I, "$who: attempt to write to closed write end of two-way pipe")
    end
    return S.out::Writer
end

function execprint(I::Interp{N}, o::Op{N}) where {N}
    args = o.args
    n = length(args)
    if o.i == 0 && o.obj::Bool              # to standard output, without side effects
        w = I.out::Writer
        out = I.formats
        empty!(out)
        if n == 0
            appendprint0!(w.buf, I)
        else
            for i ∈ 1:n
                i > 1 && pushstring!(out, I.ofs)
                x = @inbounds args[i]
                if x.op == OP_FIELDC && 0 < x.i ≤ I.parsed && @inbounds(I.fields[x.i].tag) == T_ABSENT
                    r = I.record
                    a = I.starts[x.i]
                    GC.@preserve r pushbytes!(out, pointer(r) + a, I.stops[x.i] - a)
                elseif x.op == OP_CONST && x.obj isa String
                    pushstring!(out, x.obj::String)
                else
                    appendprint!(out, I, ev(I, x))
                end
            end
            GC.@preserve out pushbytes!(w.buf, pointer(out), length(out))
        end
        pushstring!(w.buf, I.ors)
        finishprint(I, w, "print")
        return
    end
    target = o.i == 0 ? uninit(N) : ev(I, o.a)
    vals = I.vals
    base = length(vals)
    for x ∈ args
        push!(vals, ev(I, x))
    end
    w = o.i == 0 ? I.out::Writer : printwriter(I, o, target, "print")
    if w ≢ nothing && (w::Writer).reversed
        printpieces!(w, I, base, n)
        finishprint(I, w, "print")
    elseif w ≢ nothing
        out = (w::Writer).buf
        n == 0 && appendprint0!(out, I)
        for i ∈ 1:n
            i > 1 && pushstring!(out, I.ofs)
            appendprint!(out, I, vals[base+i])
        end
        pushstring!(out, I.ors)
        finishprint(I, w, "print")
    end
    resize!(vals, base)
    return
end
"`print` when each piece is to be turned around."
@noinline function printpieces!(w::Writer, I::Interp, base::Int, n::Int)
    out = w.buf
    from = length(out)
    turnaround!() = (reverse!(out, from + 1); from = length(out))
    n == 0 && appendprint0!(out, I)
    for i ∈ 1:n
        i > 1 && (turnaround!(); pushstring!(out, I.ofs); turnaround!())
        appendprint!(out, I, I.vals[base+i])
    end
    turnaround!()
    pushstring!(out, I.ors)
    turnaround!()
    return
end
"`print` without arguments shows the text of `\$0`, never in the form of `OFMT`."
appendprint0!(out::Vector{UInt8}, I::Interp) = appendtext!(out, I, fieldvalue(I, 0))

function execprintf(I::Interp{N}, o::Op{N}) where {N}
    target = o.i == 0 ? uninit(N) : ev(I, o.a)
    args = o.args
    if isempty(args)
        I.opts.traditional || fatal(I, "printf: no arguments")
        I.opts.lint && lint(I, "printf: no arguments")
        o.i == 0 || printwriter(I, o, target, "printf")
        return
    end
    vals = I.vals
    base = length(vals)
    v = ev(I, args[1])
    fmt = tostr(I, v)
    for i ∈ 2:length(args)
        push!(vals, ev(I, args[i]))
    end
    I.opts.lint && isnumber(settle(I, v)) && lint(I, "printf/sprintf: received non-string format string argument")
    w = o.i == 0 ? I.out::Writer : printwriter(I, o, target, "printf")
    out = I.formats
    empty!(out)
    formatargs!(out, I, fmt, base)
    resize!(vals, base)
    w ≡ nothing && return
    (w::Writer).reversed && reverse!(out)
    GC.@preserve out pushbytes!((w::Writer).buf, pointer(out), length(out))
    finishprint(I, w, "printf")
    return
end

"""
Where `getline` is to put what it reads: the array and the index of an element, or the
number of a field. Subscripts are evaluated before anything is read.
"""
function place(I::Interp{N}, o::Op{N})::Tuple{Union{Nothing,AwkArray{N}},Int,String} where {N}
    o.i == 0 && return (nothing, 0, "")
    x = o.a
    if x.op == OP_INDEX
        key, s = evkey(I, x.b)
        A = getarray!(I, x.a)
        I.opts.lint && lintelement(I, A, key, s, false)
        A.special == 0 && lookup(A, key, s, true)
        return (A, key, s)
    end
    return (nothing, x.op == OP_FIELD ? toint(I, evn(I, x.a)) : 0, "")
end

"Put a record that `getline` has read in its place."
function store!(I::Interp{N}, o::Op{N}, to::Tuple{Union{Nothing,AwkArray{N}},Int,String}, record::String) where {N}
    o.i == 0 && return setrecord!(I, record)
    A, key, s = to
    v = input(N, record)
    if A ≢ nothing
        A.special ≠ 0 && return assignelement!(I, A, key, s, v)
        vec, i = lookup(A, key, s, true)
        vec[i].tag == T_ARRAY && elementisarray(I, A, key, s)
        vec[i] = v
    elseif o.a.op == OP_FIELD
        setfield!(I, key, v)
    else
        assign!(I, o.a, v)
    end
    return
end

"`getline` in all its forms: 1 for a record, 0 at the end, −1 after an error."
function evgetline(I::Interp{N}, o::Op{N})::Int where {N}
    I.line = o.line
    if o.op == OP_GETLINE
        I.rulekind ∈ (:beginfile, :endfile) &&
            fatal(I, "non-redirected `getline' invalid inside `$(ruletitle(I.rulekind))' rule")
        to = place(I, o)
        src = I.src
        s = nextmain!(I)
        I.line, I.src = o.line, src
        s ≡ nothing && return 0
        store!(I, o, to, s)
        return 1
    end
    v = ev(I, o.b)
    name = tostr(I, v)
    I.opts.lint && isnumber(settle(I, v)) &&
        lint(I, "expression in `$(o.op == OP_GETFILE ? "<" : o.op == OP_GETPIPE ? "|" : "|&")' redirection is a number")
    to = place(I, o)
    S = redirect!(I, name, o.op == OP_GETFILE ? I_FILE : o.op == OP_GETPIPE ? I_PIPE : O_TWOWAY; reads = true)
    S ≡ nothing && return -1
    R = S.in
    if R ≡ nothing
        if isnonfatal(I, name)
            seterrno!(I, Int(Libc.EBADF))
            return -1
        end
        fatal(I, "getline: attempt to read from closed read end of two-way pipe")
    end
    S.ended && return 0
    s = readrecord!(I, R)
    if s ≡ nothing
        if R.errnum ≠ 0
            seterrno!(I, R.errnum)
            retry = R.errnum == Libc.ETIMEDOUT && hasprocinfo(I, name, "RETRY")
            if retry
                R.eof = false
                R.errnum = 0
                return -2
            end
            S.ended = true
            return -1
        end
        S.ended = true
        return 0
    end
    store!(I, o, to, s)
    return 1
end

# ----------------------------------------------------------------------------
# running rules

"Whether a rule applies to the current record."
@inline function applies(I::Interp{N}, r::RuleOp{N}) where {N}
    p = r.patterns
    n = length(p)
    n == 0 && return true
    r.tried += 1
    I.line = @inbounds p[1].line
    I.src = r.rule.src
    n == 1 && return evb(I, @inbounds p[1])
    range = p[3]
    if range.i == 0
        evb(I, p[1]) || return false
        range.i = 1
    end
    evb(I, p[2]) && (range.i = 0)
    return true
end

"Run the rules for the current record."
function runmain!(I::Interp{N})::Int where {N}
    for r ∈ I.mains
        applies(I, r) || continue
        r.taken += 1
        b = r.body
        if b ≡ nothing
            w = I.out::Writer
            appendprint0!(w.buf, I)
            pushstring!(w.buf, I.ors)
            finishprint(I, w, "print")
            continue
        end
        I.src = r.rule.src
        code = exec(I, b)
        code == X_NORMAL || return code
    end
    return X_NORMAL
end

"Run the `BEGINFILE` or the `ENDFILE` rules, in the middle of reading."
function runfilerules!(I::Interp{N}, begins::Bool) where {N}
    savekind = I.rulekind
    I.rulekind = begins ? :beginfile : :endfile
    begins && setrecord!(I, "")
    code = X_NORMAL
    try
        for r ∈ (begins ? I.beginfiles : I.endfiles)
            I.src = r.rule.src
            code = exec(I, r.body::Op{N})
            code == X_NORMAL || break
        end
    catch e
        e isa Leave || rethrow()
        code = e.code
    end
    if code == X_NEXTFILE
        R = I.input
        failed = R isa Reader && R.src isa NullIO && R.errnum ≠ 0
        I.rulekind = savekind
        if failed
            I.input = nothing
        else
            endfile!(I)
        end
    elseif code == X_EXIT
        I.rulekind = savekind
        throw(Leave(X_EXIT))
    end
    I.rulekind = savekind
    return
end

"Forget calls that were left by an exception."
function unwind!(I::Interp)
    I.base = I.top = 0
    empty!(I.calls); empty!(I.active); empty!(I.bases); empty!(I.vals)
    return
end

"Run the `BEGIN` or the `END` rules; returns whether to go on."
function runonce!(I::Interp{N}, rules::Vector{RuleOp{N}}, kind::Symbol) where {N}
    I.rulekind = kind
    try
        for r ∈ rules
            I.src = r.rule.src
            exec(I, r.body::Op{N}) == X_EXIT && return false
        end
    catch e
        e isa Leave || rethrow()
        unwind!(I)
        return false
    end
    return true
end

"Read all input and run the rules on every record; returns whether to go on."
function runrecords!(I::Interp{N}) where {N}
    I.rulekind = :main
    while true
        try
            code = recordloop!(I)
            return code ≠ X_EXIT
        catch e
            e isa Leave || rethrow()
            unwind!(I)
            I.rulekind = :main
            e.code == X_EXIT && return false
            e.code == X_NEXTFILE && skipfile!(I)
        end
    end
end

function recordloop!(I::Interp{N})::Int where {N}
    while true
        s = nextmain!(I)
        s ≡ nothing && return X_NORMAL
        setrecord!(I, s)
        code = runmain!(I)
        if code == X_NEXTFILE
            skipfile!(I)
        elseif code == X_EXIT
            return X_EXIT
        end
        GC.safepoint()
    end
end

skipfile!(I::Interp) = I.input ≡ nothing || endfile!(I)

"Run the whole program; returns the exit status."
function run!(I::Interp{N}) where {N}
    I.running = true
    goon = runonce!(I, I.begins, :begin)
    if goon && !(isempty(I.mains) && isempty(I.ends) && isempty(I.beginfiles) && isempty(I.endfiles))
        goon = runrecords!(I)
    end
    I.exiting = false
    runonce!(I, I.ends, :end)
    if I.input isa Reader
        closereader!(I.input)
        I.input = nothing
    end
    return
end
