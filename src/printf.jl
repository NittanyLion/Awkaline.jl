# `printf`: interpreting the format.

mutable struct FormatState
    from::Int                   # the arguments are `I.vals[from+1:from+count]`
    count::Int
    next::Int                   # number of the next argument
    dollar::Bool                # `%1\$s` has been used
end

struct TooFew end

const MIXEDDOLLAR = "must use `count\$' on all formats or none"

function nextarg(I::Interp, F::FormatState, argnum::Int)
    if argnum > 0
        F.next > 1 && fatal(I, MIXEDDOLLAR)
        return argnum
    elseif F.dollar
        fatal(I, MIXEDDOLLAR)
    elseif F.next > F.count
        return 0
    end
    F.next += 1
    return F.next - 1
end

"""
    formatargs!(out, I, fmt, from)

Append what `printf` makes of the format and the values `I.vals[from+1:end]`.
"""
function formatargs!(out::Vector{UInt8}, I::Interp{N}, fmt::String, from::Int) where {N}
    F = FormatState(from, length(I.vals) - from, 1, false)
    n = ncodeunits(fmt)
    GC.@preserve fmt begin
        p = pointer(fmt)
        i = 0                                   # offset of the next byte
        s0 = 0                                  # start of the text not yet copied
        done = true
        while i < n
            i = findbyte(p, n, i, UInt8('%'))
            i < n || break
            i > s0 && pushbytes!(out, p + s0, i - s0)
            s0 = i
            i += 1
            i == n && (done = false; break)
            # the two most common cases
            b = unsafe_load(p, i + 1)
            if (b == UInt8('s') || b == UInt8('d')) && F.next ≤ F.count && !F.dollar
                v = I.vals[from+F.next]
                if b == UInt8('s')
                    F.next += 1
                    appendtext!(out, I, v)
                    s0 = i += 1
                    done = true
                    continue
                elseif v.tag == T_NUM && N ≡ Float64 && isintegral(v.num)
                    F.next += 1
                    pushint!(out, unsafe_trunc(Int, v.num))
                    s0 = i += 1
                    done = true
                    continue
                end
            end
            i, done = conversion!(out, I, F, fmt, p, n, i)
            done && (s0 = i)
        end
        n > s0 && pushbytes!(out, p + s0, n - s0)
        if I.opts.lint
            done || lint(I, "[s]printf: format specifier does not have control letter")
            F.next ≤ F.count && lint(I, "too many arguments supplied for format string")
        end
    end
    return out
end

@inline function pushbytes!(out::Vector{UInt8}, p::Ptr{UInt8}, n::Int)
    k = length(out)
    resize!(out, k + n)
    GC.@preserve out unsafe_copyto!(pointer(out, k + 1), p, n)
    return out
end
@inline pushstring!(out::Vector{UInt8}, s::String) = GC.@preserve s pushbytes!(out, pointer(s), ncodeunits(s))

"Append the decimal digits of an integer."
function pushint!(out::Vector{UInt8}, x::Int)
    0 ≤ x < 10 && return push!(out, 0x30 + x % UInt8)
    if 0 ≤ x < 1024
        return pushstring!(out, @inbounds SMALLINTS[x+1])
    end
    x == typemin(Int) && return pushstring!(out, string(x))
    neg = x < 0
    u = abs(x) % UInt
    nd = ndigits(u)
    k = length(out)
    resize!(out, k + nd + neg)
    neg && (out[k+1] = UInt8('-'))
    j = k + nd + neg
    while true
        u, r = divrem(u, UInt(10))
        @inbounds out[j] = 0x30 + r % UInt8
        j -= 1
        u == 0 && break
    end
    return out
end

"Append the text of a value ( as `CONVFMT` has it )."
@inline function appendtext!(out::Vector{UInt8}, I::Interp{N}, v::Value{N}) where {N}
    t = v.tag
    if t == T_STR || t == T_INPUT || t == T_STRNUM
        pushstring!(out, v.obj::String)
    elseif N ≡ Float64 && t == T_NUM && isintegral(v.num)
        pushint!(out, unsafe_trunc(Int, v.num))
    else
        pushstring!(out, tostrslow(I, v))
    end
    return
end

@noinline function toofew(I::Interp, fmt::String, i::Int)
    fatal(I, string("not enough arguments to satisfy format string\n\t`", fmt, "'\n\t", " "^(i - 1),
                    "^ ran out for this one"))
end

"""
One directive, whose text after the `%` starts at offset `i`. Returns the offset at
which to go on, and whether a conversion took place; if not, the text is copied.
"""
function conversion!(out::Vector{UInt8}, I::Interp{N}, F::FormatState, fmt::String, p::Ptr{UInt8}, n::Int, i::Int) where {N}
    S = I.spec
    S.left = S.alt = S.zero = S.space = S.plus = S.quoted = S.haveprec = false
    S.width = 0; S.prec = 0
    seen = UInt32(0)                            # modifiers
    cstyle = I.opts.posix
    capital = false
    argnum = 0
    state = 1                                   # 1: flags and width, 2: precision, 3: what follows
    while i < n
        b = unsafe_load(p, i + 1)
        i += 1
        if b == UInt8('%')
            if I.opts.lint && (S.width > 0 || S.haveprec)
                what = S.width == 0 ? "precision is" : S.haveprec ? "field width and precision are" : "field width is"
                lint(I, "$what ignored for `%%' specifier")
            end
            push!(out, b)
            return (i, true)
        elseif isdigitbyte(b)
            if b == UInt8('0')
                state == 1 && (S.zero = true)
                S.left && continue
            end
            state == 3 && return (i, false)
            x = S.prec < 0 ? -1 : Int(b - 0x30)
            while i < n && isdigitbyte(unsafe_load(p, i + 1))
                x < 0 || (x = min(10x + Int(unsafe_load(p, i + 1) - 0x30), 2^40))
                i += 1
            end
            if state == 1
                S.width = x
            else
                S.prec = max(x, 0)
                x < 0 && (S.haveprec = false)
                state = 3
            end
            i == n && return (i, false)
        elseif b == UInt8('$')
            I.opts.traditional && fatal(I, "`\$' is not permitted in awk formats")
            argnum = state == 1 ? S.width : S.prec
            state == 1 ? (S.width = 0) : (S.prec = 0)
            F.dollar = true
            argnum ≤ 0 && fatal(I, "argument index with `\$' must be > 0")
            argnum > F.count && fatal(I, "argument index $argnum greater than total number of supplied arguments")
        elseif b == UInt8('*')
            state == 3 && return (i, false)
            positional = !I.opts.traditional && i < n && isdigitbyte(unsafe_load(p, i + 1))
            !I.opts.traditional && F.dollar && !positional && fatal(I, "fatal: " * MIXEDDOLLAR)
            if positional
                k = 0
                while i < n && isdigitbyte(unsafe_load(p, i + 1))
                    k = min(10k + Int(unsafe_load(p, i + 1) - 0x30), 2^40)
                    i += 1
                end
                (i < n && unsafe_load(p, i + 1) == UInt8('$')) ||
                    fatal(I, "no `\$' supplied for positional field width or precision")
                i += 1
                k > F.count && toofew(I, fmt, i)
            else
                k = nextarg(I, F, argnum)
                k == 0 && toofew(I, fmt, i)
            end
            x = k == 0 ? 0 : toint(I, tonum(I, I.vals[F.from+k]))
            if state == 1
                x < 0 && (S.left = true)
                S.width = abs(x)
            else
                S.haveprec = x ≥ 0
                S.prec = max(x, 0)
                state = 3
            end
        elseif b == UInt8('.')
            state == 1 || return (i, false)
            state = 2
            S.haveprec = true
        elseif b == UInt8('-')
            S.prec < 0 && return (i, false)
            if state == 2
                S.prec = -1
                continue
            end
            S.left = true
            state == 1 || return (i, false)
        elseif b == UInt8(' ') || b == UInt8('+') || b == UInt8('#') || b == UInt8('\'')
            b == UInt8(' ') ? (S.space = true) : b == UInt8('+') ? (S.plus = true) :
                b == UInt8('#') ? (S.alt = true) : (S.quoted = true)
            state == 1 || return (i, false)
        elseif b ∈ b"DHhjLltwz"
            bit = UInt32(1) << (b & 0x1f)
            b ∈ b"HL" && (bit <<= 1)            # so that `h` and `H`, `l` and `L` differ
            seen & bit == 0 || return (i, false)
            I.opts.lint && lintonce(I, Symbol("modifier ", Char(b)), "`$(Char(b))' is meaningless in awk formats; ignored")
            I.opts.posix && fatal(I, "`$(Char(b))' is not permitted in POSIX awk formats")
            seen |= bit
        elseif b == UInt8('P')
            capital && return (i, false)
            capital = true                  # no effect in this version of gawk
        elseif b ∈ b"cCsSdiouxXaAeEfFgG"
            k = nextarg(I, F, argnum)
            k == 0 && toofew(I, fmt, i)
            v = I.vals[F.from+k]
            S.prec < 0 && (S.haveprec = false; S.prec = 0)
            b == UInt8('C') && (b = UInt8('c'))
            b == UInt8('S') && (b = UInt8('s'))
            S.conv = b
            I.opts.lint && lintconversion(I, v, b)
            if b == UInt8('c')
                convertchar!(out, I, v, S)
            elseif b == UInt8('s')
                convertstring!(out, I, tostr(I, v), S)
            else
                convertnumber!(out, I, tonum(I, v), S, cstyle)
            end
            return (i, true)
        else
            I.opts.lint && (b | 0x20) ∈ UInt8('a'):UInt8('z') &&
                lint(I, "ignoring unknown format specifier character `$(Char(b))': no argument converted")
            return (i, false)
        end
    end
    return (i, false)
end

"Warnings about a value for the conversion `%c`, where `c` is any letter but `s`."
function lintconversion(I::Interp, v::Value, c::UInt8)
    c == UInt8('s') && return
    c ∈ b"aA" && lintonce(I, :hexformat, "%$(Char(c)) format is POSIX standard but not portable to other awks")
    if c == UInt8('c')
        v = settle(I, v)
        isnumber(v) || return
        code = lowbits(I, v.num)
        !I.opts.bytemode && (code ≥ 0x110000 || 0xd800 ≤ code ≤ 0xdfff) &&
            lint(I, "[s]printf: value $(numtext(I.locale, Float64(v.num))) is not a valid wide character")
        return
    end
    x = tonum(I, v)
    isfinite(x) || lint(I, "[s]printf: value $(nanstring(x)) is out of range for `%$(Char(c))' format")
    return
end

"The integer that C makes of a number."
@inline toint(::Interp{Float64}, x::Float64) = -9.2e18 < x < 9.2e18 ? unsafe_trunc(Int, x) : typemin(Int)
toint(::Interp{Big}, x::BigInt) = typemin(Int) ≤ x ≤ typemax(Int) ? Int(x) : flipsign((abs(x) & typemax(Int)) % Int, x)
toint(I::Interp{Big}, x::BigFloat) = isnan(x) ? 0 : isinf(x) ? (x > 0 ? typemax(Int) : typemin(Int)) :
    toint(I, round(BigInt, x, arithmetic(I).mode))

function spaces!(out::Vector{UInt8}, k::Int)
    k > 0 || return
    at = length(out)
    resize!(out, at + k)
    fill!(view(out, at+1:at+k), 0x20)
    return
end

function convertchar!(out::Vector{UInt8}, I::Interp{N}, v::Value{N}, S::Spec) where {N}
    v = settle(I, v)
    if isnumber(v) || v.tag == T_UNINIT || v.tag == T_NEW
        code = lowbits(I, v.num)
        tmp = UInt8[]
        if !I.opts.bytemode && code < 0x80000000 && !(0xd800 ≤ code ≤ 0xdfff)
            pushchar!(tmp, code)
        else
            push!(tmp, code % UInt8)
        end
        fill = S.width - length(tmp)
        S.left || spaces!(out, fill)
        append!(out, tmp)
        S.left && spaces!(out, fill)
        return
    end
    s = tostr(I, v)
    len = isempty(s) ? 0 : GC.@preserve s charwidth(pointer(s), ncodeunits(s), 0, I.opts.bytemode)
    S.left || spaces!(out, S.width - 1)
    isempty(s) ? push!(out, 0x00) : append!(out, view(codeunits(s), 1:len))
    S.left && spaces!(out, S.width - 1)
    return
end
@inline lowbits(::Interp, x::Float64) = -9.2e18 < x < 9.2e18 ? unsafe_trunc(Int, x) % UInt32 :
                              0 ≤ x < 1.8446744073709551616e19 ? unsafe_trunc(UInt64, x) % UInt32 : UInt32(0)
lowbits(I::Interp{Big}, x::BigInt) = lowbits(I, Float64(x))
lowbits(I::Interp{Big}, x::BigFloat) = isfinite(x) && x > 0 ? lowbits(I, round(BigInt, x, arithmetic(I).mode)) : UInt32(0)

function convertstring!(out::Vector{UInt8}, I::Interp, s::String, S::Spec)
    n = ncodeunits(s)
    S.width == 0 && !S.haveprec && return pushstring!(out, s)
    chars = charcount(s, I.opts.bytemode)
    if S.haveprec && S.prec < chars
        chars = S.prec
        n = GC.@preserve s skipchars(pointer(s), n, 0, chars, I.opts.bytemode)
    end
    S.left || spaces!(out, S.width - chars)
    GC.@preserve s pushbytes!(out, pointer(s), n)
    S.left && spaces!(out, S.width - chars)
    return
end

function convertnumber!(out::Vector{UInt8}, I::Interp{Float64}, x::Float64, S::Spec, cstyle::Bool)
    c = S.conv
    if !isfinite(x)
        writespecial!(out, x, S, cstyle)
    elseif c ∈ b"dioxXu"
        writeinteger!(out, x, S, I.locale)
    else
        c == UInt8('F') && (S.conv = UInt8('f'))
        writefloat!(out, x, S, I.locale)
    end
    return
end

"Append a conversion of an infinity or of not-a-number."
function writespecial!(out::Vector{UInt8}, x::Union{Float64,BigFloat}, S::Spec, cstyle::Bool)
    cstyle || return writenan!(out, x, S)
    s = isnan(x) ? "nan" : "inf"
    s = string(signbit(x) ? "-" : S.plus ? "+" : S.space ? " " : "", s)
    0x41 ≤ S.conv ≤ 0x5a && S.conv ≠ UInt8('X') && (s = uppercase(s))
    return pad!(out, codeunits(s), ncodeunits(s), S)
end

"The text of a number that is not an integer in the format `fmt` ( `CONVFMT` or `OFMT` )."
function formatnumber(I::Interp{N}, x::N, fmt::String) where {N}
    base = length(I.vals)
    push!(I.vals, number(N, x))
    s = String(formatargs!(UInt8[], I, fmt, base))
    resize!(I.vals, base)
    return s
end
