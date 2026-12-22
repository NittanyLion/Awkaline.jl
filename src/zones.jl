# Time zones: the variable `TZ`, the files of the time zone database, and local time.

using Dates: Dates, Date, Day, dayabbr, dayname, dayofweek, dayofyear, daysinmonth, isleapyear, monthabbr, monthname, yearmonthday

const EPOCH = Date(1970)

"Days since 1970-01-01 of a date. The month counts from 0, and it and the day can be out of range."
epochdays(year::Int, month::Int, day::Int) = Dates.value(Date(year + fld(month, 12), mod(month, 12) + 1) - EPOCH) + day - 1

"One kind of local time: seconds east of Greenwich, whether it is summer time, and its name."
struct LocalKind
    offset::Int
    summer::Bool
    name::String
    standard::Bool              # changes to it are given in standard time
    universal::Bool             # they are given in Coordinated Universal Time
end
LocalKind(offset::Int, summer::Bool, name::String) = LocalKind(offset, summer, name, false, false)

"A day and time of the year at which the clock is changed; `form` is `J`, `M` or a blank, as in `TZ`."
struct DayRule
    form::Char
    month::Int
    week::Int
    day::Int
    seconds::Int
end

"Standard and summer time, and when they begin."
struct ZoneRule
    winter::LocalKind
    summer::LocalKind
    start::DayRule
    stop::DayRule
end

"Local time in one place."
struct Zone
    times::Vector{Int}                      # when the clock was changed, in seconds since 1970
    kinds::Vector{LocalKind}                # what holds from then on
    first::LocalKind                        # what held before
    rule::Union{Nothing,ZoneRule}           # what holds after the last of the times
    leaps::Vector{Tuple{Int,Int}}           # times of leap seconds, and their number so far
end
Zone(kind::LocalKind) = Zone(Int[], LocalKind[], kind, nothing, Tuple{Int,Int}[])
Zone(rule::ZoneRule) = Zone(Int[], LocalKind[], rule.winter, rule, Tuple{Int,Int}[])

const UTC = LocalKind(0, false, "UTC")

"""
    readzone(name, dir)

The zone that the variable `TZ` names, or that of the system when there is no such
variable. The result is `nothing` when only the C library knows.
"""
function readzone(name::Union{Nothing,String}, dir::String)
    if name ≡ nothing
        Z = zonefile("/etc/localtime")
        return Z ≡ nothing && Sys.islinux() ? Zone(UTC) : Z
    end
    startswith(name, ':') && (name = name[2:end])
    isempty(name) && return Zone(UTC)
    isempty(dir) && (dir = "/usr/share/zoneinfo")
    Z = zonefile(joinpath(dir, name))
    return Z ≡ nothing ? namedzone(name, dir) : Z
end

"Read a file of the time zone database, if it is one."
function zonefile(path::String)
    try
        isfile(path) || return nothing
        data = read(path)
        return length(data) > 44 && view(data, 1:4) == b"TZif" ? parsezonefile(data) : nothing
    catch e
        e isa InterruptException && rethrow()
        return nothing
    end
end

"The format is described in RFC 9636. Numbers have their most significant byte first."
function parsezonefile(data::Vector{UInt8})
    whole(p, n) = foldl((x, b) -> x << 8 | Int(b), view(data, p+1:p+n); init = 0)
    counts(p) = ntuple(k -> whole(p + 16 + 4k, 4), 6)
    p = 44
    width = 4
    nuniversal, nstandard, nleap, ntimes, nkinds, nchars = counts(0)
    if data[5] ≥ UInt8('2')                 # the same again follows, with larger numbers
        p += 5ntimes + 6nkinds + nchars + 8nleap + nstandard + nuniversal
        nuniversal, nstandard, nleap, ntimes, nkinds, nchars = counts(p)
        p += 44
        width = 8
    end
    number(p) = width == 8 ? whole(p, 8) : Int(whole(p, 4) % Int32)
    times = [number(p + width * (k - 1)) for k ∈ 1:ntimes]
    p += width * ntimes
    which = [Int(data[p+k]) + 1 for k ∈ 1:ntimes]
    p += ntimes
    names = p + 6nkinds
    leaps = names + nchars
    flags = leaps + (width + 4) * nleap
    function name(from)
        to = something(findnext(==(0x00), data, from), length(data) + 1)
        return String(data[from:to-1])
    end
    kinds = [LocalKind(Int(whole(p + 6k, 4) % Int32), data[p+6k+5] ≠ 0, name(names + data[p+6k+6] + 1),
                       k < nstandard && data[flags+k+1] ≠ 0, k < nuniversal && data[flags+nstandard+k+1] ≠ 0) for k ∈ 0:nkinds-1]
    corrections = [(number(leaps + (width + 4) * k), Int(whole(leaps + (width + 4) * k + width, 4) % Int32)) for k ∈ 0:nleap-1]
    rule = nothing
    p = flags + nstandard + nuniversal
    if width == 8 && p + 1 < length(data)
        text = String(data[p+2:something(findnext(==(0x0a), data, p + 2), length(data) + 1)-1])
        isempty(text) || (rule = parserule(text)[1])
    end
    return Zone(times, kinds[which], kinds[something(findfirst(k -> !k.summer, kinds), 1)], rule, corrections)
end

"""
    parserule(text)

A zone in the notation of POSIX, such as `CET-1CEST,M3.5.0,M10.5.0/3`, and whether it has
summer time without saying when.
"""
function parserule(text::String)
    b = codeunits(text)
    n = length(b)
    i = 1
    is(c) = i ≤ n && b[i] == UInt8(c)
    "The name of a kind of time: three letters or more, or anything between `<` and `>`."
    function name()
        from = i
        if is('<')
            i += 1
            while i ≤ n && (isalphabyte(b[i]) || isdigitbyte(b[i]) || is('+') || is('-'))
                i += 1
            end
            is('>') && i - from > 3 || (i = from; return "")
            i += 1
            return String(b[from+1:i-2])
        end
        while i ≤ n && isalphabyte(b[i])
            i += 1
        end
        i - from ≥ 3 || (i = from; return "")
        return String(b[from:i-1])
    end
    function digits(default)
        i ≤ n && isdigitbyte(b[i]) || return default
        x = 0
        while i ≤ n && isdigitbyte(b[i])
            x = min(10x + Int(b[i] - 0x30), 100000)
            i += 1
        end
        return x
    end
    "Hours, minutes and seconds."
    function hoursetc(hours)
        h, m, s = digits(hours), 0, 0
        if is(':')
            i += 1
            m = digits(0)
            is(':') && (i += 1; s = digits(0))
        end
        return h, m, s
    end
    "Seconds east of Greenwich; `TZ` counts to the west."
    function offset(default)
        k = i
        east = is('-')
        (is('-') || is('+')) && (i += 1)
        i ≤ n && isdigitbyte(b[i]) || (i = k; return default)
        h, m, s = hoursetc(0)
        x = 3600min(h, 24) + 60min(m, 59) + min(s, 59)
        return east ? x : -x
    end
    function day(default)
        is(',') || return default
        i += 1
        form = is('J') ? 'J' : is('M') ? 'M' : ' '
        form == ' ' || (i += 1)
        month = week = 0
        if form == 'M'
            month = digits(0)
            is('.') && (i += 1; week = digits(0))
            is('.') && (i += 1)
        end
        d = digits(-1)
        good = form == 'M' ? 1 ≤ month ≤ 12 && 1 ≤ week ≤ 5 && 0 ≤ d ≤ 6 : (form == 'J') ≤ d ≤ 365
        seconds = 7200
        if is('/')
            i += 1
            before = is('-')
            (before || is('+')) && (i += 1)
            h, m, s = hoursetc(2)
            seconds = (before ? -1 : 1) * (3600h + 60m + s)
        end
        return good ? DayRule(form, month, week, d, seconds) : default
    end
    winter = name()
    isempty(winter) && return nothing, false, LocalKind(0, false, "")
    k = i
    east = offset(0)
    standard = LocalKind(east, false, winter)
    i == k && return nothing, false, standard
    summer = name()
    isempty(summer) && return nothing, false, standard
    saving = LocalKind(offset(east + 3600), true, summer)
    open = i > n || (is(',') && i == n)
    start = day(DayRule('M', 3, 2, 0, 7200))            # as in the United States
    stop = day(DayRule('M', 11, 1, 0, 7200))
    return ZoneRule(standard, saving, start, stop), open, standard
end

"The zone for a text in `TZ` that is not the name of a file."
function namedzone(text::String, dir::String)
    rule, open, standard = parserule(text)
    rule ≡ nothing && return Zone(standard)
    model = open ? zonefile(joinpath(dir, "posixrules")) : nothing
    return model ≡ nothing || isempty(model.times) ? Zone(rule) : borrowedzone(rule, model)
end

"The file `posixrules` tells when the clock was changed in a zone that does not say so itself."
function borrowedzone(rule::ZoneRule, model::Zone)
    usual(summer) = (k = findfirst(x -> x.summer == summer, model.kinds); k ≡ nothing ? 0 : model.kinds[k].offset)
    winter, summer = usual(false), usual(true)
    times = copy(model.times)
    saving = false                          # before the change
    for (k, kind) ∈ enumerate(model.kinds)
        if !kind.universal
            times[k] += saving && !kind.standard ? summer - rule.summer.offset : winter - rule.winter.offset
        end
        saving = kind.summer
    end
    return Zone(times, [k.summer ? rule.summer : rule.winter for k ∈ model.kinds], rule.winter, rule, Tuple{Int,Int}[])
end

"The time in `year` at which a rule changes the clock, when the time before it is `offset`."
function changetime(r::DayRule, year::Int, offset::Int)
    days = year > 1970 ? epochdays(year, 0, 1) : 0              # as in the C library of GNU
    if r.form == 'J'
        days += r.day - 1 + (isleapyear(year) && r.day ≥ 60)
    elseif r.form == 'M'
        start = Date(year, r.month)
        d = mod(r.day - dayofweek(start), 7) + 7 * (r.week - 1)
        d ≥ daysinmonth(start) && (d -= 7)                      # week 5 means the last one
        days += dayofyear(start) - 1 + d
    else
        days += r.day
    end
    return 86400days + r.seconds - offset
end

"The kind of local time at `t`."
function localkind(Z::Zone, t::Int)
    n = length(Z.times)
    n > 0 && t < Z.times[1] && return Z.first
    r = Z.rule
    if r ≡ nothing || (n > 0 && t < Z.times[n])
        return n == 0 ? Z.first : Z.kinds[searchsortedlast(Z.times, t)]
    end
    year = Dates.year(EPOCH + Day(fld(t, 86400)))
    start = changetime(r.start, year, r.winter.offset)
    stop = changetime(r.stop, year, r.summer.offset)
    saving = start > stop ? t < stop || t ≥ start : start ≤ t < stop
    return saving ? r.summer : r.winter
end

"""
A time taken apart, with the fields of `struct tm` in C, and with the offset and the name of
the zone.
"""
struct Moment
    sec::Int
    min::Int
    hour::Int
    mday::Int
    month::Int                  # from 0
    year::Int                   # since 1900
    wday::Int
    yday::Int                   # from 0
    summer::Bool
    offset::Int
    zone::String
end

"The moment `t` for a kind of local time, or `nothing` if the year is out of range."
function moment(t::Int, kind::LocalKind, leap::Bool = false)
    days, sec = fldmod(t + kind.offset, 86400)
    date = EPOCH + Day(days)
    y, m, d = yearmonthday(date)
    typemin(Int32) ≤ y - 1900 ≤ typemax(Int32) || return nothing
    return Moment(sec % 60 + leap, sec ÷ 60 % 60, sec ÷ 3600, d, m - 1, y - 1900, dayofweek(date) % 7, dayofyear(date) - 1,
                  kind.summer, kind.offset, kind.name)
end

const GREENWICH = LocalKind(0, false, "GMT")
const MINTIME = 86400 * epochdays(1900 - 2^31, 0, 1)            # the C library counts years with 32 bits
const MAXTIME = 86400 * epochdays(1900 + 2^31, 0, 1) - 1

utctime(t::Int) = MINTIME ≤ t ≤ MAXTIME ? moment(t, GREENWICH) : nothing

"""
Where local time comes from: the zone with its name in the environment, how the locale writes
dates and times, and the offset that `localseconds` tries first.
"""
mutable struct Clock
    name::Union{Nothing,String}
    zone::Union{Nothing,Zone}
    composed::Union{Nothing,Dict{UInt8,String}}
    guess::Int
end
function Clock(env)
    name = get(env, "TZ", nothing)
    return Clock(name, readzone(name, get(env, "TZDIR", "")), composed(localename(env, "LC_TIME")), 0)
end

function localtime(K::Clock, t::Int)
    MINTIME ≤ t ≤ MAXTIME || return nothing
    Z = K.zone
    if Z ≡ nothing                          # ask the C library
        tm = Libc.TmStruct(t)
        offset = 86400 * epochdays(tm.year + 1900, Int(tm.month), Int(tm.mday)) + 3600tm.hour + 60tm.min + min(tm.sec, 59) - t
        return moment(t, LocalKind(Int(offset), tm.isdst > 0, Libc.strftime("%Z", tm)))
    end
    k = isempty(Z.leaps) ? 0 : searchsortedlast(Z.leaps, (t, typemax(Int)))
    k == 0 && return moment(t, localkind(Z, t))
    during = t == Z.leaps[k][1] && Z.leaps[k][2] > (k == 1 ? 0 : Z.leaps[k-1][2])
    return moment(t - Z.leaps[k][2], localkind(Z, t), during)
end

"""
    localseconds(K, year, month, day, hour, minute, second, summer)

The time in seconds since 1970 of a local time, or −1. The month counts from 0, and every
field can be out of its range. `summer` is 1 for summer time, 0 for standard time and −1 when
it is not known. Like the `mktime` of the C library of GNU, this starts from the offset found
last and corrects the time until it fits, so that it gives the same answer for times that do
not exist, or that occur twice, when the clock is changed.
"""
function localseconds(K::Clock, year::Int, month::Int, day::Int, hour::Int, minute::Int, second::Int, summer::Int)
    days = epochdays(year, month, day)
    sec = clamp(second, 0, 59)
    wanted = 86400days + 3600hour + 60minute + sec
    "How much later than `m` the time is that is wanted."
    missed(m) = wanted - (86400 * (epochdays(m.year + 1900, 0, 1) + m.yday) + 3600m.hour + 60m.min + m.sec)
    differs(m) = summer ≥ 0 && (summer > 0) ≠ m.summer
    t = t1 = t2 = wanted - K.guess
    before = false                          # whether the previous attempt gave summer time
    m = localtime(K, clamp(t, MINTIME, MAXTIME))
    found = false
    for _ ∈ 1:6
        m ≡ nothing && return -1
        d = missed(m)
        if d == 0
            found = true
            break
        elseif t == t1 && t ≠ t2 && (summer < 0 ? before ≤ m.summer : differs(m))
            break                           # back and forth over an hour that the clock skips
        end
        t1, t2, before = t2, t, m.summer
        t += d
        m = localtime(K, clamp(t, MINTIME, MAXTIME))
    end
    found || (t == t1 && t ≠ t2) || return -1
    if found && differs(m)                  # use the offset of a time nearby
        t, m = nearby(K, t, missed, differs, summer > 0)
        m ≡ nothing && return -1
    end
    K.guess = wanted - t
    if second ≠ m.sec
        t += (sec == 0 && m.sec == 60) + second - sec
    end
    return MINTIME ≤ t ≤ MAXTIME ? t : -1
end

"""
The time that is wanted by the offset of the nearest time, within some seven years, that has
summer time or not as requested. When there is none, summer time is one hour ahead.
"""
function nearby(K::Clock, t::Int, missed, differs, summer::Bool)
    for delta ∈ 601200:601200:229222803, sign ∈ (-1, 1)
        m = localtime(K, clamp(t + sign * delta, MINTIME, MAXTIME))
        m ≡ nothing && return t, nothing
        differs(m) && continue
        t += sign * delta + missed(m)
        return t, localtime(K, t)
    end
    t += summer ? -3600 : 3600
    return t, localtime(K, t)
end
