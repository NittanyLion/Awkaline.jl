# `strftime`, `mktime` and `systime`.

"Directives that stand for several others, in the locale `C` and in American English."
const COMPOSED = Dict{UInt8,String}(UInt8('c') => "%a %b %e %H:%M:%S %Y", UInt8('r') => "%I:%M:%S %p", UInt8('x') => "%m/%d/%y", UInt8('X') => "%H:%M:%S")
const AMERICAN = Dict{UInt8,String}(UInt8('c') => "%a %d %b %Y %r %Z", UInt8('r') => "%I:%M:%S %p", UInt8('x') => "%m/%d/%Y", UInt8('X') => "%r")

"The directives of a locale that are known here, and otherwise `nothing`: then the C library writes the names and the directives made of others, in the language of Julia's own process."
composed(locale::String) = locale ∈ ("", "C", "POSIX") || startswith(locale, "C.") ? COMPOSED : startswith(locale, "en_US") ? AMERICAN : nothing

"The week of the year by ISO 8601 at a moment, and before it the year that this week belongs to."
function isoweek(m::Moment)
    year = m.year + 1900
    start(y) = mod(y + fld(y, 4) - fld(y, 100) + fld(y, 400), 7)
    weeks(y) = start(y) == 4 || start(y - 1) == 3 ? 53 : 52
    week = (m.yday - mod(m.wday + 6, 7) + 10) ÷ 7
    week < 1 && return (year - 1, weeks(year - 1))
    week > weeks(year) && return (year + 1, 1)
    return (year, week)
end

"""
    numbered(m, c)

What the directive `c` stands for at the moment `m`, for the directives that are the same in every
language, written as the C library of GNU does. `nothing` when there is no such directive.
"""
function numbered(m::Moment, c::UInt8)
    two(n) = lpad(string(n), 2, '0')
    blank(n) = lpad(string(n), 2)
    year = m.year + 1900
    return c == UInt8('Y') ? string(year) :
           c == UInt8('C') ? two(fld(year, 100)) :
           c == UInt8('y') ? two(mod(year, 100)) :
           c == UInt8('m') ? two(m.month + 1) :
           c == UInt8('d') ? two(m.mday) :
           c == UInt8('e') ? blank(m.mday) :
           c == UInt8('H') ? two(m.hour) :
           c == UInt8('I') ? two(mod1(m.hour, 12)) :
           c == UInt8('k') ? blank(m.hour) :
           c == UInt8('l') ? blank(mod1(m.hour, 12)) :
           c == UInt8('M') ? two(m.min) :
           c == UInt8('S') ? two(m.sec) :
           c == UInt8('j') ? lpad(string(m.yday + 1), 3, '0') :
           c == UInt8('u') ? string(mod1(m.wday, 7)) :
           c == UInt8('w') ? string(m.wday) :
           c == UInt8('U') ? two((m.yday + 7 - m.wday) ÷ 7) :
           c == UInt8('W') ? two((m.yday + 7 - mod(m.wday + 6, 7)) ÷ 7) :
           c == UInt8('G') ? string(isoweek(m)[1]) :
           c == UInt8('g') ? two(mod(isoweek(m)[1], 100)) :
           c == UInt8('V') ? two(isoweek(m)[2]) :
           c == UInt8('D') ? string(two(m.month + 1), '/', two(m.mday), '/', two(mod(year, 100))) :
           c == UInt8('F') ? string(year, '-', two(m.month + 1), '-', two(m.mday)) :
           c == UInt8('R') ? string(two(m.hour), ':', two(m.min)) :
           c == UInt8('T') ? string(two(m.hour), ':', two(m.min), ':', two(m.sec)) :
           c == UInt8('n') ? "\n" : c == UInt8('t') ? "\t" : c == UInt8('%') ? "%" : nothing
end

"""
    directive(K, m, text)

What a directive such as `%B` or `%Ec` stands for at the moment `m`, or the directive itself
when there is no such thing.
"""
function directive(K::Clock, m::Moment, text::String)
    c = codeunit(text, ncodeunits(text))
    if ncodeunits(text) > 2                 # with the modifier `E` or `O`, which few directives have
        c ∈ (codeunit(text, 2) == UInt8('E') ? b"%CPRTXYZcnprstuxyz" : b"%BCGHIMPRSTUVWZbdeghjklmnprstuwyz") && ncodeunits(text) == 3 || return text
    end
    if c == UInt8('Z')
        return m.zone
    elseif c == UInt8('z')
        minutes = abs(m.offset) ÷ 60
        return string(m.offset < 0 ? '-' : '+', lpad(string(minutes ÷ 60 * 100 + minutes % 60), 4, '0'))
    elseif c == UInt8('s')
        return string(localseconds(K, m.year + 1900, m.month, m.mday, m.hour, m.min, m.sec, Int(m.summer)))
    elseif K.composed ≢ nothing
        c == UInt8('a') && return dayabbr(mod1(m.wday, 7))
        c == UInt8('A') && return dayname(mod1(m.wday, 7))
        (c == UInt8('b') || c == UInt8('h')) && return monthabbr(m.month + 1)
        c == UInt8('B') && return monthname(m.month + 1)
        c == UInt8('p') && return m.hour < 12 ? "AM" : "PM"
        c == UInt8('P') && return m.hour < 12 ? "am" : "pm"
        parts = get(K.composed, c, "")
        isempty(parts) || return replace(parts, r"%." => d -> directive(K, m, String(d)))
    end
    if K.composed ≢ nothing || (ncodeunits(text) == 2 && c ∉ b"aAbBhpPcrxX")
        return something(numbered(m, c), text)
    end
    tm = Libc.TmStruct(m.sec, m.min, m.hour, m.mday, m.month, m.year, m.wday, m.yday, m.summer)
    zone = m.zone
    GC.@preserve tm zone begin
        if Sys.isunix()                     # the C library looks for the zone behind the other fields
            p = Ptr{Int}(pointer_from_objref(tm)) + cld(36, sizeof(Int)) * sizeof(Int)
            unsafe_store!(p, m.offset)
            unsafe_store!(p + sizeof(Int), Int(UInt(pointer(zone)) % Int))
        end
        return Libc.strftime(text, tm)
    end
end

"""
    formattime(K, format, t, utc)

The time `t`, in seconds since 1970, according to a format of `strftime`. The
directives are handled one by one, so that the length of the result has no limit.
"""
function formattime(K::Clock, format::String, t::Int, utc::Bool)
    m = utc ? utctime(t) : localtime(K, t)
    m ≡ nothing && return ""
    b = codeunits(format)
    n = length(b)
    out = UInt8[]
    i = 1
    while i ≤ n
        if b[i] ≠ UInt8('%') || i == n
            push!(out, b[i])
            i += 1
            continue
        end
        start = i
        i += 1
        flag = 0x00                         # the last of the flags counts
        upper = swap = false
        while i ≤ n && b[i] ∈ b"_-0^#"
            b[i] == UInt8('^') ? (upper = true) : b[i] == UInt8('#') ? (swap = true) : (flag = b[i])
            i += 1
        end
        width = -1
        while i ≤ n && isdigitbyte(b[i])
            width = min(10 * max(width, 0) + Int(b[i] - 0x30), 1 << 20)
            i += 1
        end
        from = i
        i ≤ n && b[i] ∈ b"EO" && (i += 1)
        if i > n || !(isalphabyte(b[i]) || b[i] == UInt8('%'))
            append!(out, codeunits(padtime(String(b[start:min(i, n)]), flag, width, upper, false, 0x00)))
            i += 1
            continue
        end
        c = b[i]
        i += 1
        bare = string('%', String(b[from:i-1]))
        text = directive(K, m, bare)
        if text == bare                     # not a directive
            text = String(b[start:i-1])
            c = 0x00
        end
        append!(out, codeunits(padtime(text, flag, width, upper, swap, c)))
    end
    return String(out)
end

"""
The text of the directive `c` with a flag and a width, as in the C library of GNU: the flag
`0` fills with zeros, `_` with blanks, and `-` leaves out what fills a number by itself.
"""
function padtime(text::String, flag::UInt8, width::Int, upper::Bool, swap::Bool, c::UInt8)
    if swap && c ∈ b"pZ"
        text = lowercase(text)
    elseif (upper && c ≠ UInt8('P')) || (swap && c ∈ b"aAbBh")
        text = uppercase(text)
    end
    fill = flag == UInt8('0') ? '0' : ' '
    pad(text, width) = fill^max(width - length(text), 0) * text
    if c == UInt8('z')                      # the sign and the digits are filled one by one
        digits = padtime(text[2:end], flag, width, false, false, UInt8('Y'))
        return string(pad(text[1:1], width), digits)
    elseif c ∈ b"CdegGHIjklmSMuUVwWyY"
        minimum = length(text)
        sign = startswith(text, '-') ? "-" : ""
        text = lstrip(text, ['0', ' ', '-'])
        isempty(text) && (text = "0")
        flag == 0x00 && c ∉ b"ekl" && (fill = '0')
        flag == UInt8('-') && (minimum = 0)
        width = max(minimum, width)
        return fill == ' ' ? pad(sign * text, width) : sign * pad(text, width - length(sign))
    end
    return pad(text, width)
end

"The numbers at the start of `YYYY MM DD HH MM SS [DST]`."
function scantime(s::String)
    out = Int[]
    b = codeunits(s)
    i = 1
    n = length(b)
    while length(out) < 7
        while i ≤ n && (b[i] == 0x20 || 0x09 ≤ b[i] ≤ 0x0d)
            i += 1
        end
        neg = false
        if i ≤ n && (b[i] == UInt8('-') || b[i] == UInt8('+'))
            neg = b[i] == UInt8('-')
            i += 1
        end
        i ≤ n && isdigitbyte(b[i]) || break
        x = 0
        while i ≤ n && isdigitbyte(b[i])
            x = min(10x + Int(b[i] - 0x30), 10^17)
            i += 1
        end
        push!(out, neg ? -x : x)
    end
    return out
end

"Seconds since 1970, or −1."
function maketime(K::Clock, s::String, utc::Bool)
    x = scantime(s)
    length(x) < 6 && return -1
    year, month, day, hour, minute, second = x
    dst = length(x) > 6 ? x[7] : -1
    typemin(Int32) + 1900 ≤ year ≤ typemax(Int32) + 1900 || return -1
    all(v -> abs(v) ≤ typemax(Int32), x[2:end]) || return -1
    if utc
        return 86400 * epochdays(year, month - 1, day) + 3600hour + 60minute + second
    end
    return localseconds(K, year, month - 1, day, hour, minute, second, dst)
end
