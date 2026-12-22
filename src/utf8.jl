# Characters inside awk strings.
#
# An awk string is a Julia `String`, that is, a run of bytes. In a UTF-8 locale a
# character is a valid UTF-8 sequence; a byte that is not part of one counts as a
# character by itself. In byte mode ( option `-b`, or the C locale ) every byte is
# a character. Offsets in this file count bytes from 0.

"Code given to a byte that is not part of a valid UTF-8 sequence."
const BADBYTE = 0x80000000

@inline iscont(b::UInt8) = (b & 0xc0) == 0x80

"""
    decodechar(p, n, i) -> (code, len)

Decode the character that starts at byte offset `i` of the `n` bytes at `p`.
"""
@inline function decodechar(p::Ptr{UInt8}, n::Int, i::Int)
    b = unsafe_load(p, i + 1)
    b < 0x80 && return (UInt32(b), 1)
    return decodemulti(p, n, i, b)
end

@noinline function decodemulti(p::Ptr{UInt8}, n::Int, i::Int, b::UInt8)
    bad = (BADBYTE | UInt32(b), 1)
    b < 0xc2 && return bad
    len, code, low = b < 0xe0 ? (2, UInt32(b & 0x1f), 0x00000080) :
                     b < 0xf0 ? (3, UInt32(b & 0x0f), 0x00000800) :
                     b < 0xf8 ? (4, UInt32(b & 0x07), 0x00010000) :
                     b < 0xfc ? (5, UInt32(b & 0x03), 0x00200000) :
                     b < 0xfe ? (6, UInt32(b & 0x01), 0x04000000) : (1, 0x00000000, 0x00000000)
    (len == 1 || i + len > n) && return bad
    for k ∈ 1:len-1
        c = unsafe_load(p, i + k + 1)
        iscont(c) || return bad
        code = (code << 6) | UInt32(c & 0x3f)
    end
    ( code < low || 0x0000d800 ≤ code ≤ 0x0000dfff ) && return bad
    return (code, len)
end

"Number of bytes of the character at byte offset `i`."
@inline function charwidth(p::Ptr{UInt8}, n::Int, i::Int, bytemode::Bool)
    (bytemode || unsafe_load(p, i + 1) < 0x80) && return 1
    return decodemulti(p, n, i, unsafe_load(p, i + 1))[2]
end

"Append the UTF-8 form of a code point ( or the bad byte that it stands for )."
function pushchar!(out::Vector{UInt8}, code::UInt32)
    if code < 0x80
        push!(out, code % UInt8)
    elseif code ≥ BADBYTE
        push!(out, code % UInt8)
    elseif code < 0x800
        push!(out, 0xc0 | (code >> 6) % UInt8, 0x80 | (code & 0x3f) % UInt8)
    elseif code < 0x10000
        push!(out, 0xe0 | (code >> 12) % UInt8, 0x80 | ((code >> 6) & 0x3f) % UInt8, 0x80 | (code & 0x3f) % UInt8)
    elseif code < 0x200000
        push!(out, 0xf0 | (code >> 18) % UInt8, 0x80 | ((code >> 12) & 0x3f) % UInt8,
              0x80 | ((code >> 6) & 0x3f) % UInt8, 0x80 | (code & 0x3f) % UInt8)
    elseif code < 0x4000000
        push!(out, 0xf8 | (code >> 24) % UInt8)
        for s ∈ (18, 12, 6, 0)
            push!(out, 0x80 | ((code >> s) & 0x3f) % UInt8)
        end
    else
        push!(out, 0xfc | (code >> 30) % UInt8)
        for s ∈ (24, 18, 12, 6, 0)
            push!(out, 0x80 | ((code >> s) & 0x3f) % UInt8)
        end
    end
    return out
end

"Whether the `n` bytes at `p` are all ASCII."
@inline function asciibytes(p::Ptr{UInt8}, n::Int)
    i = 0
    while i + 32 ≤ n
        q = Ptr{UInt64}(p + i)
        x = unsafe_load(q, 1) | unsafe_load(q, 2) | unsafe_load(q, 3) | unsafe_load(q, 4)
        x & 0x8080808080808080 == 0 || return false
        i += 32
    end
    acc = 0x00
    while i < n
        acc |= unsafe_load(p, i + 1)
        i += 1
    end
    return acc < 0x80
end
asciibytes(s::String) = GC.@preserve s asciibytes(pointer(s), ncodeunits(s))

"Number of characters in the `n` bytes at `p`."
function charcount(p::Ptr{UInt8}, n::Int, bytemode::Bool)
    (bytemode || asciibytes(p, n)) && return n
    i = 0; k = 0
    while i < n
        i += charwidth(p, n, i, false)
        k += 1
    end
    return k
end
charcount(s::String, bytemode::Bool) = GC.@preserve s charcount(pointer(s), ncodeunits(s), bytemode)

"Byte offset reached after `k` characters from byte offset `i` ( at most `n` )."
function skipchars(p::Ptr{UInt8}, n::Int, i::Int, k::Int, bytemode::Bool)
    bytemode && return min(n, i + min(k, n))
    while k > 0 && i < n
        i += charwidth(p, n, i, false)
        k -= 1
    end
    return i
end

"Bytes `from` up to but not including `to` ( offsets from 0 ) of `s` as a new string."
@inline function slice(s::String, from::Int, to::Int)
    from ≥ to && return ""
    (from == 0 && to == ncodeunits(s)) && return s
    return GC.@preserve s unsafe_string(pointer(s) + from, to - from)
end

# ----------------------------------------------------------------------------
# letter case and character classes

validchar(code::UInt32) = code < 0xd800 || 0xe000 ≤ code ≤ 0x10ffff

@inline function lowercode(c::UInt32)
    c < 0x80 && return 0x41 ≤ c ≤ 0x5a ? c + 0x20 : c
    return validchar(c) ? UInt32(lowercase(Char(c))) : c
end
@inline function uppercode(c::UInt32)
    c < 0x80 && return 0x61 ≤ c ≤ 0x7a ? c - 0x20 : c
    c == 0xdf && return c                   # sharp s has no single upper case letter in awk
    return validchar(c) ? UInt32(uppercase(Char(c))) : c
end

"Apply a case mapping to every character of `s`."
function mapcase(s::String, upper::Bool, bytemode::Bool)
    n = ncodeunits(s)
    lo, hi, d = upper ? (0x61, 0x7a, 0xe0) : (0x41, 0x5a, 0x20)
    GC.@preserve s begin
        p = pointer(s)
        if bytemode || asciibytes(p, n)
            changed = false
            for i ∈ 1:n
                b = unsafe_load(p, i)
                changed |= (lo ≤ b ≤ hi)
            end
            changed || return s
            out = Base.StringVector(n)
            @inbounds for i ∈ 1:n
                b = unsafe_load(p, i)
                out[i] = lo ≤ b ≤ hi ? b + d : b
            end
            return String(out)
        end
        out = sizehint!(UInt8[], n)
        i = 0
        while i < n
            c, len = decodechar(p, n, i)
            pushchar!(out, c ≥ BADBYTE ? 0x0000fffd : upper ? uppercode(c) : lowercode(c))
            i += len
        end
        return String(out)
    end
end

# The character classes of `[:name:]`, as bits.
const CLASSNAMES = ("alpha", "digit", "alnum", "upper", "lower", "space", "blank",
                    "punct", "print", "graph", "cntrl", "xdigit")
const CLS_ALPHA, CLS_DIGIT, CLS_ALNUM, CLS_UPPER, CLS_LOWER, CLS_SPACE, CLS_BLANK,
      CLS_PUNCT, CLS_PRINT, CLS_GRAPH, CLS_CNTRL, CLS_XDIGIT = ntuple(i -> UInt16(1) << (i - 1), 12)
const CLS_WORD = UInt16(1) << 12          # letters, digits, underscore: `\w`

classbit(name::AbstractString) = (k = findfirst(==(name), CLASSNAMES); k ≡ nothing ? UInt16(0) : UInt16(1) << (k - 1))

function asciiclass(b::UInt32)
    m = UInt16(0)
    up = 0x41 ≤ b ≤ 0x5a; lo = 0x61 ≤ b ≤ 0x7a; dg = 0x30 ≤ b ≤ 0x39
    (up || lo) && (m |= CLS_ALPHA)
    dg && (m |= CLS_DIGIT | CLS_XDIGIT)
    (up || lo || dg) && (m |= CLS_ALNUM)
    (up || lo || dg || b == 0x5f) && (m |= CLS_WORD)
    up && (m |= CLS_UPPER)
    lo && (m |= CLS_LOWER)
    (b == 0x20 || 0x09 ≤ b ≤ 0x0d) && (m |= CLS_SPACE)
    (b == 0x20 || b == 0x09) && (m |= CLS_BLANK)
    (0x21 ≤ b ≤ 0x7e && !(up || lo || dg)) && (m |= CLS_PUNCT)
    0x20 ≤ b ≤ 0x7e && (m |= CLS_PRINT)
    0x21 ≤ b ≤ 0x7e && (m |= CLS_GRAPH)
    (b < 0x20 || b == 0x7f) && (m |= CLS_CNTRL)
    (0x41 ≤ b ≤ 0x46 || 0x61 ≤ b ≤ 0x66) && (m |= CLS_XDIGIT)
    return m
end
const ASCIICLASS = ntuple(i -> asciiclass(UInt32(i - 1)), 128)

# Characters outside the letter categories that count as letters ( mostly vowel
# signs and other marks, and the circled letters ), and letters that count as lower
# case without having a case mapping. Each entry is the distance from the end of the
# previous range, in base 36, then `+` and the number of further characters.
const MARKLETTERS = """
    n9 u+c g1+d 2 2+1 2+1 2 21+a 1d+c 2+6 h 2u+6 5+7 5 10+1a 2v+a 2u+1 4+h 2z 1p+b 4+6
    7+23 3+e 2+1 6+e u+2 1n+e b+c u+2 1n+e 5+10 c+2 1n+e m+1 n+2 5+2 1n+e a+d v+22 b 15+4
    1m+e 9+e u+2 1n+e 9+1a 1n+e b b+1 u+2 24+10 1q+9 j 2s+8 2+1 h 4k+i a+1b 33+b 2 3+3
    o+1z 19x+1 v+1 v+x 1v+i 59+4z 67+4 1m+9 3+j 23+1 c+2 1e+4 1d+e 1p+15 3+1 1m+a 1f+i
    bh+x 1c2+1f 1rr+v nsl+7 z+1 9v 9+s 2h+1v 2 1m+17 t+b 1a+3 1d+b 12+2w 1a+1v 19+4 6 6m+7
    fn8 1nc+4 1af+e lx+1x 8y+1 26+2 78+1x 1a+1 c+1k a 1q+1e j+1 1m+1r f+1 2l+8 3 7+3 4e+9
    o+3 1n+e b+c 2d+l 2w+c 2+2 2z+h 6m+f u+2q 2 2z+a 2w+d 76+c 6w+c 4+2 3z+e 5+12 17+9 j+1y
    5l+7 5k+f 2c+4v 2 4+27 9p+3 a+1s d0e+g 2sh+1v 2m+1 f59 6zm+3z 190+i gi 1k9+p 7+p 7+p"""
const LOWERLETTERS = """
    4q g dy+8 8+1 v+4 2p 1h 2o2 2eo+1q e z+10 j6 e h+c tw+p 1hv+1 o4f+1 5v 3l+3 4+1 o3+3 a
    i6v 3+2 2+15 2+8 16ra+1p"""

function decoderanges(text::String)
    ranges = UnitRange{UInt32}[]
    last = 0
    for w ∈ split(text)
        gap, extra = '+' ∈ w ? split(w, '+') : (w, "0")
        from = last + parse(Int, gap; base = 36)
        last = from + parse(Int, extra; base = 36)
        push!(ranges, UInt32(from):UInt32(last))
    end
    return ranges
end
const MARKLETTERRANGES = decoderanges(MARKLETTERS)
const LOWERLETTERRANGES = decoderanges(LOWERLETTERS)

function inranges(c::UInt32, ranges::Vector{UnitRange{UInt32}})
    lo, hi = 1, length(ranges)
    while lo ≤ hi
        mid = (lo + hi) >>> 1
        r = @inbounds ranges[mid]
        c < first(r) ? (hi = mid - 1) : c > last(r) ? (lo = mid + 1) : return true
    end
    return false
end

"Bits of all classes that the character `c` belongs to."
function charclass(c::UInt32)
    c < 0x80 && return ASCIICLASS[c+1]
    validchar(c) || return UInt16(0)
    ch = Char(c)
    U = Base.Unicode
    m = UInt16(0)
    cat = U.category_code(ch)
    cat == U.UTF8PROC_CATEGORY_CN && return m
    cat == U.UTF8PROC_CATEGORY_CC && return CLS_CNTRL
    (c == 0x2028 || c == 0x2029) && return CLS_CNTRL | CLS_SPACE
    if cat == U.UTF8PROC_CATEGORY_ZS
        # the no-break spaces are not white space
        (c == 0xa0 || c == 0x2007 || c == 0x202f) && return CLS_PRINT | CLS_GRAPH | CLS_PUNCT
        return CLS_PRINT | CLS_SPACE | CLS_BLANK
    end
    m = CLS_PRINT | CLS_GRAPH
    letter = isletter(ch) || cat == U.UTF8PROC_CATEGORY_NL || cat == U.UTF8PROC_CATEGORY_ND ||
             inranges(c, MARKLETTERRANGES)
    letter || return m | CLS_PUNCT
    m |= CLS_ALPHA | CLS_ALNUM | CLS_WORD
    if cat ≠ U.UTF8PROC_CATEGORY_ND
        u = uppercase(ch); l = lowercase(ch)
        (cat == U.UTF8PROC_CATEGORY_LL || (u ≠ ch && l == ch) || inranges(c, LOWERLETTERRANGES) ||
         c == 0x1c5 || c == 0x1c8 || c == 0x1cb || c == 0x1f2) && (m |= CLS_LOWER)
        (cat == U.UTF8PROC_CATEGORY_LU || (l ≠ ch && u == ch) || cat == U.UTF8PROC_CATEGORY_LT ||
         0x24b6 ≤ c ≤ 0x24cf || 0x1f130 ≤ c ≤ 0x1f149 || 0x1f150 ≤ c ≤ 0x1f169 || 0x1f170 ≤ c ≤ 0x1f189) &&
            (m |= CLS_UPPER)
    end
    return m
end

@inline isword(c::UInt32) = c < 0x80 ? ASCIICLASS[c+1] & CLS_WORD ≠ 0 : charclass(c) & CLS_WORD ≠ 0
