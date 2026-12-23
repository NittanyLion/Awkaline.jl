# Numbers: from text, to text, and the layouts of `printf`.

const Big = Union{BigInt,BigFloat}      # numbers under `-M`

const NEGNAN = -NaN

# ----------------------------------------------------------------------------
# text to number

isspacebyte(b::UInt8) = b == 0x20 || 0x09 ≤ b ≤ 0x0d
isdigitbyte(b::UInt8) = 0x30 ≤ b ≤ 0x39
isalphabyte(b::UInt8) = 0x61 ≤ (b | 0x20) ≤ 0x7a
isnamestart(b::UInt8) = isalphabyte(b) || b == 0x5f
isnamebyte(b::UInt8) = isalphabyte(b) || b == 0x5f || isdigitbyte(b)

const POW10 = ntuple(i -> exp10(i - 1), 23)

"How text is read as a number."
struct NumMode
    nondecimal::Bool            # option `-n`: octal and hexadecimal data
    posix::Bool                 # `inf`, `nan` and hexadecimal floats, as in C
    comma::Bool                 # decimal comma of the locale
end
const PLAINMODE = NumMode(false, false, false)

"""
Range of the longest decimal number at `i` ( offsets from 0 ): returns the offset
after it, or `i` when there is none.
"""
@inline function scandecimal(p::Ptr{UInt8}, n::Int, i::Int, point::UInt8 = UInt8('.'))
    j = i
    j < n && (unsafe_load(p, j + 1) == UInt8('-') || unsafe_load(p, j + 1) == UInt8('+')) && (j += 1)
    k = j
    while k < n && isdigitbyte(unsafe_load(p, k + 1))
        k += 1
    end
    digits = k - j
    if k < n && unsafe_load(p, k + 1) == point
        k += 1
        from = k
        while k < n && isdigitbyte(unsafe_load(p, k + 1))
            k += 1
        end
        digits += k - from
    end
    digits == 0 && return i
    if k < n && (unsafe_load(p, k + 1) | 0x20) == UInt8('e')
        m = k + 1
        m < n && (unsafe_load(p, m + 1) == UInt8('-') || unsafe_load(p, m + 1) == UInt8('+')) && (m += 1)
        if m < n && isdigitbyte(unsafe_load(p, m + 1))
            while m < n && isdigitbyte(unsafe_load(p, m + 1))
                m += 1
            end
            k = m
        end
    end
    return k
end

"Value of the decimal number that `scandecimal` found at `i:j`."
function decimalvalue(p::Ptr{UInt8}, i::Int, j::Int, point::UInt8 = UInt8('.'))
    k = i
    neg = false
    b = unsafe_load(p, k + 1)
    if b == UInt8('-') || b == UInt8('+')
        neg = b == UInt8('-')
        k += 1
    end
    m = UInt64(0); nd = 0; e = 0; seenpoint = false
    while k < j
        b = unsafe_load(p, k + 1)
        if isdigitbyte(b)
            if nd < 18
                m = 10m + (b - 0x30)
                m ≠ 0 && (nd += 1)
                seenpoint && (e -= 1)
            else
                nd = 100                # too long for the quick way
                break
            end
        elseif b == point
            seenpoint = true
        else
            break
        end
        k += 1
    end
    if nd < 100
        if k < j                        # exponent
            k += 1
            eneg = false
            b = unsafe_load(p, k + 1)
            if b == UInt8('-') || b == UInt8('+')
                eneg = b == UInt8('-')
                k += 1
            end
            x = 0
            while k < j && x < 100000
                x = 10x + (unsafe_load(p, k + 1) - 0x30)
                k += 1
            end
            e += eneg ? -x : x
        end
        if m ≤ 0x0020000000000000 && -22 ≤ e ≤ 22
            v = Float64(m)
            v = e < 0 ? v / @inbounds(POW10[1-e]) : v * @inbounds(POW10[1+e])
            return neg ? -v : v
        end
        m == 0 && return neg ? -0.0 : 0.0
    end
    s = unsafe_string(p + i, j - i)
    point == UInt8('.') || (s = replace(s, Char(point) => '.'))
    v = tryparse(Float64, s)
    return v ≡ nothing ? Float64(parse(BigFloat, s)) : v      # out of range: infinity or 0
end

function ishex(p::Ptr{UInt8}, i::Int, j::Int)
    i < j && (unsafe_load(p, i + 1) == UInt8('-') || unsafe_load(p, i + 1) == UInt8('+')) && (i += 1)
    return i + 1 < j && unsafe_load(p, i + 1) == UInt8('0') && (unsafe_load(p, i + 2) | 0x20) == UInt8('x')
end

"The value of `+inf`, `-inf`, `+nan` or `-nan` at `i`, or 0."
function magicvalue(p::Ptr{UInt8}, i::Int, j::Int)
    i + 3 < j || return 0.0
    s = unsafe_load(p, i + 1)
    (s == UInt8('+') || s == UInt8('-')) || return 0.0
    a, b, c = unsafe_load(p, i + 2) | 0x20, unsafe_load(p, i + 3) | 0x20, unsafe_load(p, i + 4) | 0x20
    v = (a, b, c) == (0x69, 0x6e, 0x66) ? Inf : (a, b, c) == (0x6e, 0x61, 0x6e) ? NaN : return 0.0
    return s == UInt8('-') ? -v : v
end

"""
    parsenum(p, n, mode) -> (value, isnumeric)

The number at the start of a string, and whether the string consists of a number and
white space only.
"""
function parsenum(p::Ptr{UInt8}, n::Int, mode::NumMode = PLAINMODE)
    i = 0
    while i < n && isspacebyte(unsafe_load(p, i + 1))
        i += 1
    end
    i == n && return (0.0, false)
    j = n
    while isspacebyte(unsafe_load(p, j))
        j -= 1
    end
    b = unsafe_load(p, i + 1)
    if j - i == 1
        return isdigitbyte(b) ? (Float64(b - 0x30), true) : (0.0, false)
    end
    if !isdigitbyte(b)
        mode.posix && return parseposix(p, i, j, mode)
        isalphabyte(b) && return (0.0, false)
        if (b == UInt8('+') || b == UInt8('-')) && isalphabyte(unsafe_load(p, i + 2))
            v = magicvalue(p, i, j)
            return v == 0 ? (0.0, false) : j - i == 4 ? (v, true) : (0.0, false)
        end
    end
    if mode.posix || mode.nondecimal || ishex(p, i, j)
        mode.posix && return parseposix(p, i, j, mode)
        mode.nondecimal || return (0.0, false)
        base = numberbase(p, i, j)
        if base ≠ 10
            v, k = nondecimal(p, i, j)
            return (v, k == j)
        end
    end
    point = mode.comma ? UInt8(',') : UInt8('.')
    k = scandecimal(p, j, i, point)
    k == i && return (0.0, false)
    return (decimalvalue(p, i, k, point), k == j)
end
parsenum(s::String, mode::NumMode = PLAINMODE) = GC.@preserve s parsenum(pointer(s), ncodeunits(s), mode)

"What C makes of the text: also `inf`, `infinity`, `nan` and hexadecimal floats."
function parseposix(p::Ptr{UInt8}, i::Int, j::Int, mode::NumMode)
    k = i
    neg = unsafe_load(p, i + 1) == UInt8('-')
    (neg || unsafe_load(p, i + 1) == UInt8('+')) && (k += 1)
    rest = lowercase(unsafe_string(p + k, j - k))
    for (word, v) ∈ (("infinity", Inf), ("inf", Inf), ("nan", NaN))
        if startswith(rest, word)
            len = length(word)
            if word == "nan" && startswith(rest, "nan(")
                c = findfirst(')', rest)
                c ≢ nothing && all(ch -> ch == '_' || isletter(ch) || isdigit(ch), SubString(rest, 5, c - 1)) && (len = c)
            end
            return (neg ? -v : v, k + len == j)
        end
    end
    if startswith(rest, "0x")
        v, len = hexfloat(rest)
        return (neg ? -v : v, k + len == j)
    end
    point = mode.comma ? UInt8(',') : UInt8('.')
    e = scandecimal(p, j, i, point)
    e == i && return (0.0, false)
    return (decimalvalue(p, i, e, point), e == j)
end

function hexfloat(s::String)
    b = codeunits(s)
    k = 3; v = big(0); nd = 0; scale = 0; point = false
    while k ≤ length(b)
        h = hexvalue(b[k])
        if h ≥ 0
            v = 16v + h; nd += 1; point && (scale -= 4)
        elseif b[k] == UInt8('.') && !point
            point = true
        else
            break
        end
        k += 1
    end
    nd == 0 && return (0.0, 1)
    if k < length(b) && b[k] == UInt8('p')
        m = match(r"^p([-+]?[0-9]+)", SubString(s, k))
        if m ≢ nothing
            scale += parse(Int, m[1])
            k += ncodeunits(m.match)
        end
    end
    return (Float64(ldexp(BigFloat(v), scale)), k - 1)
end

"""
The base in which text such as `0x1f` or `017` is to be read; a number such as `08` or
`01.5` is decimal.
"""
function numberbase(p::Ptr{UInt8}, i::Int, j::Int)
    (j - i < 2 || unsafe_load(p, i + 1) ≠ UInt8('0')) && return 10
    b = unsafe_load(p, i + 2)
    (b | 0x20) == UInt8('x') && return 16
    isdigitbyte(b) || return 10
    for k ∈ i+1:j-1
        b = unsafe_load(p, k + 1)
        (b == UInt8('8') || b == UInt8('9') || b == UInt8('.') || (b | 0x20) == UInt8('e')) && return 10
        isdigitbyte(b) || return 8
    end
    return 8
end

"""
    nondecimal(p, i, j) -> (value, offset after it)

Read hexadecimal after `0x`, octal after another leading `0`, else decimal, up to the
first character that does not fit.
"""
function nondecimal(p::Ptr{UInt8}, i::Int, j::Int)
    v = 0.0
    if j - i ≥ 2 && unsafe_load(p, i + 1) == UInt8('0') && (unsafe_load(p, i + 2) | 0x20) == UInt8('x')
        j - i == 2 && return (0.0, i)
        k = i + 2
        while k < j && (h = hexvalue(unsafe_load(p, k + 1))) ≥ 0
            v = 16v + h
            k += 1
        end
        return (v, k)
    elseif j > i && unsafe_load(p, i + 1) == UInt8('0')
        k = i
        while k < j
            b = unsafe_load(p, k + 1)
            isdigitbyte(b) || return (v, k)
            b ≥ UInt8('8') && @goto decimal
            v = 8v + (b - 0x30)
            k += 1
        end
        return (v, k)
    end
    @label decimal
    # like C, skip white space and accept a sign
    while i < j && isspacebyte(unsafe_load(p, i + 1))
        i += 1
    end
    m = magicvalue(p, i, j)
    m ≠ 0 && return (m, i + 4)
    k = scandecimal(p, j, i)
    return k == i ? (0.0, i) : (decimalvalue(p, i, k), k)
end

# ----------------------------------------------------------------------------
# number to text

const SMALLINTS = String[string(i) for i ∈ 0:1023]

@inline function intstring(i::Int64)
    0 ≤ i < 1024 && return @inbounds SMALLINTS[i+1]
    return string(i)
end

nanstring(x::AbstractFloat) = isnan(x) ? (signbit(x) ? "-nan" : "+nan") : x > 0 ? "+inf" : "-inf"

@inline isintegral(x::Float64) = -9.2e18 < x < 9.2e18 && trunc(x) == x

"Digits and exponent of `x ≥ 0` in the form d.ddd × 10^e with `nd` digits."
function expdigits(x::Float64, nd::Int)
    buf = Vector{UInt8}(undef, nd + 32)
    stop = Base.Ryu.writeexp(buf, 1, x, nd - 1, false, false, false, UInt8('e'), UInt8('.'))
    # d.ddde±xx
    k = stop - 1
    e = 0; mult = 1
    while isdigitbyte(buf[k])
        e += mult * (buf[k] - 0x30)
        mult *= 10
        k -= 1
    end
    buf[k] == UInt8('-') && (e = -e)
    k -= 2                              # last digit
    if nd > 1
        copyto!(buf, 2, buf, 3, k - 2)
        k -= 1
    end
    resize!(buf, k)
    return buf, e
end

function fixeddigits(x::Float64, prec::Int)
    buf = Vector{UInt8}(undef, 340 + prec)
    stop = Base.Ryu.writefixed(buf, 1, x, prec, false, false, false, UInt8('.'))
    return resize!(buf, stop - 1)
end

function pushexponent!(out::Vector{UInt8}, e::Int, letter::UInt8)
    push!(out, letter, e < 0 ? UInt8('-') : UInt8('+'))
    a = abs(e)
    a < 10 && push!(out, UInt8('0'))
    append!(out, codeunits(string(a)))
end

"The digits of `|x|` in the style of the conversion letter, without sign or padding."
function floatbody(x::Union{Float64,BigFloat}, conv::UInt8, prec::Int, alt::Bool, point::UInt8 = UInt8('.'))
    x = magnitude(x)
    lower = conv | 0x20
    upper = conv ≠ lower
    out = UInt8[]
    if lower == UInt8('f')
        out = fixeddigits(x, prec)
        alt && prec == 0 && push!(out, UInt8('.'))
        point ≠ UInt8('.') && replace!(out, UInt8('.') => point)
    elseif lower == UInt8('e')
        digits, e = expdigits(x, prec + 1)
        push!(out, digits[1])
        (prec > 0 || alt) && push!(out, point)
        append!(out, view(digits, 2:length(digits)))
        pushexponent!(out, e, upper ? UInt8('E') : UInt8('e'))
    elseif lower == UInt8('g')
        nd = max(prec, 1)
        digits, e = expdigits(x, nd)
        if !alt                         # no trailing zeros
            k = length(digits)
            while k > 1 && digits[k] == UInt8('0')
                k -= 1
            end
            resize!(digits, k)
        end
        if -4 ≤ e < nd
            if e < 0
                push!(out, UInt8('0'), point)
                append!(out, Iterators.repeated(UInt8('0'), -e - 1))
                append!(out, digits)
            else
                k = length(digits)
                append!(out, view(digits, 1:min(k, e + 1)))
                append!(out, Iterators.repeated(UInt8('0'), max(0, e + 1 - k)))
                (k > e + 1 || alt) && push!(out, point)
                k > e + 1 && append!(out, view(digits, e+2:k))
            end
        else
            push!(out, digits[1])
            (length(digits) > 1 || alt) && push!(out, point)
            append!(out, view(digits, 2:length(digits)))
            pushexponent!(out, e, upper ? UInt8('E') : UInt8('e'))
        end
    else
        out = hexbody(x, prec, alt, point)
        upper && (out = Vector{UInt8}(uppercase(String(out))))
    end
    return out
end

"Hexadecimal form of `x ≥ 0`; a negative `prec` asks for as many digits as needed."
function hexbody(x::Float64, prec::Int, alt::Bool, point::UInt8)
    bits = reinterpret(UInt64, x)
    m = bits & 0x000fffffffffffff
    e = Int(bits >> 52) & 0x7ff
    if x == 0
        lead = UInt64(0); e = 0
    elseif e == 0
        lead = UInt64(0); e = -1022
    else
        lead = UInt64(1); e -= 1023
    end
    m |= lead << 52
    if 0 ≤ prec < 13
        drop = 4 * (13 - prec)
        half = UInt64(1) << (drop - 1)
        rest = m & ((UInt64(1) << drop) - 1)
        m >>= drop
        (rest > half || (rest == half && isodd(m))) && (m += 1)
        m <<= drop
    end
    digits = string(m & 0x000fffffffffffff; base = 16, pad = 13)
    digits = prec < 0 ? rstrip(digits, '0') : prec ≤ 13 ? digits[1:prec] : rpad(digits, prec, '0')
    out = Vector{UInt8}("0x" * string(m >> 52; base = 16))
    (!isempty(digits) || alt) && push!(out, point)
    append!(out, codeunits(digits))
    append!(out, codeunits(e < 0 ? "p-$(-e)" : "p+$e"))
    return out
end

"Text of a number in the format `%.6g`, the usual `CONVFMT` and `OFMT`."
function shortfloat(x::Union{Float64,BigFloat})
    body = floatbody(x, UInt8('g'), 6, false)
    signbit(x) && pushfirst!(body, UInt8('-'))
    return String(body)
end

# ----------------------------------------------------------------------------
# the same for numbers of arbitrary precision

"`round(m × 2^e2 × 10^k)`, ties to even."
function scaledround(m::BigInt, e2::Int, k::Int)
    num = m; den = big(1)
    k ≥ 0 ? (num *= big(10)^k) : (den *= big(10)^(-k))
    e2 ≥ 0 ? (num <<= e2) : (den <<= -e2)
    return divrounded(num, den)
end

function divrounded(num::BigInt, den::BigInt)
    q, r = divrem(num, den)
    mode = rounding(BigFloat)
    c = cmp(2r, den)
    up = mode == RoundNearest ? c > 0 || (c == 0 && isodd(q)) :
         mode == RoundUp ? r > 0 : mode == RoundDown || mode == RoundToZero ? false :
         mode == RoundFromZero ? r > 0 : c ≥ 0
    return up ? q + 1 : q
end

"Integer mantissa and exponent of 2 of a finite `x ≥ 0`."
function mantissa(x::BigFloat)
    iszero(x) && return (big(0), 0)
    p = precision(x)
    e = exponent(x) + 1
    return (BigInt(scaled(x, p - e)), e - p)
end
"The absolute value, whatever the present precision is."
magnitude(x::Float64) = abs(x)
magnitude(x::BigFloat) = signbit(x) ? rounded(() -> -x, precision(x), RoundNearest) : x

"`x × 2^k`, whatever the present precision is."
scaled(x::BigFloat, k::Int) = rounded(() -> ldexp(x, k), precision(x), RoundNearest)

"The value of `f()` when it is worked out with so many bits and that way of rounding."
function rounded(f::F, prec::Int, mode::RoundingMode) where {F}
    precision(BigFloat) == prec && rounding(BigFloat) == mode && return f()
    return setprecision(() -> setrounding(f, BigFloat, mode), BigFloat, prec)
end

function expdigits(x::BigFloat, nd::Int)
    iszero(x) && return (fill(UInt8('0'), nd), 0)
    m, e2 = mantissa(x)
    e = floor(Int, (ndigits(m; base = 2) + e2) * log10(2)) - 1      # a guess, not too high
    while true
        q = scaledround(m, e2, nd - 1 - e)
        s = string(q)
        length(s) == nd && return (Vector{UInt8}(s), e)
        e += length(s) - nd
    end
end

function fixeddigits(x::BigFloat, prec::Int)
    m, e2 = mantissa(x)
    s = string(scaledround(m, e2, prec))
    prec == 0 && return Vector{UInt8}(s)
    s = lpad(s, prec + 1, '0')
    return Vector{UInt8}(s[1:end-prec] * "." * s[end-prec+1:end])
end

# ----------------------------------------------------------------------------
# padding and signs

mutable struct Spec
    left::Bool; alt::Bool; zero::Bool; space::Bool; plus::Bool; quoted::Bool
    haveprec::Bool
    conv::UInt8
    width::Int
    prec::Int
end
Spec(conv::Char, prec::Int = 6) = Spec(false, false, false, false, false, false, true, UInt8(conv), 0, prec)

function pad!(out::Vector{UInt8}, body, len::Int, S::Spec)
    fill = max(0, S.width - len)
    S.left || append!(out, Iterators.repeated(0x20, fill))
    append!(out, body)
    S.left && append!(out, Iterators.repeated(0x20, fill))
    return out
end

"Append a floating point conversion."
function writefloat!(out::Vector{UInt8}, x::Union{Float64,BigFloat}, S::Spec, L)
    prec = S.haveprec ? S.prec : (S.conv | 0x20) == UInt8('a') ? -1 : 6
    body = floatbody(x, S.conv, prec, S.alt, S.quoted ? L.point : L.usepoint)
    if S.quoted && !isempty(L.thousands) && (S.conv | 0x20) ≠ UInt8('a')
        body = groupdigits(body, L)
    end
    sign = signbit(x) ? "-" : S.plus ? "+" : S.space ? " " : ""
    if S.zero && !S.left
        at = (S.conv | 0x20) == UInt8('a') ? 2 : 0
        zeros = max(0, S.width - length(sign) - length(body))
        append!(out, codeunits(sign), view(body, 1:at), Iterators.repeated(UInt8('0'), zeros), view(body, at+1:length(body)))
        return out
    end
    return pad!(out, append!(Vector{UInt8}(sign), body), length(sign) + length(body), S)
end

"Put the separators of the locale between groups of digits."
function groupdigits(body::Vector{UInt8}, L)
    stop = something(findfirst(b -> !isdigitbyte(b), body), length(body) + 1) - 1
    out = UInt8[]
    for i ∈ 1:stop
        push!(out, body[i])
        left = stop - i
        left > 0 && left % 3 == 0 && append!(out, codeunits(L.thousands))
    end
    return append!(out, view(body, stop+1:length(body)))
end

"""
Append an integer conversion. `digits` are those of the absolute value; `neg` says
whether it is negative, `iszero` whether the argument was exactly zero.
"""
function writeint!(out::Vector{UInt8}, digits::Vector{UInt8}, neg::Bool, zero::Bool, S::Spec, L)
    signed = S.conv == UInt8('d') || S.conv == UInt8('i')
    decimal = signed || S.conv == UInt8('u')
    decimal && S.quoted && !isempty(L.thousands) && (digits = groupdigits(digits, L))
    zerofill = S.zero && !S.haveprec && !S.left
    if signed
        sign = neg ? "-" : S.plus ? "+" : S.space ? " " : ""
        if S.haveprec && S.prec == 0 && zero
            body = Vector{UInt8}(sign)
            return pad!(out, body, length(body), S)
        end
        nz = S.haveprec ? S.prec - length(digits) : zerofill ? S.width - length(sign) - length(digits) : 0
        body = Vector{UInt8}(sign)
        append!(body, Iterators.repeated(UInt8('0'), max(0, nz)))
        append!(body, digits)
        return pad!(out, body, length(body), S)
    end
    octal = S.conv == UInt8('o'); hex = !octal && !decimal
    if S.haveprec && S.prec == 0 && zero && !(S.alt && octal)
        return pad!(out, UInt8[], 0, S)
    end
    body = UInt8[]
    S.haveprec && append!(body, Iterators.repeated(UInt8('0'), max(0, S.prec - length(digits))))
    append!(body, digits)
    prefix = !S.alt || decimal || zero ? "" : hex ? (S.conv == UInt8('X') ? "0X" : "0x") : body[1] == UInt8('0') ? "" : "0"
    if zerofill && !S.haveprec
        nz = S.width - length(prefix) - length(body)
        body = append!(fill(UInt8('0'), max(0, nz)), body)
    end
    body = append!(Vector{UInt8}(prefix), body)
    return pad!(out, body, length(body), S)
end

"Append the conversion `S` ( one of `d i o u x X` ) of a finite number."
function writeinteger!(out::Vector{UInt8}, x::Float64, S::Spec, L)
    t = trunc(x)
    S.haveprec && (S.zero = false)
    if S.conv == UInt8('d') || S.conv == UInt8('i')
        digits = -9.2e18 < t < 9.2e18 ? Vector{UInt8}(string(abs(unsafe_trunc(Int64, t)))) : fixeddigits(abs(t), 0)
        return writeint!(out, digits, t < 0, x == 0, S, L)
    end
    if t < 0
        fits = t ≥ -9.223372036854775808e18
        u = fits ? reinterpret(UInt64, unsafe_trunc(Int64, t)) : UInt64(0)
    else
        fits = t < 1.8446744073709551616e19
        u = fits ? unsafe_trunc(UInt64, t) : UInt64(0)
    end
    if !fits                                # no such integer: show it as a float
        S.conv == UInt8('u') ? (S.alt = false) : (S.quoted = false)
        S.conv = UInt8('g')
        return writefloat!(out, x, S, L)
    end
    return writeint!(out, unsigneddigits(u, S.conv), false, x == 0, S, L)
end

function unsigneddigits(u, conv::UInt8)
    s = string(u; base = conv == UInt8('o') ? 8 : conv == UInt8('u') ? 10 : 16)
    return Vector{UInt8}(conv == UInt8('X') ? uppercase(s) : s)
end

"Append a conversion of an infinity or of not-a-number, for which awk has its own words."
function writenan!(out::Vector{UInt8}, x::Union{Float64,BigFloat}, S::Spec)
    s = nanstring(x)
    0x41 ≤ S.conv ≤ 0x5a && (s = uppercase(s))
    return pad!(out, codeunits(s), 4, S)
end

# ----------------------------------------------------------------------------
# locale: only what awk's own output depends on

"Separators that `printf` uses for the flag `'` and under `--use-lc-numeric`."
struct NumLocale
    point::UInt8                # decimal point of the locale
    usepoint::UInt8             # decimal point in use without the flag `'`
    thousands::String
end

"The name of the locale for a category such as `LC_CTYPE`, from variables of the environment."
function localename(env, category::String)
    for name ∈ ("LC_ALL", category, "LANG")
        v = get(env, name, "")
        isempty(v) || return String(v)
    end
    return ""
end

"Whether the environment asks for single bytes as characters."
function bytelocale(env)
    name = localename(env, "LC_CTYPE")
    isempty(name) && return !Sys.iswindows()        # Windows sets no such variables, and its texts are UTF-8 for Julia
    (name == "C" || name == "POSIX") && return true
    return !occursin(r"utf-?8"i, name)
end

const POINTCOMMA = ("de", "nl", "it", "es", "pt", "da", "el", "tr", "id", "is", "sl", "hr", "sr", "ro", "ca", "gl", "vi", "mk")
const SPACECOMMA = ("fr", "ru", "uk", "pl", "cs", "sk", "sv", "nb", "nn", "no", "fi", "hu", "bg", "et", "lt", "lv", "be", "kk")

function NumLocale(uselocale::Bool, env = ENV)
    name = localename(env, "LC_NUMERIC")
    lang = first(split(name, ('_', '.', '@')))
    point, thousands = isempty(name) || name == "C" || name == "POSIX" || startswith(name, "C.") ? ('.', "") :
                       startswith(name, "de_CH") ? ('.', "’") : startswith(name, "es_MX") ? ('.', ",") :
                       lang ∈ POINTCOMMA ? (',', ".") : lang ∈ SPACECOMMA ? (',', "\u202f") : ('.', ",")
    return NumLocale(UInt8(point), uselocale ? UInt8(point) : UInt8('.'), thousands)
end
