# Commands of the small shell that compare files.

# ----------------------------------------------------------------------------
# cmp

@command "cmp" attempt(C) do
    opts, names = takeoptions(C, "slb", "in", Dict("silent" => 's', "quiet" => 's', "verbose" => 'l', "print-bytes" => 'b', "ignore-initial" => 'i', "bytes" => 'n'))
    isempty(names) && throw(CommandError("missing operand after '$(C.name)'"))
    skips = [0, 0]
    if has(opts, 'i')
        parts = split(value(opts, 'i'), ':')
        skips .= wholenumber.([parts[1], parts[end]]; sizes = true)
    end
    length(names) > 2 && (skips[1] = wholenumber(names[3]; sizes = true))
    length(names) > 3 && (skips[2] = wholenumber(names[4]; sizes = true))
    length(names) > 4 && throw(CommandError("extra operand '$(names[5])'"))
    length(names) == 1 && push!(names, "-")
    limit = has(opts, 'n') ? wholenumber(value(opts, 'n'); sizes = true) : typemax(Int)
    plain = byteorder(environment(C.sh))
    a, b = map(1:2) do k
        data = wholefile(C, names[k])
        data isa Int && throw(CommandError("$(names[k]): $(errortext(data))"))
        m = min(length(data), skips[k])
        view(data, m+1:m+min(limit, length(data) - m))
    end
    n = min(length(a), length(b))
    first = findfirst(i -> a[i] ≠ b[i], 1:n)
    first ≡ nothing && length(a) == length(b) && return 0
    has(opts, 's') && return 1
    if has(opts, 'l')
        width = ndigits(min(length(a), length(b)))
        shown(x) = lpad(string(x; base = 8), 3) * (has(opts, 'b') ? " " * rpad(showbytes(String([x])), 4) : "")
        for i ∈ 1:n
            a[i] ≠ b[i] && putline(C, lpad(string(i), width), " ", rstrip("$(shown(a[i])) $(shown(b[i]))"))
        end
    elseif first ≢ nothing
        line = 1 + count(==(0x0a), view(a, 1:first-1))
        bytes = has(opts, 'b') ? " is $(lpad(string(a[first]; base = 8), 3)) $(showbytes(String([a[first]]))) $(lpad(string(b[first]; base = 8), 3)) $(showbytes(String([b[first]])))" : ""
        putline(C, "$(names[1]) $(names[2]) differ: $(plain && !has(opts, 'b') ? "char" : "byte") $first, line $line", bytes)
        return 1
    end
    if length(a) ≠ length(b)
        short, m = length(a) < length(b) ? (names[1], length(a)) : (names[2], length(b))
        short = plain ? short : "‘$(short)’"
        if m == 0
            complain(C, "EOF on $short which is empty")
        elseif has(opts, 'l')
            complain(C, "EOF on $short after byte $m")
        else
            lines = count(==(0x0a), view(a, 1:m))
            complain(C, "EOF on $short after byte $m, $(a[m] == 0x0a ? "line $lines" : "in line $(lines + 1)")")
        end
    end
    1
end

"All bytes of a file, or the number of an error."
function wholefile(C::Invocation, name::String)
    name == "-" && return Vector{UInt8}(readall(C.in))
    isdir(fullpath(C, name)) && return Int(Libc.EISDIR)
    src = openinput(inner(C), name)
    src isa Int && return src
    try
        return Vector{UInt8}(readall(src))
    finally
        src ≡ C.in || closestream(src)
    end
end

# ----------------------------------------------------------------------------
# diff

"A file for `diff`."
struct DiffText
    name::String
    lines::Vector{String}
    ended::Bool                 # whether the last line ends in a newline
    binary::Bool
    time::Float64
end

struct DiffRules
    flags::Set{Char}
    context::Int                # lines around a change in the unified format, or -1
    labels::Vector{String}
    excluded::Vector{String}
    options::Vector{String}     # as they were given
end

@command "diff" attempt(C) do
    opts, names = takeoptions(C, "qsurNibBwZa", "Ux", Dict("brief" => 'q', "report-identical-files" => 's', "recursive" => 'r', "new-file" => 'N',
        "ignore-case" => 'i', "ignore-space-change" => 'b', "ignore-blank-lines" => 'B', "ignore-all-space" => 'w', "ignore-trailing-space" => 'Z',
        "text" => 'a', "unified" => 'U', "exclude" => 'x', "label" => '\1', "normal" => '\2'); optionallong = "U", valuedlong = "\1")
    length(names) < 2 && throw(CommandError("missing operand after '$(isempty(names) ? C.name : names[end])'"))
    length(names) > 2 && throw(CommandError("extra operand '$(names[3])'"))
    context = !(has(opts, 'u') || has(opts, 'U')) ? -1 : maximum(x -> isempty(x) ? 3 : wholenumber(x, "context length"), [get(opts, 'U', String[]); has(opts, 'u') ? ["3"] : String[]]; init = 0)
    has(opts, 'U') && !has(opts, 'u') && (context = isempty(value(opts, 'U')) ? 3 : wholenumber(value(opts, 'U'), "context length"))
    given = [a for (i, a) ∈ enumerate(C.args) if startswith(a, '-') && a ≠ "-" || (i > 1 && C.args[i-1] ∈ ("-U", "-x"))]
    rules = DiffRules(Set(keys(opts)), context, get(opts, '\1', String[]), get(opts, 'x', String[]), given)
    a, b = names
    isdir(fullpath(C, a)) ≠ isdir(fullpath(C, b)) && "-" ∉ names && ispath(fullpath(C, a)) && ispath(fullpath(C, b)) &&
        (isdir(fullpath(C, a)) ? (a = within(a, lastpart(b))) : (b = within(b, lastpart(a))))
    diffentries(C, a, b, rules, false)
end

"Compare two files or folders; the status is 0, 1 when they differ, and 2 for trouble."
function diffentries(C::Invocation, a::String, b::String, rules::DiffRules, nested::Bool)::Int
    paths = map(n -> n == "-" ? "" : fullpath(C, n), (a, b))
    there = map((n, p) -> n == "-" || ispath(p), (a, b), paths)
    if any(isdir, paths)
        all(isdir, paths) || ('N' ∈ rules.flags && nested) || return (complain(C, "$(there[1] ? b : a): $(absence(paths[there[1] ? 2 : 1]))"); 2)
        return difffolders(C, a, b, rules, nested)
    end
    status = 0
    for (n, t, p) ∈ zip((a, b), there, paths)
        t || ('N' ∈ rules.flags && any(there)) || (complain(C, "$n: $(absence(p))"); status = 2)
    end
    status == 0 || return status
    texts = map((n, p, t) -> difftext(C, n, p, t), (a, b), paths, there)
    any(x -> x isa Int, texts) && return 2
    A, B = texts::Tuple{DiffText,DiffText}
    same = A.lines == B.lines && A.ended == B.ended
    if !same && (A.binary || B.binary) && 'a' ∉ rules.flags
        putline(C, 'q' ∈ rules.flags ? "Files" : "Binary files", " $a and $b differ")
        return 'q' ∈ rules.flags ? 1 : 2
    end
    hunks = same ? NTuple{4,Int}[] : diffhunks(A, B, rules)
    if isempty(hunks)
        's' ∈ rules.flags && putline(C, "Files $a and $b are identical")
        return 0
    elseif 'q' ∈ rules.flags
        putline(C, "Files $a and $b differ")
        return 1
    end
    nested && putline(C, join(["diff"; rules.options; a; b], ' '))
    rules.context < 0 ? shownormal(C, A, B, hunks) : showunified(C, A, B, hunks, rules)
    return 1
end

function difffolders(C::Invocation, a::String, b::String, rules::DiffRules, nested::Bool)
    list(n) = isdir(fullpath(C, n)) ? [x for x ∈ readdir(fullpath(C, n)) if !any(p -> globmatches(p, x), rules.excluded)] : String[]
    left, right = Set(list(a)), Set(list(b))
    bytes = byteorder(environment(C.sh))
    status = 0
    for n ∈ sort!(collect(union(left, right)); by = n -> bytes ? n : collationkey(n))
        x, y = within(a, n), within(b, n)
        s = if n ∈ left && n ∈ right && isdir(fullpath(C, x)) ≠ isdir(fullpath(C, y))
            kind(p) = kindtext(stat(fullpath(C, p)))
            putline(C, "File $x is a $(kind(x)) while file $y is a $(kind(y))")
            1
        elseif (n ∈ left && n ∈ right) || 'N' ∈ rules.flags
            if isdir(fullpath(C, n ∈ left ? x : y)) && 'r' ∉ rules.flags
                putline(C, "Common subdirectories: $x and $y")
                0
            else
                diffentries(C, x, y, rules, true)
            end
        else
            putline(C, "Only in $(n ∈ left ? a : b): $n")
            1
        end
        status = max(status, s)
    end
    return status
end
globmatches(pattern::String, name::String) = (p = Vector{UInt8}(pattern); globmatches(p, fill(false, length(p)), name))

function difftext(C::Invocation, name::String, path::String, there::Bool)
    there || return DiffText(name, String[], true, false, 0.0)
    data = wholefile(C, name)
    data isa Int && (complain(C, "$name: $(errortext(data))"); return data)
    binary = 0x00 ∈ view(data, 1:min(length(data), 1 << 15))
    ended = isempty(data) || data[end] == 0x0a
    lines = String.(split(String(data), '\n'))
    ended && pop!(lines)
    return DiffText(name, lines, ended, binary, name == "-" ? time() : mtime(path))
end

"The lines as they count for the comparison."
function comparable(A::DiffText, rules::DiffRules)
    f = rules.flags
    lines = map(A.lines) do s
        'i' ∈ f && (s = lowercase(s))
        'w' ∈ f ? replace(s, r"\s+" => "") : 'b' ∈ f ? rstrip(replace(s, r"\s+" => " ")) : 'Z' ∈ f ? rstrip(s) : s
    end
    lines = String.(lines)
    A.ended || any(∈(f), "wbZ") || (lines[end] *= "\n")     # no newline: not the same as the line with one
    return lines
end

"The changes as `(from, to, from, to)`: lines of the one file and the lines of the other in their place."
function diffhunks(A::DiffText, B::DiffText, rules::DiffRules)
    numbers = Dict{String,Int}()
    a, b = map(X -> [get!(numbers, s, length(numbers) + 1) for s ∈ comparable(X, rules)], (A, B))
    da, db = changes(a, b)
    settle!(da, a, gaps(db))
    settle!(db, b, gaps(da))
    out = NTuple{4,Int}[]
    i = j = 1
    while i ≤ length(a) || j ≤ length(b)
        p, q = i, j
        while i ≤ length(a) && da[i]
            i += 1
        end
        while j ≤ length(b) && db[j]
            j += 1
        end
        (i > p || j > q) && push!(out, (p, i - 1, q, j - 1))
        i += 1
        j += 1
    end
    'B' ∈ rules.flags && filter!(h -> !all(isempty, [A.lines[h[1]:h[2]]; B.lines[h[3]:h[4]]]), out)
    return out
end

"""
What has to go from `a` and what has to come from `b` to get from one to the other, with as few
changes as possible: the method of E. W. Myers, "An O(ND) difference algorithm and its
variations", in linear space.
"""
function changes(a::Vector{Int}, b::Vector{Int})
    da, db = fill(true, length(a)), fill(true, length(b))
    # what only one of them has is changed in any case; look at the rest
    ina, inb = Set(a), Set(b)
    ka, kb = findall(∈(inb), a), findall(∈(ina), b)
    x, y = a[ka], b[kb]
    da[ka] .= false
    db[kb] .= false
    size = length(x) + length(y) + 8
    F, B = fill(-1, size), fill(-1, size)
    work = [(1, length(x) + 1, 1, length(y) + 1)]
    while !isempty(work)
        xlo, xhi, ylo, yhi = pop!(work)
        while xlo < xhi && ylo < yhi && x[xlo] == y[ylo]
            xlo += 1
            ylo += 1
        end
        while xlo < xhi && ylo < yhi && x[xhi-1] == y[yhi-1]
            xhi -= 1
            yhi -= 1
        end
        if xlo == xhi || ylo == yhi
            foreach(i -> da[ka[i]] = true, xlo:xhi-1)
            foreach(j -> db[kb[j]] = true, ylo:yhi-1)
            continue
        end
        u, v = middle(x, y, xlo, xhi, ylo, yhi, F, B)
        push!(work, (u, xhi, v, yhi), (xlo, u, ylo, v))
    end
    return da, db
end

"A place on a shortest way through the two pieces, where the ways from both ends meet."
function middle(x, y, xlo, xhi, ylo, yhi, F, B)
    N, M = xhi - xlo, yhi - ylo
    Δ = N - M
    limit = (N + M + 1) ÷ 2
    o = limit + 2                           # where diagonal 0 is in `F` and `B`
    function advance(V, d, k)               # the best step onto diagonal `k`, or -1
        d == 0 && return 0
        -M ≤ k ≤ N || return -1
        right = k > -d && 0 ≤ V[o+k-1] < N ? V[o+k-1] + 1 : -1
        down = k < d && V[o+k+1] ≥ 0 && V[o+k+1] - k ≤ M ? V[o+k+1] : -1
        return max(right, down)
    end
    for d ∈ 0:limit
        for k ∈ -d:2:d
            u = advance(F, d, k)
            while u ≥ 0 && u < N && u - k < M && x[xlo+u] == y[ylo+u-k]
                u += 1
            end
            F[o+k] = u
            if u ≥ 0 && isodd(Δ) && abs(Δ - k) < d && B[o+Δ-k] ≥ 0 && u + B[o+Δ-k] ≥ N
                return xlo + u, ylo + u - k
            end
        end
        for k ∈ -d:2:d
            u = advance(B, d, k)
            while u ≥ 0 && u < N && u - k < M && x[xhi-1-u] == y[yhi-1-u+k]
                u += 1
            end
            B[o+k] = u
            if u ≥ 0 && iseven(Δ) && abs(Δ - k) ≤ d && F[o+Δ-k] ≥ 0 && u + F[o+Δ-k] ≥ N
                return xhi - u, yhi - u + k
            end
        end
    end
    error("no way through")
end

"For each number of lines that stay: whether the changes in this file include some right behind them."
function gaps(changed::Vector{Bool})
    out = [false]
    for c ∈ changed
        c ? (out[end] = true) : push!(out, false)
    end
    return out
end

"""
Many changes can be told in several ways: from `x y x` the first or the last `x` can go. Move each
run of changed lines down as far as possible, joined with others that it meets on the way up or
down, but not past a place where the other file has a change as well.
"""
function settle!(changed::Vector{Bool}, items::Vector{Int}, gaps::Vector{Bool})
    n = length(items)
    i, kept = 1, 0                          # `kept` lines before the run stay
    while i ≤ n
        if !changed[i]
            kept += 1
            i += 1
            continue
        end
        s = i
        while i ≤ n && changed[i]
            i += 1
        end
        best = 0
        while true
            before = i - s
            while s > 1 && items[s-1] == items[i-1]
                changed[s-1], changed[i-1] = true, false
                s -= 1; i -= 1; kept -= 1
                while s > 1 && changed[s-1]
                    s -= 1
                end
            end
            best = gaps[kept+1] ? i : 0
            while i ≤ n && items[s] == items[i]
                changed[s], changed[i] = false, true
                s += 1; i += 1; kept += 1
                while i ≤ n && changed[i]
                    i += 1
                end
                gaps[kept+1] && (best = i)
            end
            before == i - s && break
        end
        while 0 < best < i
            changed[s-1], changed[i-1] = true, false
            s -= 1; i -= 1; kept -= 1
        end
    end
    return
end

function showline(C::Invocation, mark::String, X::DiffText, i::Int)
    putline(C, mark, X.lines[i])
    i == length(X.lines) && !X.ended && putline(C, "\\ No newline at end of file")
end

function shownormal(C::Invocation, A::DiffText, B::DiffText, hunks)
    span(x, y) = x ≥ y ? string(y) : "$x,$y"
    for (p, i, q, j) ∈ hunks
        putline(C, span(p, i), i < p ? "a" : j < q ? "d" : "c", span(q, j))
        foreach(k -> showline(C, "< ", A, k), p:i)
        i ≥ p && j ≥ q && putline(C, "---")
        foreach(k -> showline(C, "> ", B, k), q:j)
    end
end

function showunified(C::Invocation, A::DiffText, B::DiffText, hunks, rules::DiffRules)
    K = Clock(environment(C.sh))
    for (k, mark, X) ∈ ((1, "--- ", A), (2, "+++ ", B))
        whole = floor(Int, X.time)
        nanos = lpad(string(floor(Int, (X.time - whole) * 1e9)), 9, '0')
        putline(C, mark, k ≤ length(rules.labels) ? rules.labels[k] : X.name * "\t" * formattime(K, "%Y-%m-%d %H:%M:%S.$nanos %z", whole, false))
    end
    n = rules.context
    span(lo, hi) = hi == lo ? string(lo) : hi < lo ? "$hi,0" : "$lo,$(hi - lo + 1)"
    k = 1
    while k ≤ length(hunks)
        m = k
        while m < length(hunks) && hunks[m+1][1] - hunks[m][2] - 1 ≤ 2n
            m += 1
        end
        lo, hi = max(1, hunks[k][1] - n), min(length(A.lines), hunks[m][2] + n)
        shift = hunks[k][3] - hunks[k][1]
        putline(C, "@@ -", span(lo, hi), " +", span(lo + shift, hunks[m][4] + hi - hunks[m][2]), " @@")
        i = lo
        for (p, e, q, j) ∈ hunks[k:m]
            foreach(x -> showline(C, " ", A, x), i:p-1)
            foreach(x -> showline(C, "-", A, x), p:e)
            foreach(x -> showline(C, "+", B, x), q:j)
            i = e + 1
        end
        foreach(x -> showline(C, " ", A, x), i:hi)
        k = m + 1
    end
end

# ----------------------------------------------------------------------------
# sorted files

@command "comm" attempt(C) do
    opts, files = takeoptions(C, "123z", "", Dict("output-delimiter" => '\1', "total" => '\2', "check-order" => '\3', "nocheck-order" => '\4', "zero-terminated" => 'z');
                              valuedlong = "\1")
    length(files) < 2 && throw(CommandError(isempty(files) ? "missing operand" : "missing operand after '$(files[1])'"))
    length(files) > 2 && throw(CommandError("extra operand '$(files[3])'"))
    stop = has(opts, 'z') ? 0x00 : 0x0a
    lists = map(files) do f
        lines, status = alllines(C, [f], stop)
        status == 0 || throw(CommandError("", 1))
        lines
    end
    a, b = lists
    bytes = byteorder(environment(C.sh))
    key(s) = bytes ? s : collationkey(s)
    disorder = [false, false]
    unpaired = false
    function check(k, lines, i)                 # line i is about to be passed
        has(opts, '\4') || !(unpaired || has(opts, '\3')) && return
        i < length(lines) && key(lines[i+1]) < key(lines[i]) && !disorder[k] || return
        disorder[k] = true
        complain(C, "file $k is not in sorted order")
        has(opts, '\3') && throw(CommandError("", 1))
    end
    tab = value(opts, '\1', "\t")
    lead(k) = k == 1 ? "" : k == 2 ? (has(opts, '1') ? "" : tab) : (has(opts, '1') ? "" : tab) * (has(opts, '2') ? "" : tab)
    counts = [0, 0, 0]
    function show(k, s)
        counts[k] += 1
        has(opts, Char('0' + k)) || put(C, lead(k), s, has(opts, 'z') ? "\0" : "\n")
    end
    i = j = 1
    while i ≤ length(a) || j ≤ length(b)
        c = i > length(a) ? 1 : j > length(b) ? -1 : cmp(key(a[i]), key(b[j]))
        c == 0 || (unpaired = true)
        c == 0 ? show(3, a[i]) : c < 0 ? show(1, a[i]) : show(2, b[j])
        c ≤ 0 && (check(1, a, i); i += 1)
        c ≥ 0 && (check(2, b, j); j += 1)
    end
    has(opts, '\2') && putline(C, join(counts, tab), tab, "total")
    any(disorder) ? complain(C, "input is not in sorted order") : 0
end

@command "join" attempt(C) do
    opts, files = takeoptions(C, "iz", "12tjaveo", Dict("ignore-case" => 'i', "zero-terminated" => 'z', "header" => '\1', "check-order" => '\2', "nocheck-order" => '\3'))
    length(files) < 2 && throw(CommandError(isempty(files) ? "missing operand" : "missing operand after '$(files[1])'"))
    length(files) > 2 && throw(CommandError("extra operand '$(files[3])'"))
    t = value(opts, 't')
    t = t == "\\0" ? "\0" : t
    length(t) > 1 && throw(CommandError("multi-character tab '$t'"))
    sep = isempty(t) ? " " : t
    cutup(s) = isempty(t) ? String.(split(s, (' ', '\t', '\n'); keepempty = false)) : String.(split(s, t))
    fields = [wholenumber(value(opts, c, value(opts, 'j', "1")), "field number") for c ∈ "12"]
    any(<(1), fields) && throw(CommandError("invalid field number: '0'"))
    sides(c) = [x == "1" ? 1 : x == "2" ? 2 : throw(CommandError("invalid file number: '$x'")) for x ∈ get(opts, c, String[])]
    lonely = union(sides('a'), sides('v'))
    columns = Tuple{Int,Int}[]
    for x ∈ split(join(get(opts, 'o', String[]), ' '), (',', ' '); keepempty = false)
        m = Base.match(r"^(?:0|([12])\.([1-9]\d*))$", x)
        x == "auto" || m ≢ nothing || throw(CommandError("invalid field specifier: '$x'"))
        x == "auto" || push!(columns, m[1] ≡ nothing ? (0, 0) : (parse(Int, m[1]), parse(Int, m[2])))
    end
    stop = has(opts, 'z') ? 0x00 : 0x0a
    texts = map(files) do f
        lines, status = alllines(C, [f], stop)
        status == 0 || throw(CommandError("", 1))
        lines
    end
    lines = [cutup.(x) for x ∈ texts]
    if "auto" ∈ split(join(get(opts, 'o', String[]), ' '), (',', ' '))
        counts = [isempty(x) ? 0 : length(x[1]) for x ∈ lines]
        columns = [(0, 0); [(k, j) for k ∈ 1:2 for j ∈ 1:counts[k] if j ≠ fields[k]]]
    end
    at(x, k) = k ≤ length(x) ? x[k] : ""
    bytes = byteorder(environment(C.sh))
    keys_ = [[at(x, fields[k]) for x ∈ lines[k]] for k ∈ 1:2]
    has(opts, 'i') && (keys_ = [lowercase.(x) for x ∈ keys_])
    order = [[bytes || has(opts, 'i') ? codeunits(s) : collationkey(s) for s ∈ x] for x ∈ keys_]
    fill_(s) = isempty(s) ? value(opts, 'e') : s
    "One line of the result, from a line of each file or of one of them."
    function show(i, j)
        x, y = i == 0 ? String[] : lines[1][i], j == 0 ? String[] : lines[2][j]
        key = i == 0 ? at(y, fields[2]) : at(x, fields[1])
        out = if isempty(columns)
            [key; [fill_(x[k]) for k ∈ eachindex(x) if k ≠ fields[1]]; [fill_(y[k]) for k ∈ eachindex(y) if k ≠ fields[2]]]
        else
            [fill_(f == 0 ? key : at(f == 1 ? x : y, k)) for (f, k) ∈ columns]
        end
        put(C, join(out, sep), has(opts, 'z') ? "\0" : "\n")
    end
    warned, unpaired = [false, false], false
    "Line `i` of file `k` is passed: see whether the next one is in order."
    function check(k, i)
        i < length(order[k]) && !warned[k] && !has(opts, '\3') && (unpaired || has(opts, '\2')) && order[k][i+1] < order[k][i] || return
        warned[k] = true
        complain(C, "$(files[k]):$(i + 1): is not sorted: $(texts[k][i+1])")
        has(opts, '\2') && throw(CommandError("", 1))
    end
    i = j = 1
    n, m = length.(order)
    if has(opts, '\1') && (n > 0 || m > 0)
        show(Int(n > 0), Int(m > 0))
        i, j = 1 + (n > 0), 1 + (m > 0)
    end
    while i ≤ n || j ≤ m
        c = i > n ? 1 : j > m ? -1 : cmp(order[1][i], order[2][j])
        if c < 0
            unpaired = true
            1 ∈ lonely && show(i, 0)
            check(1, i)
            i += 1
        elseif c > 0
            unpaired = true
            2 ∈ lonely && show(0, j)
            check(2, j)
            j += 1
        else
            p, q = i, j
            while p < n && order[1][p+1] == order[1][i]
                p += 1
            end
            while q < m && order[2][q+1] == order[2][j]
                q += 1
            end
            has(opts, 'v') || foreach(((x, y),) -> show(x, y), ((x, y) for x ∈ i:p for y ∈ j:q))
            check(1, p)
            check(2, q)
            i, j = p + 1, q + 1
        end
    end
    any(warned) ? complain(C, "input is not in sorted order") : 0
end
