# Arithmetic under `-M`: integers of any size and floating point numbers of any precision.
#
# An operation on integers gives an integer when its result is one. All else gives a
# floating point number with `PREC` bits, rounded in the way that `ROUNDMODE` says. When
# `PREC` is the name of an IEEE format, exponents have the range of that format as well.

mutable struct Arithmetic
    prec::Int
    mode::RoundingMode
    low::Int                    # exponents of the smallest and of the largest number
    high::Int
    ieee::Bool                  # with fewer bits near the smallest number
    nrbase::BigInt              # what comes on top of the counters for `NR` and `FNR`
    fnrbase::BigInt
end
const LOWEST, HIGHEST = -2^30, 2^30 - 2
Arithmetic() = Arithmetic(53, RoundNearest, LOWEST, HIGHEST, false, big(0), big(0))

"Precision and exponents of the smallest and the largest number of the IEEE formats."
const IEEEFORMATS = Dict("half" => (11, -24, 15), "single" => (24, -149, 127), "double" => (53, -1074, 1023),
                         "quad" => (113, -16494, 16383), "oct" => (237, -262378, 262143))
const ROUNDINGMODES = Dict("N" => RoundNearest, "Z" => RoundToZero, "U" => RoundUp, "D" => RoundDown, "A" => RoundFromZero)

arithmetic(I::Interp{Big}) = I.arithmetic::Arithmetic

"`PREC` or `ROUNDMODE` has a new value."
function setarithmetic!(I::Interp{Big}, id::UInt8)
    A = arithmetic(I)
    v = settle(I, I.special[id].val)
    text = tostr(I, v)
    if id == S_ROUNDMODE
        mode = get(ROUNDINGMODES, uppercase(text), nothing)
        mode ≡ nothing ? warn(I, "ROUNDMODE value `$text' is invalid") : (A.mode = mode)
    elseif !isnumber(v) && haskey(IEEEFORMATS, lowercase(text))
        A.prec, A.low, A.high = IEEEFORMATS[lowercase(text)]
        A.ieee = true
    else
        p = tonum(I, v)
        if 1 ≤ p < big(2)^63 - 256
            A.prec, A.low, A.high = trunc(Int, p), LOWEST, HIGHEST
            A.ieee = false
        else
            warn(I, "PREC value `$text' is invalid")
        end
    end
    return
end
setarithmetic!(::Interp{Float64}, ::UInt8) = nothing

"The result of an operation that gives a floating point number, at least `bits` of it."
floating(f::F, I::Interp{Big}, bits::Int = 0) where {F} = withbits(f, arithmetic(I), max(bits, arithmetic(I).prec))

"The same with exactly `prec` bits, unless the number is too small to have so many."
function withbits(f::F, A::Arithmetic, prec::Int)::BigFloat where {F}
    x = rounded(f, prec, A.mode)::BigFloat
    (iszero(x) || !isfinite(x)) && return x
    e = exponent(x)
    e > A.high && return toolarge(A, prec, signbit(x))
    room = e - A.low + 1                        # bits that the smallest number leaves
    room ≥ (A.ieee ? prec : 1) && return x
    room ≥ 1 && return BigFloat(rounded(f, room, A.mode)::BigFloat; precision = prec)
    return toosmall(A, prec, x)
end

function toolarge(A::Arithmetic, prec::Int, neg::Bool)
    m = A.mode
    infinite = m == RoundNearest || m == RoundFromZero || m == (neg ? RoundDown : RoundUp)
    bits = A.ieee ? min(prec, A.high - A.low + 1) : prec
    x = infinite ? BigFloat(Inf; precision = prec) : scaled(BigFloat(big(2)^bits - 1; precision = prec), A.high + 1 - bits)
    return neg ? rounded(() -> -x, prec, RoundNearest) : x
end

function toosmall(A::Arithmetic, prec::Int, x::BigFloat)
    m = A.mode
    neg = signbit(x)
    up = m == RoundNearest ? magnitude(x) > scaled(BigFloat(1; precision = prec), A.low - 1) :
         m == RoundFromZero || m == (neg ? RoundDown : RoundUp)
    y = up ? scaled(BigFloat(1; precision = prec), A.low) : BigFloat(0; precision = prec)
    return neg ? rounded(() -> -y, prec, RoundNearest) : y
end

"An integer as a floating point number with as many bits as it takes, but at least 64."
tofloat(x::BigInt) = BigFloat(x; precision = max(64, bitcount(x)))
tofloat(x::BigFloat) = x
bitcount(x::BigInt) = iszero(x) ? 1 : ndigits(x; base = 2) - trailing_zeros(x)

# ----------------------------------------------------------------------------
# operators

function arith(I::Interp{Big}, op::Int32, x::Big, y::Big)::Big
    integers = x isa BigInt && y isa BigInt
    if op == OP_ADD
        return integers ? x + y : floating(() -> x + y, I)
    elseif op == OP_SUB
        return integers ? x - y : floating(() -> x - y, I)
    elseif op == OP_MUL
        return integers ? x * y : floating(() -> x * y, I)
    elseif op == OP_DIV
        integers && iszero(rem(x, y)) && return div(x, y)
        a, b = tofloat(x), tofloat(y)
        return floating(() -> a / b, I)
    elseif op == OP_MOD
        integers && return rem(x, y)
        a, b = tofloat(x), tofloat(y)
        return isfinite(a) && !isnan(b) ? floating(() -> rem(a, b), I) : BigFloat(NaN)
    end
    if integers && 0 ≤ y ≤ typemax(UInt)
        abs(x) > 1 && ndigits(x; base = 2) * y > big(2)^40 && fatal(I, "memory exhausted")
        return x^y
    end
    a = tofloat(x)
    b = y isa BigInt && x isa BigInt ? tofloat(y) : y
    return floating(() -> a^b, I)
end

function negate(I::Interp{Big}, x::Big)::Big
    x isa BigInt || return floating(() -> -x, I)
    return iszero(x) ? floating(() -> BigFloat(-0.0), I) : -x
end
plus(I::Interp{Big}, x::Big)::Big = x isa BigInt ? x : floating(() -> BigFloat(x; precision = precision(BigFloat)), I)

function zerodivision(I::Interp{Big}, op::Int32, assign::Bool, x::Big, y::Big)
    divbyzero(I, op == OP_MOD && !(x isa BigInt && y isa BigInt) ? " in `%'" : "")
end

# ----------------------------------------------------------------------------
# text to number and back

"""
The number between bytes `i` and `n` of a text, up to where it stops being one, and
whether that is the end. Text without a point or an exponent gives an integer.
"""
function readbig(I::Interp{Big}, s::String, i::Int, n::Int, nondecimal::Bool)::Tuple{Big,Bool}
    b = codeunits(s)
    neg = b[i] == UInt8('-')
    k = neg || b[i] == UInt8('+') ? i + 1 : i
    k > n && return (BIGZERO, false)
    base = nondecimal ? GC.@preserve(s, numberbase(pointer(s), k - 1, n)) : 10
    point = I.mode.comma ? UInt8(',') : UInt8('.')
    if base == 10
        word = lowercase(String(b[k:min(n, k + 2)]))
        if word == "inf" || word == "nan"
            v, whole = GC.@preserve s parseposix(pointer(s), i - 1, n, I.mode)
            return (bigspecial(v), whole)
        elseif any(c -> c == point || c | 0x20 == UInt8('e'), view(b, k:n))
            e = GC.@preserve s scandecimal(pointer(s), n, i - 1, point)
            e == i - 1 && return (BIGZERO, false)
            text = String(b[i:e])
            point == UInt8('.') || (text = replace(text, Char(point) => '.'))
            return (floating(() -> parse(BigFloat, text), I), e == n)
        end
    end
    base == 16 && (k += 2)
    j = k
    while j ≤ n && 0 ≤ hexvalue(b[j]) < base
        j += 1
    end
    v = j > k ? parse(BigInt, String(b[k:j-1]); base) : BIGZERO
    return (neg ? -v : v, j > n && (j > k || base == 16))
end
bigspecial(v::Float64) = isnan(v) && signbit(v) ? -BigFloat(NaN) : BigFloat(v)

function textnumber(I::Interp{Big}, s::String)::Tuple{Big,Bool}
    b = codeunits(s)
    i = 1
    n = length(b)
    while i ≤ n && isspacebyte(b[i])
        i += 1
    end
    i > n && return (BIGZERO, false)
    while isspacebyte(b[n])
        n -= 1
    end
    if !I.opts.posix
        isalphabyte(b[i]) && return (BIGZERO, false)
        if (b[i] == UInt8('+') || b[i] == UInt8('-')) && i < n && isalphabyte(b[i+1])
            v = GC.@preserve s magicvalue(pointer(s), i - 1, n)
            return v == 0 || n - i ≠ 3 ? (BIGZERO, false) : (bigspecial(v), true)
        end
    end
    return readbig(I, s, i, n, I.mode.nondecimal)
end

function constnumber(I::Interp{Big}, text::String, traditional::Bool)::Big
    neg = startswith(text, '-')
    x = readbig(I, text, neg || startswith(text, '+') ? 2 : 1, ncodeunits(text), !traditional)[1]
    return neg ? negate(I, x) : x
end

function numtext(I::Interp{Big}, x::Big, fmt::String)
    x isa BigInt && return string(x)
    isfinite(x) || return nanstring(x)
    return isinteger(x) ? string(BigInt(x)) : formatnumber(I, x, fmt)
end

function convertnumber!(out::Vector{UInt8}, I::Interp{Big}, x::Big, S::Spec, cstyle::Bool)
    isfinite(x) || return writespecial!(out, x, S, cstyle)
    c = S.conv
    c ∈ b"dioxXu" && return writeinteger!(out, x, S, I.locale)
    c == UInt8('F') && (S.conv = UInt8('f'))
    S.haveprec || (S.prec = 6)
    S.haveprec = true
    y = x isa BigInt ? withbits(() -> BigFloat(x), arithmetic(I), bitcount(x)) : x
    isfinite(y) || return writespecial!(out, y, S, true)        # an integer too large for the IEEE format
    # the digits are those of the absolute value
    mode = arithmetic(I).mode
    signbit(y) && (mode = mode == RoundUp ? RoundDown : mode == RoundDown ? RoundUp : mode)
    rounded(() -> writefloat!(out, y, S, I.locale), 53, mode)
    return
end

"Append the conversion `S` ( one of `d i o u x X` ) of a finite number."
function writeinteger!(out::Vector{UInt8}, x::Big, S::Spec, L)
    S.haveprec && (S.zero = false)
    t = x isa BigInt ? x : trunc(BigInt, x)
    if S.conv == UInt8('d') || S.conv == UInt8('i')
        return writeint!(out, Vector{UInt8}(string(abs(t))), t < 0, iszero(x), S, L)
    end
    return writeint!(out, unsigneddigits(t, S.conv), false, iszero(x), S, L)     # may begin with a minus sign
end

"Hexadecimal form of `x ≥ 0`, with an exponent that is a multiple of 4."
function hexbody(x::BigFloat, prec::Int, alt::Bool, point::UInt8)
    m, e2 = mantissa(x)
    e = iszero(x) ? 0 : 4 * fld(exponent(x), 4)
    shift = e2 - e + 4prec
    q = shift ≥ 0 ? m << shift : divrounded(m, big(1) << -shift)
    if ndigits(q; base = 16) > prec + 1
        q >>= 4
        e += 4
    end
    digits = string(q; base = 16, pad = prec + 1)
    out = Vector{UInt8}("0x" * digits[1:1])
    (prec > 0 || alt) && push!(out, point)
    append!(out, codeunits(digits)[2:end])
    append!(out, codeunits(e < 0 ? "p-$(-e)" : "p+$e"))
    return out
end

"A number in a message."
messagenumber(x::BigInt) = string(x)
messagenumber(x::BigFloat) = isfinite(x) ? shortfloat(x) : posixnan(x)

# ----------------------------------------------------------------------------
# functions

function mathvalue(I::Interp{Big}, id::Int, x::Big)
    id == B_int && return number(Big, x isa BigInt || !isfinite(x) ? x : trunc(BigInt, x))
    y = tofloat(x)
    isnan(y) && return number(Big, BigFloat(NaN))
    if y < 0 && (id == B_sqrt || id == B_log)
        warn(I, "$(BUILTINNAMES[id]): received negative argument $(numtext(I, x, I.convfmt))")
        return number(Big, BigFloat(NaN))
    elseif isinf(y) && (id == B_sin || id == B_cos)
        return number(Big, BigFloat(NaN))
    end
    f = id == B_sqrt ? sqrt : id == B_exp ? exp : id == B_log ? log : id == B_sin ? sin : cos
    return number(Big, floating(() -> f(y), I, precision(y)))
end

function arctangent(I::Interp{Big}, y::Big, x::Big)
    a, b = tofloat(y), tofloat(x)
    return number(Big, isnan(a) || isnan(b) ? BigFloat(NaN) : floating(() -> atan(a, b), I))
end

function bitfunction(I::Interp{Big}, id::Int, x::Vector{Big})
    name = BUILTINNAMES[id]
    if id == B_compl
        v = x[1]
        isfinite(v) || return number(Big, v)
        v < 0 && fatal(I, "compl($(messagenumber(v))): negative value$(v isa BigInt ? "s are" : " is") not allowed")
        I.opts.lint && !isinteger(v) && lint(I, "comp($(messagenumber(v))): fractional value will be truncated")
        return number(Big, ~trunc(BigInt, v))
    elseif id == B_lshift || id == B_rshift
        a = bitargument(I, name, 1, x[1])
        k = (bitargument(I, name, 2, x[2]) & typemax(UInt)) % Int
        return number(Big, id == B_lshift ? a << k : a >> k)
    end
    n = length(x)
    n < 2 && fatal(I, "$name: called with less than two arguments")
    r = bitargument(I, name, n, x[n])
    for k ∈ n-1:-1:1
        v = bitargument(I, name, k, x[k])
        r = id == B_and ? r & v : id == B_or ? r | v : r ⊻ v
    end
    return number(Big, r)
end
function bitargument(I::Interp{Big}, name::String, k::Int, x::Big)
    if !isfinite(x)
        I.opts.lint && lint(I, "$name: argument #$k has invalid value $(messagenumber(x)), using 0")
        return big(0)
    end
    x < 0 && fatal(I, "$name: argument #$k negative value $(messagenumber(x)) is not allowed")
    I.opts.lint && !isinteger(x) && lint(I, "$name: argument #$k fractional value $(messagenumber(x)) will be truncated")
    return trunc(BigInt, x)
end

function dostrtonum(I::Interp{Big}, v::Value{Big})
    v = settle(I, v)
    isnumber(v) && return number(Big, plus(I, tonum(I, v)))
    s = tostr(I, v)
    i = findfirst(!isspacebyte, codeunits(s))
    return number(Big, i ≡ nothing ? BIGZERO : readbig(I, s, i, ncodeunits(s), true)[1])
end

# ----------------------------------------------------------------------------
# `NR` and `FNR`, which can be larger than an `Int` here

function counter(I::Interp{Big}, id::UInt8, k::Int)
    v = I.special[id].val
    n = k + (id == S_NR ? arithmetic(I).nrbase : arithmetic(I).fnrbase)
    x = tonum(I, v)
    return x isa BigInt && x == n ? v : number(Big, n)
end

function setcounter!(I::Interp{Big}, id::UInt8, x::Big)
    n = isfinite(x) ? trunc(BigInt, x) : big(0)
    small = abs(n) < big(2)^62
    base = small ? big(0) : n
    id == S_NR ? (arithmetic(I).nrbase = base) : (arithmetic(I).fnrbase = base)
    return small ? Int(n) : 0
end
resetfnr!(I::Interp{Big}) = (arithmetic(I).fnrbase = big(0); I.fnr = 0; nothing)

# ----------------------------------------------------------------------------
# random numbers

"""
The Mersenne Twister ( Matsumoto and Nishimura, ACM TOMACS 8, 1998 ) with the seeds of
the GMP library, so that `rand` gives the same numbers as elsewhere.
"""
mutable struct Twister
    const state::Vector{UInt32}
    used::Int
end

function Twister(seed::BigInt)
    # a permutation of the numbers below a prime spreads the seed over all of the state
    p = big(2)^19937 - 20023
    s = powermod(mod(seed, p - 4) + 2, 1074888996, p)
    state = zeros(UInt32, 624)
    isodd(s >> 19936) && (state[1] = 0x80000000)
    for i ∈ 2:624
        state[i] = (s & 0xffffffff) % UInt32
        s >>= 32
    end
    for _ ∈ 1:3
        twist!(state)
    end
    return Twister(state, 128)
end

function twist!(x::Vector{UInt32})
    for i ∈ 1:624
        y = (x[i] & 0x80000000) | (x[mod1(i + 1, 624)] & 0x7fffffff)
        x[i] = x[mod1(i + 397, 624)] ⊻ (y >> 1) ⊻ (isodd(y) ? 0x9908b0df : 0x00000000)
    end
end

function next!(T::Twister)
    if T.used == 624
        twist!(T.state)
        T.used = 0
    end
    y = T.state[T.used += 1]
    y ⊻= y >> 11
    y ⊻= (y << 7) & 0x9d2c5680
    y ⊻= (y << 15) & 0xefc60000
    return y ⊻ (y >> 18)
end

function random(I::Interp{Big})
    I.random ≡ nothing && (I.random = Twister(big(1)))
    return I.random::Twister
end

function uniform!(I::Interp{Big})
    T = random(I)
    prec = arithmetic(I).prec
    k = big(0)
    for shift ∈ 0:32:prec-1
        k |= big(next!(T) & (prec - shift < 32 ? (0x00000001 << (prec - shift)) - 0x00000001 : 0xffffffff)) << shift
    end
    return scaled(BigFloat(k; precision = prec), -prec)
end

function dosrand!(I::Interp{Big}, x)
    old = I.seed
    I.seed = x ≡ nothing ? big(floor(Int, time())) : isfinite(x) ? trunc(BigInt, x) : big(0)
    I.random = Twister(I.seed)
    return number(Big, old)
end
