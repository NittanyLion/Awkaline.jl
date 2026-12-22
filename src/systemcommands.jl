# Commands of the small shell that tell about the system and the time, and a few that calculate.

"The entry of a user or a group, by its number or, in the files of Unix, by its name."
username(id) = something(accountname(Libc.getpwuid, id, :username), string(Int(id)))
groupname(id) = something(accountname(Libc.getgrgid, id, :groupname), string(Int(id)))
function accountname(lookup, id, field::Symbol)
    try
        entry = lookup(Cuint(id), false)
        return entry ≡ nothing || isempty(getfield(entry, field)) ? nothing : getfield(entry, field)
    catch
        return nothing
    end
end
"The fields of the lines of `/etc/passwd` or `/etc/group`."
accounts(file::String) = try [split(line, ':') for line ∈ eachline(file) if count(==(':'), line) ≥ 3] catch; [] end
"The number that belongs to a name in one of those files, or `nothing`."
function idnumber(file::String, name::String)
    k = findfirst(f -> f[1] == name, accounts(file))
    return k ≡ nothing ? nothing : tryparse(Int, accounts(file)[k][3])
end
"The real number of the user, `Uid`, or of the group, `Gid`."
function userid(name::String = "Uid")
    ids = processids()
    haskey(ids, name) && return ids[name][1]
    name == "Uid" && return Int(Libc.getuid())
    entry = Libc.getpwuid(Cuint(Libc.getuid()), false)
    return entry ≡ nothing ? 0 : Int(entry.gid)
end

@command "whoami" attempt(C) do
    atmost(takeoptions(C, "", "")[2], 0)
    putline(C, username(Libc.geteuid()))
    0
end
@command "logname" attempt(C) do
    atmost(takeoptions(C, "", "")[2], 0)
    name = get(C.sh.vars, "LOGNAME", "")
    putline(C, isempty(name) ? username(userid()) : name)
    0
end
@command "id" attempt(C) do
    opts, names = takeoptions(C, "agGnruz", "", Dict("user" => 'u', "group" => 'g', "groups" => 'G', "name" => 'n', "real" => 'r', "zero" => 'z'))
    kinds = filter(c -> has(opts, c), "ugG")
    length(kinds) > 1 && throw(CommandError("cannot print \"only\" of more than one choice"))
    isempty(kinds) && (has(opts, 'n') || has(opts, 'r')) && throw(CommandError("printing only names or real IDs requires -u, -g, or -G"))
    isempty(kinds) && has(opts, 'z') && throw(CommandError("option --zero not permitted in default format"))
    ending = has(opts, 'z') ? "\0" : "\n"
    status = 0
    for name ∈ (isempty(names) ? [""] : names)
        if isempty(name)
            uid, gid = userid(), userid("Gid")
            groups = get(processids(), "Groups", Int[])
        else
            uid = idnumber("/etc/passwd", name)
            uid ≡ nothing && accountname(Libc.getpwuid, something(tryparse(UInt32, name), typemax(UInt32)), :username) ≢ nothing && (uid = parse(Int, name))
            if uid ≡ nothing
                status = complain(C, "‘$(name)’: no such user")
                continue
            end
            gid = Int(Libc.getpwuid(Cuint(uid), false).gid)
            groups = [parse(Int, f[3]) for f ∈ accounts("/etc/group") if username(uid) ∈ split(f[4], ',')]
        end
        groups = unique([gid; groups])
        user(x) = has(opts, 'n') ? username(x) : string(x)
        group(x) = has(opts, 'n') ? groupname(x) : string(x)
        if isempty(kinds)
            put(C, "uid=$uid($(username(uid))) gid=$gid($(groupname(gid))) groups=", join(("$g($(groupname(g)))" for g ∈ groups), ','), ending)
        elseif kinds == "u"
            put(C, user(uid), ending)
        elseif kinds == "g"
            put(C, group(gid), ending)
        else
            put(C, join((group(g) for g ∈ groups), has(opts, 'z') ? "\0" : " "), ending)
        end
    end
    status
end

const UNAMEOPTIONS = Dict("all" => 'a', "kernel-name" => 's', "sysname" => 's', "nodename" => 'n', "kernel-release" => 'r', "release" => 'r',
    "kernel-version" => 'v', "machine" => 'm', "processor" => 'p', "hardware-platform" => 'i', "operating-system" => 'o')
@command "uname" attempt(C) do
    opts, names = takeoptions(C, "asnrvmpio", "", UNAMEOPTIONS)
    atmost(names, 0)
    kernel(file) = try
        String(strip(read("/proc/sys/kernel/" * file, String)))
    catch
        throw(CommandError("cannot get the version of the system"))
    end
    machine = string(Sys.ARCH)
    get_(c) = c == 's' ? string(Sys.KERNEL) : c == 'n' ? gethostname() : c == 'r' ? kernel("osrelease") : c == 'v' ? kernel("version") :
              c == 'o' ? (Sys.islinux() ? "GNU/Linux" : string(Sys.KERNEL)) : machine
    putline(C, isempty(opts) ? get_('s') : join((get_(c) for c ∈ "snrvmpio" if has(opts, 'a') || has(opts, c)), ' '))
    0
end
@command "arch" attempt(C) do
    atmost(takeoptions(C, "", "")[2], 0)
    putline(C, string(Sys.ARCH))
    0
end
@command "hostname" attempt(C) do
    opts, names = takeoptions(C, "s", "", Dict("short" => 's'))
    isempty(names) || throw(CommandError("setting the name is not supported"))
    putline(C, has(opts, 's') ? String(first(split(gethostname(), '.'))) : gethostname())
    0
end
@command "nproc" attempt(C) do
    opts, names = takeoptions(C, "", "", Dict("all" => '\1', "ignore" => '\2'); valuedlong = "\2")
    atmost(names, 0)
    n = Sys.CPU_THREADS
    if !has(opts, '\1')
        env = environment(C.sh)
        limit(name) = something(tryparse(Int, first(split(get(env, name, ""), ','))), 0)
        limit("OMP_NUM_THREADS") > 0 && (n = limit("OMP_NUM_THREADS"))
        limit("OMP_THREAD_LIMIT") > 0 && (n = min(n, limit("OMP_THREAD_LIMIT")))
    end
    putline(C, string(max(1, n - wholenumber(value(opts, '\2', "0"), "number"; least = 0))))
    0
end

@command "tty" attempt(C) do
    opts, names = takeoptions(C, "s", "", Dict("silent" => 's', "quiet" => 's'))
    atmost(names, 0)
    terminal = isterminal(C.in)
    has(opts, 's') || putline(C, !terminal ? "not a tty" : try readlink("/proc/self/fd/0") catch; "/dev/tty" end)
    terminal ? 0 : 1
end
@command "stty" attempt(C) do
    isterminal(C.in) || throw(CommandError("'standard input': Inappropriate ioctl for device"))
    C.args == ["size"] || throw(CommandError("only ‘stty size’ is supported"))
    putline(C, join(displaysize(C.in), ' '))
    0
end
@command "clear" attempt(C) do
    opts, rest = takeoptions(C, "x", "")
    atmost(rest, 0)
    terminal = get(environment(C.sh), "TERM", "")
    isempty(terminal) && throw(CommandError("TERM environment variable not set."))
    terminal == "dumb" && return 1
    put(C, "\e[H\e[2J", has(opts, 'x') ? "" : "\e[3J")       # the last one is for the lines that scrolled away
    0
end
# files are written when they are closed, and the rest is up to the system
@command "sync" attempt(C) do
    opts, names = takeoptions(C, "df", "", Dict("data" => 'd', "file-system" => 'f'))
    status = 0
    for name ∈ names
        ispath(fullpath(C, name)) || (status = complain(C, "error opening '$name': $(absence(fullpath(C, name)))"))
    end
    status
end

# ----------------------------------------------------------------------------
# the environment of a command

@command "env" attempt(C) do
    opts, args = takeoptions(C, "i0", "uC", Dict("ignore-environment" => 'i', "null" => '0', "unset" => 'u', "chdir" => 'C'); first = true)
    env = environment(C.sh)
    if !isempty(args) && args[1] == "-"
        popfirst!(args)
        empty!(env)
    end
    has(opts, 'i') && empty!(env)
    for name ∈ get(opts, 'u', String[])
        isempty(name) || occursin('=', name) ? throw(CommandError("cannot unset ‘$(name)’: Invalid argument")) : delete!(env, name)
    end
    given = String[]
    while !isempty(args) && occursin('=', args[1])
        name, _, v = partition(popfirst!(args), '=')
        env[name] = v
        name ∈ given || push!(given, name)
    end
    if isempty(args)
        has(opts, 'C') && throw(CommandError("must specify command with --chdir (-C)"))
        for k ∈ [sort!([k for k ∈ keys(env) if k ∉ given]); given]
            put(C, k, "=", env[k], has(opts, '0') ? "\0" : "\n")
        end
        return 0
    end
    has(opts, '0') && throw(CommandError("cannot specify --null (-0) with command"))
    sh = subshell(C.sh)
    sh.vars = copy(env)
    sh.exported = Set(keys(env))
    empty!(sh.funcs)
    if has(opts, 'C')
        dir = fullpath(C, value(opts, 'C'))
        isdir(dir) || throw(CommandError("cannot change directory to '$(value(opts, 'C'))': $(ispath(dir) ? "Not a directory" : absence(dir))"))
        sh.dir = dir
    end
    name = args[1]
    if findcommand(name) ≡ nothing
        path = isabspath(name) || isempty(sh.dir) ? name : joinpath(sh.dir, name)
        occursin('/', name) && ispath(path) || throw(CommandError("‘$(name)’: No such file or directory", 127))
        permits(stat(path), 1) && !isdir(path) || throw(CommandError("‘$(name)’: Permission denied", 126))
    end
    flushwriter!(C.out)
    invoke(sh, args; functions = false)
end

@command "printenv" attempt(C) do
    opts, names = takeoptions(C, "0", "", Dict("null" => '0'))
    env = environment(C.sh)
    ending = has(opts, '0') ? "\0" : "\n"
    isempty(names) && foreach(k -> put(C, k, "=", env[k], ending), sort!(collect(keys(env))))
    status = 0
    for name ∈ names
        haskey(env, name) ? put(C, env[name], ending) : (status = 1)
    end
    status
end

# ----------------------------------------------------------------------------
# time

@command "sleep" attempt(C) do
    _, args = takeoptions(C, "", "")
    isempty(args) && throw(CommandError("missing operand"))
    flushwriter!(C.out)
    total, status = 0.0, 0
    for a ∈ args
        m = Base.match(r"^\s*(\+?(?:inf|infinity|0x[0-9a-f]+|(?:\d+\.?\d*|\.\d+)(?:e[-+]?\d+)?))([smhd]?)$"i, a)
        if m ≡ nothing
            status = complain(C, "invalid time interval ‘$(a)’")
        else
            total += parse(Float64, m[1]) * (isempty(m[2]) ? 1 : (s = 1, m = 60, h = 3600, d = 86400)[Symbol(m[2])])
        end
    end
    status == 0 || return status
    until = time() + total
    job = C.sh.job
    while (left = until - time()) > 0 && (job ≡ nothing || job.killed == 0)
        sleep(clamp(left, 0.001, job ≡ nothing ? 86400.0 : 0.02))
    end
    0
end

const DATEOPTIONS = Dict("utc" => 'u', "universal" => 'u', "uct" => 'u', "date" => 'd', "reference" => 'r', "file" => 'f', "iso-8601" => 'I',
    "rfc-email" => 'R', "rfc-2822" => 'R', "rfc-822" => 'R', "rfc-3339" => '\1')

@command "date" attempt(C) do
    opts, args = takeoptions(C, "uR", "drf", DATEOPTIONS; optional = "I", optionallong = "I", valuedlong = "\1")
    count(c -> has(opts, c), "drf") > 1 && throw(CommandError("the options to specify dates for printing are mutually exclusive"))
    atmost(args, 1)
    env = environment(C.sh)
    has(opts, 'u') && (env["TZ"] = "UTC0")
    has(opts, 'R') && (env["LC_ALL"] = "C")
    if !isempty(args) && !startswith(args[1], '+')
        occursin(r"^\d{8}(\d\d){0,2}(\.\d\d)?$", args[1]) && throw(CommandError("setting the clock is not supported"))
        throw(CommandError("invalid date ‘$(args[1])’"))
    end
    !isempty(args) + sum(c -> length(get(opts, c, String[])), "IR\1") > 1 && throw(CommandError("multiple output formats specified"))
    precision(c) = isempty(value(opts, c)) ? "date" : value(opts, c)
    if !isempty(args)
        format = args[1][2:end]
    elseif has(opts, 'I')
        p = oneof(precision('I'), "--iso-8601", "hours", "minutes", "date", "seconds", "ns")
        format = "%Y-%m-%d" * (p == "date" ? "" : "T%H" * Dict("hours" => "", "minutes" => ":%M", "seconds" => ":%M:%S", "ns" => ":%M:%S,%N")[p] * "%:z")
    elseif has(opts, '\1')
        p = oneof(value(opts, '\1'), "--rfc-3339", "date", "seconds", "ns")
        format = "%Y-%m-%d" * (p == "date" ? "" : p == "ns" ? " %H:%M:%S.%N%:z" : " %H:%M:%S%:z")
    elseif has(opts, 'R')
        format = "%a, %d %b %Y %H:%M:%S %z"
    else
        format = startswith(localename(env, "LC_TIME"), "en_US") ? "%a %b %e %r %Z %Y" : "%a %b %e %H:%M:%S %Z %Y"
    end
    K = Clock(env)
    now = parted(time())
    show(t) = putline(C, dateformat(K, format, t...))
    read_(text) = parsedate(K, text, now; dir = get(env, "TZDIR", ""))
    if has(opts, 'f')
        lines, status = alllines(C, [value(opts, 'f')])
        for line ∈ lines
            try
                show(read_(line))
            catch e
                e isa CommandError || rethrow()
                status = complain(C, e.msg)
            end
        end
        return status
    elseif has(opts, 'r')
        s = stat(fullpath(C, value(opts, 'r')))
        ispath(s) || throw(CommandError("$(value(opts, 'r')): $(absence(fullpath(C, value(opts, 'r'))))"))
        show(parted(mtime(s)))
    else
        show(has(opts, 'd') ? read_(value(opts, 'd')) : now)
    end
    0
end

"""
The output of `date` for a time in seconds and nanoseconds. Its format has a few directives and
flags more than that of `strftime`: `%N`, `%q`, `%:z` and the flag `+`.
"""
function dateformat(K::Clock, format::String, t::Int, nanos::Int)
    m = localtime(K, t)
    m ≡ nothing && throw(CommandError("time ‘$(t)’ is out of range"))
    function number(x, natural, flag, width; least = natural)
        digits = string(abs(x))
        sign = x < 0 ? "-" : flag == '+' && max(length(digits), width) > natural ? "+" : ""
        flag == '-' && return sign * digits
        width = max(width, least)
        return flag == '_' ? lpad(sign * digits, width) : sign * lpad(digits, width - length(sign), '0')
    end
    two(x) = lpad(string(x), 2, '0')
    directive = r"%([-_0^#+]*)(\d*)(:{0,3})([EO]?)([A-Za-z%])"
    return replace(format, directive => function (text)
        d = Base.match(directive, text)
        c = d[5][1]
        k = findlast(∈("-_0+"), d[1])
        flag = k ≡ nothing ? '\0' : d[1][k]
        width = isempty(d[2]) ? -1 : min(something(tryparse(Int, d[2]), 1 << 20), 1 << 20)
        if c == 'z' && isempty(d[4]) && length(text) > 2
            hours, rest = divrem(abs(m.offset), 3600)
            minutes, seconds = divrem(rest, 60)
            n = length(d[3])
            tail = n == 0 ? two(minutes) : n == 3 && rest == 0 ? "" : ":" * two(minutes) * (n == 2 || (n == 3 && seconds ≠ 0) ? ":" * two(seconds) : "")
            body = n == 0 ? string(100hours + minutes) : string(hours) * tail
            sign = m.offset < 0 ? "-" : "+"
            total = flag == '_' && width > 0 ? width : max(width, 3 + length(tail))
            return flag == '-' ? sign * body : flag == '_' ? lpad(sign * body, total) : sign * lpad(body, total - 1, '0')
        elseif !isempty(d[3])
            return String(text)
        elseif isempty(d[4]) && c == 'N'
            digits = lpad(string(nanos), 9, '0')
            n = width < 1 ? 9 : width
            digits = n ≤ 9 ? digits[1:n] : rpad(digits, n, '0')
            short = digits[1] * rstrip(digits[2:end], '0')
            return flag == '_' ? rpad(short, n) : flag == '-' && width > 0 ? short : digits
        elseif isempty(d[4]) && c ∈ "qsYGCF"
            year = m.year + 1900
            c == 'q' && return number(m.month ÷ 3 + 1, 1, flag == '+' ? '0' : flag, width)
            c == 's' && return number(t, 1, flag, width)
            c == 'C' && return number(fld(year, 100), 2, flag, width)
            c == 'Y' && return number(year, 4, flag, width)
            c == 'G' && return number(parse(Int, formattime(K, "%G", t, false)), 4, flag, width)
            plain = flag == '\0' && width < 0
            return string(number(year, 4, plain ? '+' : flag, plain ? 4 : width - 6; least = plain ? 4 : 0), '-', two(m.month + 1), '-', two(m.mday))
        end
        rest = replace(String(text), '+' => '0')
        return formattime(K, flag == '-' ? "%" * d[1] * d[4] * d[5] : rest, t, false)
    end)
end

const COUNTWORDS = Dict("last" => -1, "this" => 0, "next" => 1, "first" => 1, "third" => 3, "fourth" => 4, "fifth" => 5, "sixth" => 6, "seventh" => 7,
    "eighth" => 8, "ninth" => 9, "tenth" => 10, "eleventh" => 11, "twelfth" => 12)
"Names of time zones that `date` knows, with their minutes east of Greenwich."
const ZONENAMES = Dict("gmt" => 0, "ut" => 0, "utc" => 0, "wet" => 0, "west" => 60, "bst" => 60, "art" => -180, "brt" => -180, "brst" => -120,
    "nst" => -210, "ndt" => -150, "ast" => -240, "adt" => -180, "clt" => -240, "clst" => -180, "est" => -300, "edt" => -240, "cst" => -360,
    "cdt" => -300, "mst" => -420, "mdt" => -360, "pst" => -480, "pdt" => -420, "akst" => -540, "akdt" => -480, "hst" => -600, "hast" => -600,
    "hadt" => -540, "sst" => -720, "wat" => 60, "cet" => 60, "cest" => 120, "met" => 60, "mez" => 60, "mest" => 120, "mesz" => 120, "eet" => 120,
    "eest" => 180, "cat" => 120, "sast" => 120, "eat" => 180, "msk" => 180, "msd" => 240, "ist" => 330, "sgt" => 480, "kst" => 540, "jst" => 540,
    "gst" => 600, "nzst" => 720, "nzdt" => 780)
const MONTHWORDS = merge(Dict(lowercase(monthname(k)) => k for k ∈ 1:12), Dict(lowercase(monthabbr(k)) => k for k ∈ 1:12), Dict("sept" => 9))
const DAYWORDS = merge(Dict(lowercase(dayname(k)) => k % 7 for k ∈ 1:7), Dict(lowercase(dayabbr(k)) => k % 7 for k ∈ 1:7),
    Dict("tues" => 2, "wednes" => 3, "thur" => 4, "thurs" => 4))
const UNITS = ("year", "month", "day", "hour", "minute", "second")
anyof(words) = "(" * join(sort!(collect(words); by = length, rev = true), '|') * ")(?![a-z])"
const DATEUNIT = "(year|month|fortnight|week|day|hour|minute|min|second|sec)s?(?![a-z])"
const DATEPATTERNS = (
    daymonth = Regex("^(\\d+)\\s*-?\\s*" * anyof(keys(MONTHWORDS)) * "\\.?(?:\\s*-?\\s*(\\d+))?"),
    monthdayyear = Regex("^" * anyof(keys(MONTHWORDS)) * "-(\\d+)-(\\d+)"),
    monthday = Regex("^" * anyof(keys(MONTHWORDS)) * "\\.?\\s*(\\d+)(?:\\s*,\\s*(\\d+))?"),
    relative = Regex("^([-+\\s]*)(\\d+)(?:[.,](\\d+))?\\s*" * DATEUNIT * "(\\s*ago(?![a-z]))?"),
    ordinal = Regex("^(?:" * anyof(keys(COUNTWORDS)) * "\\s*)?" * DATEUNIT * "(\\s*ago(?![a-z]))?"),
    weekday = Regex("^(?:(\\d+|" * anyof(keys(COUNTWORDS)) * ")\\s*)?" * anyof(keys(DAYWORDS)) * "\\.?\\s*,?"))

"""
    parsedate(K, text, now; dir) -> (seconds, nanoseconds)

A date in one of the many notations of GNU `date`, which its manual describes under "Date input
formats". `now` has seconds and nanoseconds as well, and `dir` is the folder of the time zones.
"""
function parsedate(K::Clock, text::String, now::Tuple{Int,Int}; dir::String = "")
    fail() = throw(CommandError("invalid date ‘$(text)’"))
    num(s) = something(tryparse(Int, s), missing) |> x -> x ≡ missing ? fail() : x
    nanos(s) = s ≡ nothing ? 0 : parse(Int, rpad(first(s, 9), 9, '0'))
    s = isvalid(text) ? text : fail()
    m = Base.match(r"^\s*TZ=\"((?:[^\"\\]|\\[\"\\])*)\"", s)
    if m ≢ nothing
        K = Clock(Dict("TZ" => replace(m[1], r"\\(.)" => s"\1"), "TZDIR" => dir))
        s = s[ncodeunits(m.match)+1:end]
    end
    kept, depth = IOBuffer(), 0
    for c ∈ s                                   # without the remarks in parentheses
        c == '(' ? (depth += 1) : c == ')' && depth > 0 ? (depth -= 1) : depth == 0 && print(kept, c)
    end
    s = lowercase(String(strip(String(take!(kept)))))
    m = Base.match(r"^@\s*([-+]?\d+)(?:[.,](\d+))?$", s)
    if m ≢ nothing
        whole, part = num(m[1]), nanos(m[2])
        return startswith(m[1], '-') && part > 0 ? (whole - 1, 10^9 - part) : (whole, part)
    end

    date = clock = zone = weekday = nothing     # what has been found so far
    explicit = shifted = false                  # whether the date has a year, and whether something is relative
    shift = zeros(Int, 7)                       # years, months, days, hours, minutes, seconds, nanoseconds
    function take(re)
        found = Base.match(re, s)
        found ≡ nothing || (s = String(lstrip(s[ncodeunits(found.match)+1:end])))
        return found
    end
    fullyear(t) = length(t) == 2 ? num(t) + (num(t) < 69 ? 2000 : 1900) : num(t)
    function setdate(y, month, day)
        date ≡ nothing || fail()
        explicit = y ≢ nothing
        date = (y ≡ nothing ? 0 : fullyear(y), month, day)
    end
    function setclock(hour, minute, second = 0, part = 0, half = nothing)
        clock ≡ nothing || fail()
        half ≡ nothing || 1 ≤ hour ≤ 12 || fail()
        clock = (half ≡ nothing ? hour : hour % 12 + (half == "p" ? 12 : 0), minute, second, part)
    end
    setzone(z) = zone ≡ nothing ? (zone = z) : fail()
    correction(c) = (c[1] == "-" ? -1 : 1) * (c[3] ≡ nothing && length(c[2]) > 2 ? num(c[2]) ÷ 100 * 60 + num(c[2]) % 100 : 60num(c[2]) + (c[3] ≡ nothing ? 0 : num(c[3])))
    function move(n, part, unit, ago)
        unit = unit == "sec" ? "second" : unit == "min" ? "minute" : unit
        part ≡ nothing || unit == "second" || fail()
        ago ≡ nothing || (n = -n)
        k, times = unit == "week" ? (3, 7) : unit == "fortnight" ? (3, 14) : (findfirst(==(unit), UNITS), 1)
        shift[k] = Base.checked_add(shift[k], Base.checked_mul(n, times))
        shift[7] += (n < 0 || ago ≢ nothing ? -1 : 1) * nanos(part)
        shifted = true
    end
    offset = r"^([-+])\s*(\d+)(?::(\d+))?"

    while !isempty(s)
        if (m = take(r"^(\d+)-(\d+)-(\d+)(?!\d)")) ≢ nothing
            setdate(m[1], num(m[2]), num(m[3]))
            take(r"^t(?![a-z.])") ≡ nothing || occursin(r"^\d+:", s) || fail()
        elseif (m = take(r"^(\d+)/(\d+)/(\d+)(?!\d)")) ≢ nothing
            length(m[1]) > 3 ? setdate(m[1], num(m[2]), num(m[3])) : setdate(m[3], num(m[1]), num(m[2]))
        elseif (m = take(r"^(\d+)/(\d+)(?![\d/])")) ≢ nothing
            setdate(nothing, num(m[1]), num(m[2]))
        elseif (m = take(DATEPATTERNS.daymonth)) ≢ nothing
            setdate(m[3], MONTHWORDS[m[2]], num(m[1]))
        elseif (m = take(DATEPATTERNS.monthdayyear)) ≢ nothing || (m = take(DATEPATTERNS.monthday)) ≢ nothing
            setdate(m[3], MONTHWORDS[m[1]], num(m[2]))
        elseif (m = take(r"^(\d+):(\d+)(?::(\d+)(?:[.,](\d+))?)?(?!\d)")) ≢ nothing
            half = take(r"^([ap])\.?m\.?(?![a-z])")
            setclock(num(m[1]), num(m[2]), m[3] ≡ nothing ? 0 : num(m[3]), nanos(m[4]), half ≡ nothing ? nothing : half[1])
            half ≡ nothing && (z = take(offset)) ≢ nothing && setzone(correction(z))
        elseif (m = take(r"^(\d+)\s*([ap])\.?m\.?(?![a-z])")) ≢ nothing
            setclock(num(m[1]), 0, 0, 0, m[2])
        elseif (m = take(DATEPATTERNS.relative)) ≢ nothing
            k = findlast(∈("-+"), m[1])
            move((k ≢ nothing && m[1][k] == '-' ? -1 : 1) * num(m[2]), m[3], m[4], m[5])
            k ≢ nothing && m[1][k] == '-' && num(m[2]) == 0 && m[3] ≢ nothing && (shift[7] -= 2nanos(m[3]))
        elseif (m = take(DATEPATTERNS.ordinal)) ≢ nothing
            move(m[1] ≡ nothing ? 1 : COUNTWORDS[m[1]], nothing, m[2], m[3])
        elseif (m = take(DATEPATTERNS.weekday)) ≢ nothing
            weekday ≡ nothing || fail()
            weekday = (m[1] ≡ nothing ? 0 : haskey(COUNTWORDS, m[1]) ? COUNTWORDS[m[1]] : num(m[1]), DAYWORDS[m[3]])
        elseif (m = take(r"^(tomorrow|yesterday|today|now)(?![a-z])")) ≢ nothing
            shift[3] += m[1] == "tomorrow" ? 1 : m[1] == "yesterday" ? -1 : 0
            shifted = true
        elseif (m = take(r"^[a-z][a-z.]*")) ≢ nothing
            word = replace(m.match, '.' => "")
            k = length(word) == 1 ? word[1] - 'a' + 1 : 0
            own = localzones(K, now[1])
            if haskey(own, word) && word ∉ ("gmt", "ut", "utc")
                setzone(own[word])
            elseif k == 10                      # the letter `J` stands for local time
                setzone(:local)
            elseif k > 0 || haskey(ZONENAMES, word)
                z = k == 0 ? ZONENAMES[word] : k == 26 ? 0 : 60 * (k < 10 ? k : k < 14 ? k - 1 : 13 - k)
                if take(r"^-?\s*dst(?![a-z])") ≢ nothing
                    z += 60
                elseif Base.match(DATEPATTERNS.relative, s) ≡ nothing && (c = take(offset)) ≢ nothing
                    z += correction(c)
                end
                setzone(z)
            else
                fail()
            end
        elseif (m = take(r"^(\d+)")) ≢ nothing
            n = String(m[1])
            if date ≢ nothing && !explicit && !shifted && (clock ≢ nothing || length(n) > 2)
                date = (fullyear(n), date[2], date[3])
                explicit = true
            elseif length(n) > 4
                setdate(n[1:end-4], num(n[end-3:end-2]), num(n[end-1:end]))
            else
                length(n) < 3 ? setclock(num(n), 0) : setclock(num(n[1:end-2]), num(n[end-1:end]))
            end
        elseif take(r"^[-+](?!\s*\d)") ≡ nothing
            fail()
        end
    end

    today = localtime(K, now[1])
    today ≡ nothing && fail()
    year, month, day = date ≡ nothing ? (today.year + 1900, today.month + 1, today.mday) : explicit ? date : (today.year + 1900, date[2], date[3])
    hour, minute, second, part = clock ≢ nothing ? clock : date ≡ nothing && weekday ≡ nothing && zone ≡ nothing && shifted ?
        (today.hour, today.min, today.sec, now[2]) : (0, 0, 0, 0)
    year ≤ 2147485547 && 1 ≤ month ≤ 12 && 1 ≤ day ≤ daysinmonth(year, month) && hour ≤ 23 && minute ≤ 59 && second ≤ 59 || fail()
    days = shift[3]
    if weekday ≢ nothing && date ≡ nothing
        n, w = weekday
        days += mod(w - today.wday, 7) + 7 * (n - (n > 0 && w ≠ today.wday))
    end
    later = (year + shift[1], month - 1 + shift[2], day + days, hour, minute, second)
    abs(later[1]) ≤ 2147485547 && abs(later[2]) < 2^40 && abs(later[3]) < 2^40 || fail()
    if zone isa Int
        abs(zone) ≤ 1440 || fail()
        t = 86400 * epochdays(later[1:3]...) + 3600hour + 60minute + second - 60zone
    else
        summer = zone isa Bool ? Int(zone) : -1
        t = localseconds(K, year, month - 1, day, hour, minute, second, summer)
        m = localtime(K, t)
        # a time that the clock skips, or the wrong one of the two names of a zone
        m ≢ nothing && (m.mday, m.hour, m.min) == (day, hour, minute) && (summer < 0 || m.summer == zone) || fail()
        later == (year, month - 1, day, hour, minute, second) || (t = localseconds(K, later..., -1))
    end
    more = part + shift[7]
    t += 3600shift[4] + 60shift[5] + shift[6] + fld(more, 10^9)
    localtime(K, t) ≡ nothing && fail()
    return (t, mod(more, 10^9))
end
"The names of local time around the time `t`, with whether they are for the summer."
function localzones(K::Clock, t::Int)
    out = Dict{String,Bool}()
    for k ∈ 3:-1:0
        m = localtime(K, t + 86400 * 91k)
        m ≡ nothing || (out[lowercase(m.zone)] = m.summer)
    end
    return out
end

# ----------------------------------------------------------------------------
# bytes

const ODLETTERS = Dict('a' => "a", 'b' => "o1", 'c' => "c", 'd' => "u2", 'f' => "f4", 'i' => "d4", 'l' => "d8", 'o' => "o2", 's' => "d2", 'x' => "x2",
    'h' => "x2", 'H' => "x4", 'D' => "u4", 'O' => "o4", 'X' => "x4", 'B' => "o2", 'I' => "d8", 'L' => "d8", 'F' => "f8", 'e' => "f8")
const ODWIDTHS = Dict("o1" => 3, "o2" => 6, "o4" => 11, "o8" => 22, "x1" => 2, "x2" => 4, "x4" => 8, "x8" => 16, "d1" => 4, "d2" => 6, "d4" => 11, "d8" => 20,
    "u1" => 3, "u2" => 5, "u4" => 10, "u8" => 20, "f4" => 15, "f8" => 24, "a" => 3, "c" => 3)
const BYTENAMES = split("nul soh stx etx eot enq ack bel bs ht nl vt ff cr so si dle dc1 dc2 dc3 dc4 nak syn etb can em sub esc fs gs rs us sp")

"The formats that a type such as `x1z` or `cx2` asks for: the kind with its size, and whether the text is shown too."
function odtypes(text::String)
    out = Tuple{String,Bool}[]
    s = text
    while !isempty(s)
        m = Base.match(r"^(?:([ac])|([doux])(\d+|[CSIL])?|(f)(\d+|[FDL])?)(z?)", s)
        m ≡ nothing && throw(CommandError("invalid character '$(s[1])' in type string ‘$(text)’"))
        s = s[ncodeunits(m.match)+1:end]
        kind = something(m[1], m[2], m[4])
        size = something(m[3], m[5], kind == "f" ? "8" : "4")
        size = kind ∈ ("a", "c") ? "" : kind == "f" ? get(Dict("F" => "4", "D" => "8", "L" => "16"), size, size) :
               get(Dict("C" => "1", "S" => "2", "I" => "4", "L" => "8"), size, size)
        haskey(ODWIDTHS, kind * size) ||
            throw(CommandError("invalid type string ‘$(text)’;\nthis system doesn't provide a $size-byte $(kind == "f" ? "floating point" : "integral") type"))
        push!(out, (kind * size, !isempty(m[6])))
    end
    return out
end

@command "od" attempt(C) do
    letters_ = join(keys(ODLETTERS))
    opts, names = takeoptions(C, letters_ * "v", "AtNj", Dict("address-radix" => 'A', "format" => 't', "read-bytes" => 'N', "skip-bytes" => 'j', "width" => 'w',
        "output-duplicates" => 'v', "endian" => '\1'); optional = "w", optionallong = "w", valuedlong = "\1")
    function amount(c)
        m = Base.match(r"^(0x[0-9a-f]+|0[0-7]*|[1-9]\d*)(b|[kmgtpe](?:i?b)?)?$"i, value(opts, c))
        n = m ≡ nothing ? nothing : tryparse(Int, m[1]; base = startswith(lowercase(m[1]), "0x") ? 16 : startswith(m[1], '0') ? 8 : 10)
        n ≡ nothing && startswith(lowercase(value(opts, c)), "0x") && (n = tryparse(Int, value(opts, c)[3:end]; base = 16))
        n ≡ nothing && throw(CommandError("invalid -$c argument '$(value(opts, c))'"))
        return m ≡ nothing || m[2] ≡ nothing ? n : wholenumber("$n$(m[2] == "b" ? "b" : uppercase(m[2][1]) * m[2][2:end])"; sizes = true)
    end
    skip_ = has(opts, 'j') ? amount('j') : 0
    most = has(opts, 'N') ? amount('N') : typemax(Int)
    radix = value(opts, 'A', "o")
    radix ∈ ("d", "o", "x", "n") || throw(CommandError("invalid output address radix '$radix'; it must be one character from [doxn]"))
    big_ = value(opts, '\1', "little")
    big_ ∈ ("big", "little") || throw(CommandError("invalid argument ‘$(big_)’ for ‘--endian’"))
    given = copy(get(opts, 't', String[]))
    kinds = Tuple{String,Bool}[]
    for x ∈ get(opts, '\0', String[])
        x == "t" ? append!(kinds, odtypes(popfirst!(given))) : haskey(ODLETTERS, x[1]) && push!(kinds, (ODLETTERS[x[1]], false))
    end
    isempty(kinds) && push!(kinds, ("o2", false))
    sizeof_(kind) = something(tryparse(Int, kind[2:end]), 1)
    unit = maximum(sizeof_(k[1]) for k ∈ kinds)
    width = has(opts, 'w') ? (isempty(value(opts, 'w')) ? 32 : wholenumber(value(opts, 'w'), "-w argument"; least = 1)) : 16
    width % unit == 0 || (complain(C, "warning: invalid width $width; using $unit instead"); width = unit)

    data = UInt8[]
    status = eachinput(C, names) do R
        while length(data) - skip_ < most && (R.stop > R.pos || fillbuffer!(R))
            n = min(R.stop - R.pos, most == typemax(Int) ? typemax(Int) : most + skip_ - length(data))
            append!(data, view(R.buf, R.pos+1:R.pos+n))
            R.pos += n
        end
    end
    skip_ > length(data) && throw(CommandError("cannot skip past end of combined input"))
    data = data[skip_+1:end]
    address(k) = radix == "n" ? "" : string(k + skip_; base = radix == "x" ? 16 : radix == "d" ? 10 : 8, pad = radix == "x" ? 6 : 7)
    function text(kind, bytes)
        kind == "a" && return bytes[1] & 0x7f == 0x7f ? "del" : bytes[1] & 0x7f ≤ 0x20 ? String(BYTENAMES[(bytes[1]&0x7f)+1]) : string(Char(bytes[1] & 0x7f))
        if kind == "c"
            k = findfirst(==(bytes[1]), b"\0\a\b\f\n\r\t\v")
            return k ≢ nothing ? "\\" * "0abfnrtv"[k] : 0x20 ≤ bytes[1] < 0x7f ? string(Char(bytes[1])) : string(bytes[1]; base = 8, pad = 3)
        end
        size = sizeof_(kind)
        x = UInt64(0)
        for k ∈ 1:size
            x |= UInt64(k ≤ length(bytes) ? bytes[k] : 0x00) << (8 * (big_ == "big" ? size - k : k - 1))
        end
        kind[1] == 'x' && return string(x; base = 16, pad = 2size)
        kind[1] == 'o' && return string(x; base = 8, pad = ODWIDTHS[kind])
        kind[1] == 'u' && return string(x)
        kind[1] == 'd' && return string(size == 8 ? reinterpret(Int64, x) : Int64(x) - (x >> (8size - 1) == 1 ? Int64(1) << 8size : 0))
        return shortest(size == 4 ? reinterpret(Float32, x % UInt32) : reinterpret(Float64, x))
    end
    block = maximum((ODWIDTHS[k] + 1) * (width ÷ sizeof_(k)) for (k, _) ∈ kinds)
    before = nothing
    starred = false
    for k ∈ 0:width:length(data)-1
        row = data[k+1:min(end, k + width)]
        if row == before && length(row) == width && !has(opts, 'v')
            starred || putline(C, "*")
            starred = true
            continue
        end
        starred = false
        before = row
        for (j, (kind, shown)) ∈ enumerate(kinds)
            size = sizeof_(kind)
            fields = width ÷ size
            extra = block - (ODWIDTHS[kind] + 1) * fields       # shared out so that the lines are equally long
            put(C, j == 1 ? address(k) : " "^ncodeunits(address(k)))
            col = 0
            for f ∈ 1:cld(length(row), size)
                w = ODWIDTHS[kind] + 1 + extra * (fields - f + 1) ÷ fields - extra * (fields - f) ÷ fields
                put(C, lpad(text(kind, row[size*(f-1)+1:min(end, size * f)]), w))
                col += w
            end
            shown && put(C, " "^(block - col), "  >", map(b -> 0x20 ≤ b < 0x7f ? Char(b) : '.', row) |> join, "<")
            put(C, "\n")
        end
    end
    radix == "n" || putline(C, address(length(data)))
    status
end
"The shortest text for a number that is read back as the same number."
function shortest(x::T) where {T<:AbstractFloat}
    isfinite(x) || return isnan(x) ? (signbit(x) ? "-nan" : "nan") : x < 0 ? "-inf" : "inf"
    for p ∈ 1:17
        s = formatone("%.$(p)g", Float64(x))
        parse(T, s) == x && return s
    end
    return string(x)
end

"The checksum that POSIX prescribes for `cksum`."
function posixcrc(data::Vector{UInt8})
    crc = 0x00000000
    function step(crc, b)
        x = crc ⊻ (UInt32(b) << 24)
        for _ ∈ 1:8
            x = x & 0x80000000 ≠ 0 ? (x << 1) ⊻ 0x04c11db7 : x << 1
        end
        return x
    end
    for b ∈ data
        crc = step(crc, b)
    end
    n = length(data)
    while n > 0
        crc = step(crc, n % UInt8)
        n >>= 8
    end
    return ~crc
end
@command "cksum" attempt(C) do
    opts, names = takeoptions(C, "", "a", Dict("algorithm" => 'a'))
    value(opts, 'a', "crc") == "crc" || throw(CommandError("the only algorithm that is supported is ‘crc’"))
    eachinput(C, names) do R
        data = UInt8[]
        while R.stop > R.pos || fillbuffer!(R)
            append!(data, view(R.buf, R.pos+1:R.stop))
            R.pos = R.stop
        end
        putline(C, string(posixcrc(data)), " ", string(length(data)), R.name == "-" && isempty(names) ? "" : " " * R.name)
    end
end

# ----------------------------------------------------------------------------
# expressions

@command "expr" attempt(C) do
    a = !isempty(C.args) && C.args[1] == "--" ? C.args[2:end] : C.args
    isempty(a) && throw(CommandError("missing operand"))
    i = 1
    peek() = i ≤ length(a) ? a[i] : ""
    integer(x) = occursin(r"^-?\d+$", x) ? parse(BigInt, x) : nothing
    falsy(x) = isempty(x) || occursin(r"^-?0+$", x)
    bytes = byteorder(environment(C.sh))
    levels = (("|",), ("&",), ("<", "<=", "=", "==", "!=", ">=", ">"), ("+", "-"), ("*", "/", "%"), (":",))
    function matched(s, re)
        p = Pattern(re)
        m = find(p, s, 0)
        m ≢ nothing && m[1] ≠ 0 && (m = nothing)        # it has to begin where the text begins
        p.groups > 0 && return m ≡ nothing || m[3] < 0 ? "" : slice(s, m[3], m[4])
        return m ≡ nothing ? "0" : string(length(slice(s, 0, m[2])))
    end
    function operand(live)
        i ≤ length(a) || throw(CommandError("syntax error: missing argument after ‘$(a[end])’"))
        t = a[i]
        i += 1
        if t == "("
            x = binary(1, live)
            i ≤ length(a) || throw(CommandError("syntax error: expecting ')' after ‘$(a[end])’"))
            a[i] == ")" || throw(CommandError("syntax error: expecting ')' instead of ‘$(a[i])’"))
            i += 1
            return x
        elseif t == ")"
            throw(CommandError("syntax error: unexpected ')'"))
        elseif t == "+"
            i ≤ length(a) || throw(CommandError("syntax error: missing argument after ‘+’"))
            i += 1
            return a[i-1]
        elseif t == "length"
            return string(length(operand(live)))
        elseif t == "match"
            s = operand(live)
            return matched(s, operand(live))
        elseif t == "index"
            s, set = operand(live), operand(live)
            return string(something(findfirst(c -> c ∈ set, collect(s)), 0))
        elseif t == "substr"
            s, p, n = operand(live), integer(operand(live)), integer(operand(live))
            c = collect(s)
            return p ≡ nothing || n ≡ nothing || p < 1 || n < 1 || p > length(c) ? "" : String(c[p:min(end, p + n - 1)])
        end
        return t
    end
    function binary(level, live)
        level > length(levels) && return operand(live)
        x = binary(level + 1, live)
        while i ≤ length(a) && a[i] ∈ levels[level]
            op = a[i]
            i += 1
            y = binary(level + 1, live && !(op == "|" && !falsy(x)) && !(op == "&" && falsy(x)))
            if op == "|"
                x = falsy(x) ? (falsy(y) ? "0" : y) : x
            elseif op == "&"
                x = falsy(x) || falsy(y) ? "0" : x
            elseif op == ":"
                x = matched(x, y)
            elseif op ∈ levels[3]
                m, n = integer(x), integer(y)
                c = m ≢ nothing && n ≢ nothing ? cmp(m, n) : bytes ? cmp(x, y) : cmp(collationkey(x), collationkey(y))
                x = (op == "<" ? c < 0 : op == "<=" ? c ≤ 0 : op ∈ ("=", "==") ? c == 0 : op == "!=" ? c ≠ 0 : op == ">=" ? c ≥ 0 : c > 0) ? "1" : "0"
            elseif live
                m, n = integer(x), integer(y)
                (m ≡ nothing || n ≡ nothing) && throw(CommandError("non-integer argument"))
                op ∈ ("/", "%") && n == 0 && throw(CommandError("division by zero"))
                x = string(op == "+" ? m + n : op == "-" ? m - n : op == "*" ? m * n : op == "/" ? m ÷ n : rem(m, n))
            end
        end
        return x
    end
    result = binary(1, true)
    i > length(a) || throw(CommandError(a[i] == ")" ? "syntax error: unexpected ')'" : "syntax error: unexpected argument ‘$(a[i])’"))
    putline(C, result)
    falsy(result) ? 1 : 0
end
