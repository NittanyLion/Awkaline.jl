# Commands of the small shell that search and edit: grep, sed, find and xargs.

# ----------------------------------------------------------------------------
# patterns

"""
A regular expression of `grep` or `sed` as one of awk's, or with `perl` as one of Julia's. `ere`:
in the extended notation. `sed`: with its escape sequences for characters.
"""
function translated(re::String; ere::Bool, sed::Bool = false, perl::Bool = false, multiline::Bool = false)
    out = IOBuffer()
    depth = 0                                   # groups that are open
    s = collect(re)
    n = length(s)
    i = 1
    start = true                                # where `*` stands for itself and `^` is an anchor
    literal(c) = print(out, c ∈ "\\^\$.[]|()*+?{}/" ? "\\" : "", c)
    first_, last_ = perl && !multiline ? ("\\A", "\\z") : ("^", "\$")
    while i ≤ n
        c = s[i]
        if c == '\\' && i < n
            d = s[i+1]
            i += 2
            x = sed ? sedchar(s, i, d) : nothing
            if x ≢ nothing
                literal(x[1])
                i = x[2]
            elseif d ∈ "(){}|+?"
                if !ere
                    depth += d == '(' ? 1 : d == ')' ? -1 : 0
                    depth < 0 && throw(CommandError("Unmatched ) or \\)"))
                    d == '{' && !occursin("\\}", String(s[i:n])) && throw(CommandError("Unmatched \\{"))
                end
                print(out, ere ? "\\" : "", d)
                start = !ere && d ∈ "(|"
                continue
            elseif d == 'b'
                print(out, perl ? "\\b" : "\\y")
            elseif d ∈ "<>" && perl
                print(out, d == '<' ? "\\b(?=\\w)" : "\\b(?<=\\w)")
            elseif d == '`' || d == '\''
                print(out, perl ? (d == '`' ? "\\A" : "\\z") : "\\$d")
            elseif d ∈ "wWsSB<>" || isdigit(d) || (d == 'n' && sed)
                print(out, '\\', d)
            else
                literal(d)
            end
            start = false
            continue
        elseif c == '['
            j = i + 1
            j ≤ n && s[j] == '^' && (j += 1)
            j ≤ n && s[j] == ']' && (j += 1)
            while j ≤ n && s[j] ≠ ']'
                if s[j] == '[' && j < n && s[j+1] ∈ ":.="
                    k = j + 2
                    while k < n && !(s[k] == s[j+1] && s[k+1] == ']')
                        k += 1
                    end
                    k < n && (j = k + 1)
                end
                j += 1
            end
            j > n && throw(CommandError(i == n ? "Invalid regular expression" : "Unmatched [, [^, [:, [., or [="))
            k = i
            while k ≤ j
                if s[k] == '\\'                 # it stands for itself, but `sed` knows some characters
                    x = sed && k < j ? (s[k+1] == 'n' ? ('\n', k + 2) : s[k+1] == ']' ? nothing : sedchar(s, k + 2, s[k+1])) : nothing
                    print(out, x ≡ nothing ? "\\\\" : x[1])
                    k = x ≡ nothing ? k + 1 : x[2]
                    continue
                end
                print(out, perl && s[k] == '[' && k > i && !(k < j && s[k+1] ∈ ":.=") ? "\\[" : s[k])
                k += 1
            end
            i = j + 1
        elseif !ere && c ∈ "(){}|+?"
            print(out, '\\', c)
            i += 1
        elseif ere && start && c ∈ "*+?"         # nothing to repeat
            sed && throw(CommandError("Invalid preceding regular expression"))
            i += 1
            continue
        elseif c == '*' && start
            print(out, "\\*")
            i += 1
        elseif c == '^'
            print(out, ere || start ? first_ : "\\^")
            i += 1
            ere || start || (start = false; continue)
            continue
        elseif c == '$'
            print(out, ere || i == n || (i + 2 ≤ n && s[i+1] == '\\' && s[i+2] ∈ ")|") ? last_ : "\\\$")
            i += 1
        else
            if ere && sed
                depth += c == '(' ? 1 : c == ')' ? -1 : 0
                depth < 0 && throw(CommandError("Unmatched ) or \\)"))
                if c == '{'
                    inside = Base.match(r"^\{([^}]*)(\}?)", String(s[i:n]))
                    isempty(inside[2]) && throw(CommandError("Unmatched \\{"))
                    occursin(r"^\d*,?\d*$", inside[1]) && inside[1] ∉ ("", ",") || inside[1] == "," || throw(CommandError("Invalid content of \\{\\}"))
                end
            end
            print(out, c)
            i += 1
            start = ere && c ∈ "(|"
            continue
        end
        start = false
    end
    return String(take!(out))
end
"The character that an escape sequence of `sed` stands for, and what comes after it, or `nothing`."
function sedchar(s::Vector{Char}, i::Int, c::Char)
    k = findfirst(==(c), "afrtv")
    k ≡ nothing || return ("\a\f\r\t\v"[k], i)
    c == 'c' && i ≤ length(s) && return (Char(UInt32(uppercase(s[i])) ⊻ 0x40), i + 1)
    base, len = c == 'd' ? (10, 3) : c == 'o' ? (8, 3) : c == 'x' ? (16, 2) : return nothing
    j = i
    while j ≤ length(s) && j < i + len && tryparse(Int, string(s[j]); base) ≢ nothing
        j += 1
    end
    j == i && return nothing
    return (Char(parse(Int, String(s[i:j-1]); base) & 0xff), j)
end

"A pattern of `grep` or `sed`: an `AwkRegex`, or a Julia `Regex` where awk's cannot do it."
struct Pattern
    re::Any
    groups::Int
end
function Pattern(text::String; ere::Bool = false, icase::Bool = false, sed::Bool = false, multiline::Bool = false)
    back = occursin(r"^(?:[^\\]|\\[^1-9])*\\[1-9]"s, text)
    if back || multiline
        try
            return Pattern(Regex(translated(text; ere, sed, perl = true, multiline), (icase ? "i" : "") * (multiline ? "m" : "s")), count(==('('), text))
        catch e
            e isa ErrorException || rethrow()
            throw(CommandError("Invalid regular expression"))
        end
    end
    return Pattern(awkpattern(translated(text; ere, sed), icase)...)
end
function awkpattern(source::String, icase::Bool)
    try
        re = AwkRegex(source; icase, bytemode = false)
        return re, re.ngroups
    catch e
        e isa RegexError || rethrow()
        throw(CommandError(e.msg))
    end
end
"Offsets of the match and its groups at or after `from`, or `nothing`."
function find(p::Pattern, s::String, from::Int)
    if p.re isa AwkRegex
        so, eo = search(p.re, s, from)
        so < 0 && return nothing
        return p.groups == 0 ? [so, eo] : captures(p.re, s, so, eo)
    end
    isvalid(s) || (s = replace(s, !isvalid => '\ufffd'))    # cannot be searched otherwise
    m = Base.match(p.re, s, thisind(s, min(from + 1, ncodeunits(s) + 1)))
    m ≡ nothing && return nothing
    out = [m.offset - 1, m.offset - 1 + ncodeunits(m.match)]
    for (k, c) ∈ enumerate(m.captures)
        c ≡ nothing ? push!(out, -1, -1) : push!(out, m.offsets[k] - 1, m.offsets[k] - 1 + ncodeunits(c))
    end
    return out
end

# ----------------------------------------------------------------------------
# grep

const GREPOPTIONS = Dict("extended-regexp" => 'E', "fixed-strings" => 'F', "basic-regexp" => 'G', "perl-regexp" => 'P', "invert-match" => 'v',
    "ignore-case" => 'i', "count" => 'c', "line-number" => 'n', "files-with-matches" => 'l', "quiet" => 'q', "silent" => 'q',
    "no-messages" => 's', "only-matching" => 'o', "word-regexp" => 'w', "line-regexp" => 'x', "no-filename" => 'h',
    "with-filename" => 'H', "recursive" => 'r', "dereference-recursive" => 'R', "regexp" => 'e', "max-count" => 'm', "after-context" => 'A',
    "before-context" => 'B', "context" => 'C', "file" => 'f', "files-without-match" => 'L', "text" => 'a', "byte-offset" => 'b', "null" => 'Z',
    "null-data" => 'z', "directories" => 'd', "binary" => 'U', "include" => '\1', "exclude" => '\2', "exclude-dir" => '\3', "label" => '\4',
    "line-buffered" => '\5', "binary-files" => '\6', "color" => '\a', "colour" => '\a', "no-ignore-case" => '\b')

@command ("grep", "egrep", "fgrep") attempt(C) do
    opts, args = takeoptions(C, "EFGPviycnlLqsowxhHrRabZzIU", "emABCfd", GREPOPTIONS; number = 'C', valuedlong = "\1\2\3\4\6", optionallong = "\a")
    crlf = textmode!(C, has(opts, 'U'))
    lastgiven(opts, "\a") == '\a' && value(opts, '\a') == "always" && throw(CommandError("--color=always: not supported"))
    texts = String[]
    for (c, x) ∈ (c => x for c ∈ "ef" for x ∈ get(opts, c, String[]))
        if c == 'e'
            append!(texts, split(x, '\n'))
        else
            lines, failed = alllines(C, [x])
            failed == 0 || throw(CommandError("", 2))
            append!(texts, lines)
        end
    end
    if !has(opts, 'e') && !has(opts, 'f')
        isempty(args) && (write(C.err, "Usage: grep [OPTION]... PATTERNS [FILE]...\n"); return 2)
        append!(texts, split(popfirst!(args), '\n'))
    end
    kind = lastgiven(opts, "EFGP")
    kind == '\0' && (kind = C.name == "fgrep" ? 'F' : C.name == "egrep" ? 'E' : 'G')
    icase = lastgiven(opts, "iy\b") ∈ ('i', 'y')
    quote_(s) = replace(s, r"[][\\.*^$+?(){}|]" => m -> "\\" * m)
    pats = Pattern[]
    if kind == 'P'
        for s ∈ texts
            try
                push!(pats, Pattern(Regex(has(opts, 'x') ? "^(?:$s)\$" : s, icase ? "i" : ""), 0))
            catch e
                e isa ErrorException || rethrow()
                throw(CommandError(replace(e.msg, r"^PCRE compilation error: (.*) at offset \d+$" => s"\1")))
            end
        end
    else
        plain = String[]
        for s ∈ texts
            back = kind ≠ 'F' && occursin(r"^(?:[^\\]|\\[^1-9])*\\[1-9]"s, s)
            kind == 'E' && (m = Base.match(r"(?:^|[(|^])([*+?])", replace(s, r"\\.|\[\^?\]?[^\]]*\]"s => "x"))) ≢ nothing &&
                complain(C, "warning: $(m[1]) at start of expression")
            t = back ? s : kind == 'F' ? quote_(s) : translated(s; ere = kind == 'E')
            has(opts, 'x') && (t = back && kind == 'G' ? "^\\($t\\)\$" : "^($t)\$")
            back ? push!(pats, Pattern(t; ere = kind == 'E', icase)) : push!(plain, t)
        end
        # one expression for all of them is much faster
        isempty(plain) || push!(pats, Pattern(awkpattern(length(plain) == 1 ? plain[1] : join(("($t)" for t ∈ plain), '|'), icase)[1], 0))
    end
    single = bytelocale(environment(C.sh))
    function isword(s, a)
        0 ≤ a < ncodeunits(s) || return false
        (single || codeunit(s, a + 1) < 0x80) && return isnamebyte(codeunit(s, a + 1))
        c = s[thisind(s, a + 1)]
        return isvalid(c) && (isletter(c) || isnumeric(c))
    end
    wordat(s, a, b) = !isword(s, a - 1) && !isword(s, b)
    function hit(s, from = 0)
        best = nothing
        for p ∈ pats
            i = from
            while true
                m = find(p, s, i)
                m ≡ nothing && break
                a, b = m[1], m[2]
                if has(opts, 'w')               # try shorter ones, then further on
                    while b > a && !wordat(s, a, b)
                        m = find(p, slice(s, 0, thisind(s, b) - 1), a)
                        b = m ≢ nothing && m[1] == a ? m[2] : a
                    end
                    if b == a && !wordat(s, a, b) || (b == a && m ≢ nothing && m[2] > a)
                        i = a + 1
                        i > ncodeunits(s) && break
                        continue
                    end
                end
                (best ≡ nothing || a < best[1] || (a == best[1] && b > best[2])) && (best = (a, b))
                break
            end
        end
        return best
    end

    files = args
    recursive = has(opts, 'r') || has(opts, 'R')
    folders = oneof(value(opts, 'd', "read"), "--directories", "read", "recurse", "skip")
    recursive |= folders == "recurse"
    globs(c) = get(opts, c, String[])
    wanted(name) = !any(g -> globmatches(g, name), globs('\2')) && (!has(opts, '\1') || any(g -> globmatches(g, name), globs('\1')))
    failed = false
    if recursive
        roots = isempty(files) ? [""] : files
        files = String[]
        function collectfiles(path, named)
            full = fullpath(C, isempty(path) ? "." : path)
            islink(full) && !named && !has(opts, 'R') && return
            if isdir(full)
                named || !any(g -> globmatches(g, lastpart(path)), globs('\3')) || return
                names = try
                    readdir(full)
                catch e
                    istrouble(e) || rethrow()
                    has(opts, 's') || complain(C, "$path: $(failuretext(e))")
                    failed = true
                    return
                end
                foreach(n -> collectfiles(isempty(path) ? n : within(path, n), false), names)
            elseif named || (isfile(full) && wanted(lastpart(path)))
                push!(files, path)
            end
        end
        foreach(r -> collectfiles(r, true), roots)
        isempty(files) && return failed ? 2 : 1
    elseif folders == "skip"
        filter!(f -> !isdir(fullpath(C, f)), files)
        isempty(files) && !isempty(args) && return 1
    end
    has(opts, '\2') && filter!(f -> f == "-" || !any(g -> globmatches(g, lastpart(f)), globs('\2')), files)

    how = lastgiven(opts, "hH")
    named = how == 'H' || (how ≠ 'h' && (length(args) > 1 || (recursive && (isempty(args) || isdir(fullpath(C, args[1]))))))
    listing = lastgiven(opts, "lL")
    silent = has(opts, 'q')
    limit = has(opts, 'm') ? something(tryparse(Int, value(opts, 'm')), missing) : -1
    limit ≡ missing && throw(CommandError("invalid max count"))
    limit < 0 && (limit = typemax(Int))
    function context(c)
        text = value(opts, c, value(opts, 'C', "0"))
        all(isdigit, text) && !isempty(text) || throw(CommandError("$text: invalid context length argument"))
        return something(tryparse(Int, text), typemax(Int) ÷ 2)
    end
    after, ahead = context('A'), context('B')
    stop = has(opts, 'z') ? 0x00 : 0x0a
    ending = String([stop])
    binary = has(opts, 'a') ? "text" : value(opts, '\6', has(opts, 'I') ? "without-match" : "binary")
    binary ∈ ("text", "binary", "without-match") || throw(CommandError("unknown binary-files type"))
    found = false
    quiet = Invocation(C.name, C.args, C.in, C.out, has(opts, 's') ? NullIO() : C.err, C.sh)
    "Look through one file."
    function look(R)
        name = R.name == "-" ? value(opts, '\4', "(standard input)") : R.name
        R.stop > R.pos || (flushwriter!(C.out, false); fillbuffer!(R))
        nulls = binary ≠ "text" && stop ≠ 0x00 && 0x00 ∈ view(R.buf, R.pos+1:R.stop)
        nulls && binary == "without-match" && return
        k = n = shown = due = offset = 0
        kept = Tuple{Int,Int,String}[]
        hidden = false                          # a line that is not text
        function line(j, at, s, mark)
            hidden && return
            if nulls || (binary ≠ "text" && !single && !isvalid(s))
                hidden = true
                return
            end
            named && put(C, name, has(opts, 'Z') ? "\0" : mark)
            has(opts, 'n') && put(C, string(j), mark)
            has(opts, 'b') && put(C, string(at), mark)
            put(C, s, ending)
            has(opts, '\5') && flushwriter!(C.out)
        end
        while (n < limit || due > 0) && (s = nextline!(C, R, stop)) ≢ nothing
            k += 1
            at = offset
            offset += ncodeunits(s) + 1
            m = hit(s)
            if (m ≡ nothing) == has(opts, 'v')
                n < limit || break              # only the lines behind the last match were wanted
                n += 1
                found = true
                (silent || listing ≠ '\0') && break
                has(opts, 'c') && continue
                if has(opts, 'o')
                    while m ≢ nothing && !has(opts, 'v')
                        m[2] > m[1] && line(k, at + m[1], slice(s, m[1], m[2]), ":")
                        i = max(m[2], m[1] + 1)
                        i > ncodeunits(s) && break
                        m = hit(s, i)
                    end
                    continue
                end
                (after > 0 || ahead > 0) && shown > 0 && k - length(kept) > shown + 1 && !hidden && put(C, "--\n")
                foreach(x -> line(x..., "-"), kept)
                empty!(kept)
                line(k, at, s, ":")
                shown = k
                due = after
            elseif due > 0
                has(opts, 'o') || line(k, at, s, "-")
                shown = k
                due -= 1
            elseif ahead > 0
                push!(kept, (k, at, s))
                length(kept) > ahead && popfirst!(kept)
            end
            hidden && break
        end
        hidden && putline(C, "grep: ", name, ": binary file matches")
        silent && return
        if listing ≠ '\0'
            (listing == 'l') == (n > 0) && put(C, name, has(opts, 'Z') ? "\0" : "\n")
        elseif has(opts, 'c')
            put(C, named ? name * (has(opts, 'Z') ? "\0" : ":") : "", string(n), "\n")
        end
    end
    status = 0
    for f ∈ (limit == 0 ? String[] : isempty(files) ? ["-"] : files)
        silent && found && break                # with `-q` one line is enough
        status = max(status, eachinput(look, quiet, [f]; text = crlf & 1 ≠ 0))
    end
    silent && found ? 0 : status ≠ 0 || failed ? 2 : found ? 0 : 1
end

# ----------------------------------------------------------------------------
# sed

struct SedCommand
    from::Any                   # line number, Pattern, :last or nothing
    to::Any
    negate::Bool
    name::Char
    text::String
    pattern::Any
    flags::Any
    target::Base.RefValue{Int}
    active::Base.RefValue{Int}  # last line of a range that has begun, 0 if none, −1 if open
end

"""
Read a script of `sed`. `pieces` are its parts, each with the text that names it in messages, or
`nothing` for those from the command line.
"""
function sedscript(pieces::Vector{Tuple{String,Any}}, ere::Bool, sandbox::Bool)
    s = collect(join(first.(pieces), '\n'))
    i = 1
    n = length(s)
    out = SedCommand[]
    blocks = Int[]
    labels = Dict{String,Int}()
    function fail(text, at = i - 1)
        k = 1
        while k < length(pieces) && at > length(pieces[k][1])
            at -= length(pieces[k][1]) + 1
            k += 1
        end
        file = pieces[k][2]
        file ≡ nothing || throw(CommandError("file $file line $(1 + count(==('\n'), first(pieces[k][1], at - 1))): $text"))
        number = count(p -> p[2] ≡ nothing, pieces[1:k])
        throw(CommandError("-e expression #$number, char $at: $text"))
    end
    peek() = i ≤ n ? s[i] : '\0'
    skip(set) = while i ≤ n && s[i] ∈ set
        i += 1
    end
    function delimited(d, regex, what)          # text up to the delimiter
        buf = IOBuffer()
        inset = false
        while true
            i ≤ n || (i = n + 1; fail(what))
            c = s[i]
            if c == '\\' && i < n
                if s[i+1] == d
                    # the delimiter itself, even where it has a meaning; in a set it needs no backslash
                    print(buf, regex && !inset && d ∈ ".*[]^\$+?(){}|" ? (d ∈ "+?(){}|" && !ere ? d : "\\" * d) : !regex && d == '&' ? "\\&" : d)
                elseif s[i+1] == '\n' && regex
                    print(buf, '\n')
                else
                    print(buf, c, s[i+1])
                end
                i += 2
                continue
            elseif c == '[' && regex && !inset
                inset = true
                print(buf, c)
                i += 1
                peek() == '^' && (print(buf, '^'); i += 1)
                peek() == ']' && (print(buf, ']'); i += 1)
                continue
            elseif c == '[' && inset && i < n && s[i+1] ∈ ":.="
                k = i + 2
                while k < n && !(s[k] == s[i+1] && s[k+1] == ']')
                    k += 1
                end
                if k < n
                    print(buf, String(s[i:k+1]))
                    i = k + 2
                    continue
                end
            elseif c == ']' && inset
                inset = false
            elseif c == d && !inset
                i += 1
                return String(take!(buf))
            elseif c == '\n' && regex
                fail(what, i)
            end
            print(buf, c)
            i += 1
        end
    end
    function number()
        a = i
        skip("0123456789")
        return a == i ? 0 : parse(Int, String(s[a:i-1]))
    end
    function compile(re; keywords...)
        isempty(re) && return :same
        try
            return Pattern(re; ere, sed = true, keywords...)
        catch e
            e isa CommandError || rethrow()
            fail(e.msg)
        end
    end
    function address()
        c = peek()
        if isdigit(c)
            k = number()
            peek() == '~' || return k
            i += 1
            return (k, number())
        elseif c == '$'
            i += 1
            return :last
        elseif c == '/' || c == '\\'
            c == '\\' && (i += 1)
            d = peek()
            i += 1
            re = delimited(d, true, "unterminated address regex")
            icase = multiline = false
            while peek() ∈ ('I', 'M')
                peek() == 'I' ? (icase = true) : (multiline = true)
                i += 1
            end
            return compile(re; icase, multiline)
        end
        return nothing
    end
    function rest()                             # to the end of the line
        a = i
        while i ≤ n && s[i] ≠ '\n'
            i += 1
        end
        return String(s[a:i-1])
    end
    function filename()
        skip(" \t")
        name = rest()
        isempty(name) && fail("missing filename in r/R/w/W commands")
        return name
    end
    safe() = sandbox && fail("e/r/w commands disabled in sandbox mode")
    silent = n ≥ 2 && s[1] == '#' && s[2] == 'n' && (n == 2 || s[3] == '\n')
    while true
        skip(" \t\n;")
        i ≤ n || break
        peek() == '#' && (rest(); continue)
        from = address()
        to = nothing
        skip(" \t")
        if from ≢ nothing && peek() == ','
            i += 1
            skip(" \t")
            if peek() == '+' || peek() == '~'
                kind = s[i]
                i += 1
                to = (kind, number())
            else
                to = address()
                to ≡ nothing && fail("unexpected `,'", i)
            end
        end
        from ≡ 0 && !(to isa Pattern || to ≡ :same) && fail("invalid usage of line address 0", i)
        if from ≡ nothing && peek() ∈ ('+', '~')
            i += 1
            number()
            fail("invalid usage of +N or ~N as first address", i)
        end
        skip(" \t")
        negate = false
        if peek() == '!'
            negate = true
            i += 1
            skip(" \t")
            peek() == '!' && fail("multiple `!'s", i)
        end
        c = peek()
        i > n && fail("missing command", n)
        i += 1
        arg = ""
        pattern = nothing
        flags = nothing
        ends = true                             # whether something has to separate it from the next command
        if c == '{'
            push!(blocks, length(out) + 1)
            ends = false
        elseif c == '}'
            isempty(blocks) && fail("unexpected `}'")
            from ≡ nothing || fail("} doesn't want any addresses")
            out[pop!(blocks)].target[] = length(out) + 1
        elseif c == 's'
            d = peek()
            i += 1
            re = delimited(d, true, "unterminated `s' command")
            arg = delimited(d, false, "unterminated `s' command")
            f = Dict{Char,Any}()
            while i ≤ n && s[i] ∉ "\n;}#"
                x = s[i]
                if x ∈ " \t"
                    i += 1
                    continue
                elseif isdigit(x)
                    haskey(f, 'n') && fail("multiple number options to `s' command", i)
                    f['n'] = number()
                    f['n'] == 0 && fail("number option to `s' command may not be zero")
                    continue
                elseif x == 'w'
                    safe()
                    i += 1
                    f['w'] = filename()
                    break
                end
                x ∈ "gpiImMe" || fail("unknown option to `s'", i)
                x == 'e' && safe()
                haskey(f, x) && x ∈ "gp" && fail("multiple `$x' options to `s' command", i)
                f[x ∈ "iI" ? 'i' : x ∈ "mM" ? 'm' : x] = true
                i += 1
            end
            pattern = compile(re; icase = haskey(f, 'i'), multiline = haskey(f, 'm'))
            groups = pattern isa Pattern ? pattern.groups : 9
            for m ∈ eachmatch(r"\\(.)"s, arg)
                isdigit(m[1][1]) && m[1][1] - '0' > groups && fail("invalid reference \\$(m[1]) on `s' command's RHS")
            end
            flags = f
        elseif c == 'y'
            d = peek()
            i += 1
            function characters(text)
                t, k = collect(text), 1
                list = Char[]
                while k ≤ length(t)
                    if t[k] == '\\' && k < length(t)
                        x = t[k+1] == 'n' ? ('\n', k + 2) : t[k+1] == '\\' ? ('\\', k + 2) : sedchar(t, k + 2, t[k+1])
                        x ≡ nothing || (push!(list, x[1]); k = x[2]; continue)
                    end
                    push!(list, t[k])
                    k += 1
                end
                return list
            end
            a = characters(delimited(d, false, "unterminated `y' command"))
            b = characters(delimited(d, false, "unterminated `y' command"))
            length(a) == length(b) || fail("strings for `y' command are different lengths")
            flags = Dict(reverse(collect(zip(a, b))))
        elseif c ∈ "aic"
            skip(" \t")
            i > n && fail("expected \\ after `a', `c' or `i'")
            if peek() == '\\'
                i += 1
                a = i
                skip(" \t")
                peek() == '\n' ? (i += 1) : (i = a)
            end
            buf = IOBuffer()
            while i ≤ n && s[i] ≠ '\n'
                if s[i] == '\\' && i < n
                    i += 1
                    x = position(buf) == 0 ? nothing : sedchar(s, i + 1, s[i])
                    x ≡ nothing || (print(buf, x[1]); i = x[2]; continue)
                elseif s[i] == '\\'
                    i += 1
                    break
                end
                print(buf, s[i])
                i += 1
            end
            arg = String(take!(buf)) * "\n"
            ends = false
        elseif c ∈ ":btT"
            from ≡ nothing || c ≠ ':' || fail(": doesn't want any addresses")
            skip(" \t")
            a = i
            while i ≤ n && s[i] ∉ (c == ':' ? "\n;" : "\n;} \t")
                i += 1
            end
            arg = String(strip(String(s[a:i-1])))
            c == ':' && isempty(arg) && fail("\":\" lacks a label")
            c == ':' && (labels[arg] = length(out) + 1)
        elseif c ∈ "rRwW"
            safe()
            arg = filename()
        elseif c == 'e'
            safe()
            skip(" \t")
            arg = rest()
        elseif c == 'v'
            rest()
        elseif c ∈ "qQlL"
            c == 'L' && fail("unknown command: `L'")
            c ∈ "qQ" && to ≢ nothing && fail("command only uses one address")
            skip(" \t")
            a = i
            skip("0123456789")
            arg = String(s[a:i-1])
        elseif c ∉ "=dDgGhHnNpPxzF"
            fail(c == '\n' || c == ';' ? "missing command" : "unknown command: `$c'")
        end
        if ends
            skip(" \t")
            i > n || s[i] ∈ "\n;}#" || fail("extra characters after command", i)
        end
        push!(out, SedCommand(from, to, negate, c, arg, pattern, flags, Ref(0), Ref(0)))
    end
    isempty(blocks) || fail("unmatched `{'", 0)
    for c ∈ out
        if c.name ∈ "btT"
            c.target[] = isempty(c.text) ? length(out) + 1 : get(labels, c.text, 0)
            c.target[] == 0 && throw(CommandError("can't find label for jump to `$(c.text)'", 4))
        end
    end
    return out, silent
end

"What `s` puts in place of a match."
function sedreplacement(text::String, s::String, m::Vector{Int})
    out = IOBuffer()
    mode = ' '
    once = ' '
    function add(x)
        for c ∈ x
            c = once == 'u' ? uppercase(c) : once == 'l' ? lowercase(c) : mode == 'U' ? uppercase(c) : mode == 'L' ? lowercase(c) : c
            once = ' '
            print(out, c)
        end
    end
    t = collect(text)
    i = 1
    while i ≤ length(t)
        c = t[i]
        if c == '\\' && i < length(t)
            d = t[i+1]
            i += 2
            x = sedchar(t, i, d)
            if isdigit(d)
                k = d - '0'
                2k + 2 ≤ length(m) && m[2k+1] ≥ 0 && add(slice(s, m[2k+1], m[2k+2]))
            elseif x ≢ nothing
                add(string(x[1]))
                i = x[2]
            elseif d ∈ "UL"
                mode = d
            elseif d == 'E'
                mode = ' '
            elseif d ∈ "ul"
                once = d
            else
                add(string(d == 'n' ? '\n' : d))
            end
            continue
        end
        add(c == '&' ? slice(s, m[1], m[2]) : string(c))
        i += 1
    end
    return String(take!(out))
end

"A line as `l` shows it, in pieces of at most `width` columns."
function sedlisting(s::String, width::Int)
    out = IOBuffer()
    col = 0
    for b ∈ codeunits(s)
        k = findfirst(==(b), b"\\\a\b\f\n\r\t\v")
        x = k ≢ nothing ? "\\" * "\\abfnrtv"[k] : 0x20 ≤ b < 0x7f ? string(Char(b)) : "\\" * string(b; base = 8, pad = 3)
        if width > 0 && col + length(x) > width - 1
            print(out, "\\\n")
            col = 0
        end
        print(out, x)
        col += length(x)
    end
    return String(take!(out)) * "\$\n"
end

@command "sed" attempt(C) do
    opts, args = takeoptions(C, "nErsuzb", "efl", Dict("quiet" => 'n', "silent" => 'n', "regexp-extended" => 'E', "expression" => 'e', "file" => 'f',
        "separate" => 's', "null-data" => 'z', "zero-terminated" => 'z', "unbuffered" => 'u', "line-length" => 'l', "in-place" => 'i', "sandbox" => '\1',
        "binary" => 'b'); optional = "i", optionallong = "i")
    crlf = textmode!(C, has(opts, 'b'))
    pieces = Tuple{String,Any}[]
    given = Dict('e' => copy(get(opts, 'e', String[])), 'f' => copy(get(opts, 'f', String[])))
    for c ∈ get(opts, '\0', String[])
        c ∈ ("e", "f") || continue
        x = popfirst!(given[c[1]])
        if c == "f"
            data = wholefile(C, x)
            data isa Int && throw(CommandError("couldn't open file $x: $(errortext(data))"))
            push!(pieces, (String(chomp(String(data))), x))
        else
            push!(pieces, (x, nothing))
        end
    end
    if isempty(pieces)
        isempty(args) && (write(C.err, "Usage: sed [OPTION]... {script-only-if-no-other-script} [input-file]...\n"); return 1)
        push!(pieces, (popfirst!(args), nothing))
    end
    script, silent = sedscript(pieces, has(opts, 'E') || has(opts, 'r'), has(opts, '\1'))
    silent |= has(opts, 'n')
    inplace = has(opts, 'i')
    inplace && isempty(args) && throw(CommandError("no input files", 4))
    wrap = wholenumber(value(opts, 'l', "70"), "line length"; least = 0)
    stop = has(opts, 'z') ? 0x00 : 0x0a
    ending = String([stop])
    sinks = Dict{String,Any}()                  # files of `w` and `W`: empty at the start
    for c ∈ script
        name = c.name ∈ "wW" ? c.text : c.name == 's' ? get(c.flags, 'w', "") : ""
        isempty(name) || haskey(sinks, name) && continue
        isempty(name) && continue
        io = name == "/dev/stdout" ? nothing : openoutput(inner(C), name, false)
        io isa Int && throw(CommandError("couldn't open file $name: $(errortext(io))", 4))
        sinks[name] = io
    end
    sources = Dict{String,Any}()                # files of `R`
    out = C
    hold = ""
    last = nothing                              # the last regular expression
    code = -1
    "Edit the lines of some files as one text; the result is false when all is over."
    function edit(files::Vector{String})
        queue = Tuple{String,Bool,String}[]     # read ahead, to know the last line
        index = 0
        R = nothing
        function pull()
            while true
                if R ≡ nothing
                    index += 1
                    index > length(files) && return false
                    name = files[index]
                    src = name == "-" && !inplace ? C.in : isdir(fullpath(C, name)) ? Int(Libc.EISDIR) : openinput(inner(C), name)
                    if src isa Int
                        complain(C, src == Libc.EISDIR ? "couldn't edit $name: not a regular file" : "can't read $name: $(errortext(src))")
                        status = 2
                        continue
                    end
                    R = Reader(name, src, src ≢ C.in; text = crlf & 1 ≠ 0)
                end
                s = nextline!(C, R, stop)
                s ≢ nothing && return (push!(queue, (s, R.partial, R.name)); true)
                R.owned && closereader!(R)
                R = nothing
            end
        end
        line = 0
        islast() = isempty(queue) && !pull()
        partial = false
        name = "-"
        function nextinput()
            isempty(queue) && !pull() && return nothing
            s, partial, name = popfirst!(queue)
            line += 1
            return s
        end
        find_(p, s, from) = (p ≡ :same ? (p = last) : (last = p); p ≡ nothing ? throw(CommandError("-e expression #1, char 0: no previous regular expression")) : find(p, s, from))
        test(a, s) = a isa Int ? line == a : a isa Tuple ? (a[2] == 0 ? line == a[1] : line ≥ a[1] && (line - a[1]) % a[2] == 0) :
                     a ≡ :last ? islast() : find_(a, s, 0) ≢ nothing
        foreach(c -> c.active[] = c.from ≡ 0 ? -1 : 0, script)
        function selected(c, s)
            c.from ≡ nothing && return !c.negate
            c.to ≡ nothing && return test(c.from, s) ≠ c.negate
            hit = false
            if c.active[] == 0
                if test(c.from, s)
                    hit = true
                    t = c.to
                    c.active[] = t isa Int ? (t > line ? t : 0) : t isa Tuple && t[1] == '+' ? (t[2] > 0 ? line + t[2] : 0) :
                                 t isa Tuple && t[1] == '~' ? (t[2] > 0 && line % t[2] ≠ 0 ? cld(line, t[2]) * t[2] : 0) : -1
                end
            else
                hit = true
                if c.active[] > 0
                    line ≥ c.active[] && (c.active[] = 0)
                    line > c.active[] > 0 && (hit = false)
                elseif test(c.to, s)
                    c.active[] = 0
                end
            end
            return hit ≠ c.negate
        end
        missing_ = false                        # the last line that came out had no newline at its end
        function emit(s, close = true)
            missing_ && put(out, ending)
            missing_ = !close
            put(out, s, close ? ending : "")
        end
        raw(s) = (missing_ && put(out, ending); missing_ = false; put(out, s))
        later = Any[]
        function flushlater()
            for t ∈ later
                t isa String ? raw(t) : emit(t[1])
            end
            empty!(later)
            has(opts, 'u') && flushwriter!(out.out)
        end
        function save(name, s)
            sinks[name] ≡ nothing ? emit(s) :
                (write(sinks[name], crlf & 2 ≠ 0 ? replace(s * ending, "\n" => "\r\n") : s * ending); flush(sinks[name]))
        end
        function execute(command)
            flushwriter!(out.out)
            sink = IOBuffer()
            sh = subshell(C.sh)
            sh.fds[2] = sink
            endstatus(runtree(sh, parseshell(command)))
            return String(take!(sink))
        end
        space = ""
        fresh = true                            # false: go on with what is in the pattern space
        over = false
        while !over
            if fresh
                s = nextinput()
                s ≡ nothing && break
                space = s
            end
            fresh = true
            show = !silent
            replaced = false
            pc = 1
            while pc ≤ length(script)
                c = script[pc]
                pc += 1
                if !selected(c, space)
                    c.name == '{' && (pc = c.target[])
                    continue
                end
                k = c.name
                if k == 's'
                    f = c.flags
                    n = get(f, 'n', 1)
                    all = haskey(f, 'g')
                    new = IOBuffer()
                    i = 0
                    seen = made = 0
                    stopped = -1
                    while true
                        m = find_(c.pattern, space, i)
                        m ≡ nothing && break
                        a, b = m[1], m[2]
                        print(new, slice(space, i, a))
                        if a == b && a == stopped            # an empty match right after another
                            a ≥ ncodeunits(space) && (i = a; break)
                        else
                            seen += 1
                            if seen ≥ n && (all || made == 0)
                                print(new, sedreplacement(c.text, space, m))
                                made += 1
                            else
                                print(new, slice(space, a, b))
                            end
                        end
                        stopped = b
                        i = b
                        if a == b
                            a ≥ ncodeunits(space) && break
                            w = GC.@preserve space charwidth(pointer(space), ncodeunits(space), a, false)
                            print(new, slice(space, a, a + w))
                            i = a + w
                        end
                        made > 0 && !all && break
                    end
                    if made > 0
                        print(new, slice(space, i, ncodeunits(space)))
                        space = String(take!(new))
                        replaced = true
                        haskey(f, 'e') && (space = String(chomp(execute(space))))
                        haskey(f, 'p') && emit(space)
                        haskey(f, 'w') && save(f['w'], space)
                    end
                elseif k == 'y'
                    space = String([get(c.flags, x, x) for x ∈ space])
                elseif k == 'p'
                    emit(space)
                elseif k == 'd'
                    show = false
                    break
                elseif k == 'D'
                    j = findfirst(Char(stop == 0x00 ? 0x0a : stop), space)
                    show = false
                    j ≡ nothing || (space = space[nextind(space, j):end]; fresh = false)
                    break
                elseif k == 'P'
                    emit(String(first(split(space, '\n'))))
                elseif k == 'h'
                    hold = space
                elseif k == 'H'
                    hold = hold * "\n" * space
                elseif k == 'g'
                    space = hold
                elseif k == 'G'
                    space = space * "\n" * hold
                elseif k == 'x'
                    space, hold = hold, space
                elseif k == 'n' || k == 'N'
                    if islast()                 # the end, after the usual output
                        over = true
                        break
                    end
                    k == 'n' && show && emit(space, !partial)
                    flushlater()
                    s = nextinput()
                    space = k == 'n' ? s : space * "\n" * s
                elseif k == 'a'
                    push!(later, c.text)
                elseif k == 'i'
                    raw(c.text)
                elseif k == 'c'
                    (c.to ≡ nothing || c.negate || c.active[] == 0) && raw(c.text)
                    show = false
                    break
                elseif k == '='
                    raw("$line\n")
                elseif k == 'F'
                    raw("$name\n")
                elseif k == 'z'
                    space = ""
                elseif k == 'q' || k == 'Q'
                    over = true
                    code = isempty(c.text) ? 0 : parse(Int, c.text)
                    k == 'Q' && (show = false)
                    break
                elseif k == 'b'
                    pc = c.target[]
                elseif k == 't' || k == 'T'
                    replaced == (k == 't') && (pc = c.target[])
                    replaced = false
                elseif k == 'r'
                    data = c.text == "/dev/stdin" ? readall(C.in) : (x = wholefile(C, c.text == "-" ? "./-" : c.text); x isa Int ? "" : String(x))
                    crlf & 1 ≠ 0 && (data = replace(data, "\r\n" => "\n"))
                    isempty(data) || push!(later, data)
                elseif k == 'R'
                    F = get!(sources, c.text) do
                        src = openinput(inner(C), c.text)
                        src isa Int ? nothing : Reader(c.text, src, src ≢ C.in; text = crlf & 1 ≠ 0)
                    end
                    t = F ≡ nothing ? nothing : nextline!(C, F, stop)
                    t ≡ nothing || push!(later, (t,))
                elseif k == 'w'
                    save(c.text, space)
                elseif k == 'W'
                    save(c.text, String(first(split(space, '\n'))))
                elseif k == 'e'
                    isempty(c.text) ? (space = String(chomp(execute(space)))) : raw(execute(c.text))
                elseif k == 'l'
                    raw(sedlisting(space, isempty(c.text) ? wrap : parse(Int, c.text)))
                end
            end
            show && emit(space, !partial)
            flushlater()
        end
        R ≡ nothing || (R.owned ? closereader!(R) : giveback!(R))
        return code < 0
    end
    status = 0
    try
        if !inplace && !has(opts, 's')
            edit(isempty(args) ? ["-"] : args)
        elseif !inplace
            foreach(f -> code < 0 && edit([f]), isempty(args) ? ["-"] : args)
        else
            for name ∈ args
                code < 0 || break
                path = fullpath(C, name)
                if !isfile(path)
                    complain(C, ispath(path) ? "couldn't edit $name: not a regular file" : "can't read $name: $(absence(path))")
                    status = max(status, ispath(path) ? 4 : 2)
                    continue
                end
                draft = joinpath(dirname(path), "sed" * randomletters(6))
                io = openoutput(inner(C), draft, false)
                io isa Int && throw(CommandError("couldn't open temporary file $draft: $(errortext(io))", 4))
                out = Invocation(C.name, C.args, C.in, Writer(draft, io; crlf = crlf & 2 ≠ 0), C.err, C.sh)
                try
                    edit([name])
                    flushwriter!(out.out)
                    close(io)
                    chmod(draft, Int(filemode(path)) & 0o7777)
                    suffix = value(opts, 'i')
                    if !isempty(suffix)
                        copy_ = '*' ∈ suffix ? replace(suffix, '*' => basename(path)) : basename(path) * suffix
                        '/' ∈ copy_ || (copy_ = joinpath(dirname(path), copy_))
                        Base.Filesystem.rename(path, fullpath(C, copy_))
                    end
                    Base.Filesystem.rename(draft, path)
                finally
                    isopen(io) && close(io)
                    ispath(draft) && rm(draft)
                    out = C
                end
            end
        end
    finally
        foreach(io -> io ≡ nothing || io ∈ (C.out.dst, C.err) || closestream(io), values(sinks))
        foreach(R -> R ≡ nothing || !R.owned || closereader!(R), values(sources))
    end
    code > 0 ? code : status
end

# ----------------------------------------------------------------------------
# find

@command "find" attempt(C) do
    args = copy(C.args)
    follow = 'P'
    while !isempty(args) && args[1] ∈ ("-L", "-H", "-P")
        follow = popfirst!(args)[2]
    end
    roots = String[]
    while !isempty(args) && args[1] ∉ ("(", ")", "!", ",") && !startswith(args[1], '-')
        push!(roots, popfirst!(args))
    end
    isempty(roots) && push!(roots, ".")
    least, most = 0, typemax(Int)
    deep = samedevice = acts = false
    pruned = quit = false
    status = 0
    now = time()
    batches = Function[]                        # what is left to do at the end
    sinks = Dict{String,Any}()
    i = 1
    peek() = i ≤ length(args) ? args[i] : ""
    function take(name)
        i ≤ length(args) || throw(CommandError("missing argument to `$name'"))
        i += 1
        return args[i-1]
    end
    "A number with `+` for more and `-` for less than that."
    function compared(name, text)
        m = Base.match(r"^([-+]?)(\d+)$", text)
        m ≡ nothing && throw(CommandError("invalid argument `$text' to `$name'"))
        k = parse(Int, m[2])
        return x -> m[1] == "+" ? x > k : m[1] == "-" ? x < k : x == k
    end
    function depthof(name)
        text = take(name)
        all(isdigit, text) && !isempty(text) || throw(CommandError("Expected a positive decimal integer argument to $name, but got ‘$(text)’"))
        return parse(Int, text)
    end
    glob(p, fold) = (p = fold ? lowercase(p) : p; s -> globmatches(p, fold ? lowercase(s) : s))
    reference(name) = (f = take(name); s = stat(fullpath(C, f)); ispath(s) ? s : throw(CommandError("‘$(f)’: $(absence(fullpath(C, f)))")))
    function output(name)                       # where `-fprint` and the like write
        file = take(name)
        return get!(sinks, file) do
            io = openoutput(inner(C), file, false)
            io isa Int ? throw(CommandError("‘$(file)’: $(errortext(io))")) : Writer(file, io)
        end
    end
    function execution(name)
        words = String[]
        while true
            i ≤ length(args) || throw(CommandError("missing argument to `$name'"))
            w = args[i]
            i += 1
            w == ";" && break
            if w == "+" && !isempty(words) && words[end] == "{}"
                pop!(words)
                found = Dict{String,Vector{String}}()   # the files for each folder to work in
                order = String[]
                push!(batches, function ()
                    for dir ∈ order
                        files = found[dir]
                        while !isempty(files)
                            n, size = 0, sum(length, words; init = 0)
                            while n < length(files) && (n == 0 || size + ncodeunits(files[n+1]) < 131072)
                                n += 1
                                size += ncodeunits(files[n]) + 1
                            end
                            perform([words; splice!(files, 1:n)], dir) == 0 || (status = 1)
                        end
                    end
                end)
                return function (path, s)
                    dir, file = name == "-execdir" ? (dirname(path), "./" * lastpart(path)) : ("", path)
                    haskey(found, dir) || push!(order, dir)
                    push!(get!(() -> String[], found, dir), file)
                    true
                end
            end
            push!(words, w)
        end
        isempty(words) && throw(CommandError("invalid argument `;' to `$name'"))
        return function (path, s)
            dir, file = name == "-execdir" ? (dirname(path), "./" * lastpart(path)) : ("", path)
            perform([replace(w, "{}" => file) for w ∈ words], dir) == 0
        end
    end
    function perform(words, dir)
        flushwriter!(C.out)
        if findcommand(words[1]) ≡ nothing && !occursin('/', words[1])
            complain(C, "‘$(words[1])’: No such file or directory")
            return 127
        end
        sh = subshell(C.sh)
        isempty(dir) || (sh.dir = fullpath(C, dir))
        return invoke(sh, words; functions = false)
    end
    print_(out, x) = (D = Invocation(C.name, C.args, C.in, out, C.err, C.sh); put(D, x))
    K = Clock(environment(C.sh))
    "`-printf`, for one root at a time."
    function formatted(name, text)
        items = Any[]
        for m ∈ eachmatch(r"\\(?:[abfnrtv0c\\]|[0-7]{3})|%([-+0 #]*\d*(?:\.\d+)?)([ACT](?:.)|[a-zA-Z%])|[^\\%]+|[\\%]"s, text)
            if m[2] ≡ nothing
                push!(items, startswith(m.match, '\\') && length(m.match) > 1 ? cescapes(String(m.match); octalzero = false)[1] : String(m.match))
            elseif m[2][1] ∈ "pfhPsymldugUGnikbtTcCaA%H" && (m[2][1] ∉ "aA")
                push!(items, (m[1], String(m[2])))
            else
                throw(CommandError("$name: %$(m[2]) is not supported"))
            end
        end
        return function (path, s)
            level = depth[]
            join(x isa String ? x : begin
                c = x[2][1]
                v = c == 'p' ? path : c == 'f' ? lastpart(path) : c == '%' ? "%" : c == 'H' ? root[] :
                    c == 'h' ? (d = dirname(rstrip(path, '/')); isempty(d) ? "." : String(d)) :
                    c == 'P' ? String(lstrip(chop(path; head = length(root[]), tail = 0), '/')) :
                    c == 's' ? string(filesize(s)) : c == 'y' ? string(kindletter(s)) : c == 'm' ? string(filemode(s) & 0o7777; base = 8) :
                    c == 'l' ? (islink(s) ? readlink(fullpath(C, path)) : "") : c == 'd' ? string(level) :
                    c == 'u' ? username(s.uid) : c == 'g' ? groupname(s.gid) : c == 'U' ? string(Int(s.uid)) : c == 'G' ? string(Int(s.gid)) :
                    c == 'n' ? string(Int(s.nlink)) : c == 'i' ? string(Int(s.inode)) : c == 'k' ? string(cld(Int(s.blocks), 2)) : c == 'b' ? string(Int(s.blocks)) :
                    timepart(K, c ∈ "tT" ? mtime(s) : ctime(s), length(x[2]) > 1 ? x[2][2] : ' ')
                w = something(tryparse(Int, filter(isdigit, String(first(split(x[1], '.'))))), 0)
                startswith(x[1], '-') ? rpad(v, w) : lpad(v, w)
            end for x ∈ items)
        end
    end
    depth, root = Ref(0), Ref("")
    function primary()
        a = take("expression")
        if a == "("
            e = alternatives()
            peek() == ")" || throw(CommandError("invalid expression; I was expecting to find a ')' somewhere but did not see one."))
            i += 1
            return e
        elseif a == ")"
            throw(CommandError("invalid expression; you have too many ')'"))
        elseif a ∈ ("!", "-not")
            e = primary()
            return (p, s) -> !e(p, s)
        elseif a ∈ ("-name", "-iname", "-path", "-wholename", "-ipath", "-iwholename")
            g = glob(take(a), startswith(a, "-i"))
            return endswith(a, "path") || endswith(a, "wholename") ? (p, s) -> g(p) : (p, s) -> g(lastpart(p))
        elseif a ∈ ("-regex", "-iregex")
            re = Pattern("^\\($(take(a))\\)\$"; icase = a == "-iregex")
            return (p, s) -> find(re, p, 0) ≢ nothing
        elseif a == "-type"
            kinds = split(take(a), ',')
            all(k -> k ∈ ("f", "d", "l", "p", "s", "b", "c"), kinds) || throw(CommandError("Unknown argument to -type: $(first(k for k ∈ kinds if k ∉ ("f", "d", "l", "p", "s", "b", "c")))"))
            return (p, s) -> string(kindletter(s)) ∈ kinds
        elseif a ∈ ("-maxdepth", "-mindepth")
            a == "-maxdepth" ? (most = depthof(a)) : (least = depthof(a))
            return (p, s) -> true
        elseif a ∈ ("-depth", "-d")
            deep = true
            return (p, s) -> true
        elseif a ∈ ("-xdev", "-mount")
            samedevice = true
            return (p, s) -> true
        elseif a == "-true" || a == "-false"
            return (p, s) -> a == "-true"
        elseif a == "-empty"
            return (p, s) -> isdir(s) ? isempty(readdir(fullpath(C, p))) : isfile(s) && filesize(s) == 0
        elseif a == "-size"
            text = take(a)
            m = Base.match(r"^([-+]?\d+)([bcwkMG]?)$", text)
            m ≡ nothing && throw(CommandError("Invalid argument `$text' to -size"))
            unit = Dict("" => 512, "b" => 512, "c" => 1, "w" => 2, "k" => 1024, "M" => 1024^2, "G" => 1024^3)[m[2]]
            f = compared(a, m[1])
            return (p, s) -> f(cld(filesize(s), unit))
        elseif a ∈ ("-mtime", "-mmin", "-ctime", "-cmin")
            f = compared(a, take(a))
            unit = endswith(a, "time") ? 86400 : 60
            t = a[2] == 'm' ? mtime : ctime
            return endswith(a, "time") ? (p, s) -> f(fld(now - t(s), unit)) : (p, s) -> f(startswith(args[i-1], r"[-+]") ? (now - t(s)) / unit : cld(now - t(s), unit))
        elseif a ∈ ("-newer", "-cnewer")
            t = mtime(reference(a))
            return a == "-newer" ? (p, s) -> mtime(s) > t : (p, s) -> ctime(s) > t
        elseif a == "-newermt"
            t = joined(parsedate(K, take(a), parted(now); dir = get(environment(C.sh), "TZDIR", "")))
            return (p, s) -> mtime(s) > t
        elseif a == "-samefile"
            r = reference(a)
            return (p, s) -> sameentry(s, r)
        elseif a ∈ ("-links", "-inum", "-uid", "-gid")
            f = compared(a, take(a))
            field = Dict("-links" => :nlink, "-inum" => :inode, "-uid" => :uid, "-gid" => :gid)[a]
            return (p, s) -> f(Int(getproperty(s, field)))
        elseif a ∈ ("-user", "-group")
            name = take(a)
            id = something(idnumber(a == "-user" ? "/etc/passwd" : "/etc/group", name), tryparse(Int, name), missing)
            id ≡ missing && throw(CommandError("‘$(name)’ is not the name of a known $(a[2:end])"))
            return a == "-user" ? (p, s) -> s.uid == id : (p, s) -> s.gid == id
        elseif a == "-perm"
            text = take(a)
            kind = text[1] ∈ "-/" ? text[1] : ' '
            m = try changedmode(kind == ' ' ? text : text[2:end], 0, false, 0) catch; throw(CommandError("invalid mode ‘$(text)’")) end
            return (p, s) -> (x = filemode(s) & 0o7777; kind == '-' ? x & m == m : kind == '/' ? m == 0 || x & m ≠ 0 : x == m)
        elseif a ∈ ("-readable", "-writable", "-executable")
            return (p, s) -> permits(stat(fullpath(C, p)), a == "-readable" ? 4 : a == "-writable" ? 2 : 1)
        elseif a == "-prune"
            return (p, s) -> (pruned = true)
        end
        # the rest does something, so that the names are not printed as well
        a ∈ ("-print", "-print0", "-printf", "-fprint", "-fprint0", "-fprintf", "-ls", "-delete", "-quit", "-exec", "-execdir") ||
            throw(CommandError(startswith(a, '-') ? "unknown predicate `$a'" : "paths must precede expression: `$a'"))
        acts = true
        if a == "-delete"
            deep = true
            return function (p, s)
                try
                    p == "." || rm(fullpath(C, p))
                    return true
                catch e
                    istrouble(e) || rethrow()
                    complain(C, "cannot delete ‘$(p)’: $(failuretext(e))")
                    status = 1
                    return false
                end
            end
        elseif a == "-quit"
            return (p, s) -> (quit = true)
        elseif startswith(a, "-exec")
            return execution(a)
        end
        out = startswith(a, "-f") ? output(a) : C.out
        endswith(a, "printf") && (f = formatted(a, take(a)); return (p, s) -> (print_(out, f(p, s)); true))
        a == "-ls" && return function (p, s)
            when = formattime(K, now - mtime(s) > 15552000 ? "%b %e  %Y" : "%b %e %H:%M", floor(Int, mtime(s)), false)
            print_(out, join((lpad(string(Int(s.inode)), 9), lpad(string(cld(Int(s.blocks), 2)), 6), modetext(s), lpad(string(Int(s.nlink)), 3), rpad(username(s.uid), 8),
                rpad(groupname(s.gid), 8), lpad(string(filesize(s)), 8), when, p * (islink(s) ? " -> " * readlink(fullpath(C, p)) : "")), ' ') * "\n")
            true
        end
        return (p, s) -> (print_(out, p * (endswith(a, '0') ? "\0" : "\n")); true)
    end
    function sequence()
        e = primary()
        while i ≤ length(args) && peek() ∉ (")", "-o", "-or", ",")
            peek() ∈ ("-a", "-and") && (i += 1)
            f, g = e, primary()
            e = (p, s) -> f(p, s) && g(p, s)
        end
        return e
    end
    function either()
        e = sequence()
        while peek() ∈ ("-o", "-or")
            i += 1
            f, g = e, sequence()
            e = (p, s) -> f(p, s) || g(p, s)
        end
        return e
    end
    function alternatives()
        e = either()
        while peek() == ","
            i += 1
            f, g = e, either()
            e = (p, s) -> (f(p, s); g(p, s))
        end
        return e
    end
    expression = isempty(args) ? (p, s) -> true : alternatives()
    i > length(args) || throw(CommandError("invalid expression; you have too many ')'"))
    chosen = acts ? expression : (p, s) -> expression(p, s) && (putline(C, p); true)
    function visit(path, level, device)
        quit && return
        full = fullpath(C, path)
        s = follow == 'L' || (follow == 'H' && level == 0) ? stat(full) : lstat(full)
        ispath(s) || (s = lstat(full))
        level == 0 && (device = s.device)
        pruned = false
        look() = level ≥ least && (depth[] = level; chosen(path, s))
        deep || look()
        if isdir(s) && level < most && !(pruned && !deep) && !quit && !(samedevice && s.device ≠ device)
            names = try
                readdir(full; sort = false)
            catch e
                istrouble(e) || rethrow()
                complain(C, "‘$(path)’: $(failuretext(e))")
                status = 1
                String[]
            end
            foreach(n -> visit(within(path, n), level + 1, device), names)
        end
        deep && !quit && look()
    end
    for r ∈ roots
        root[] = r
        s = lstat(fullpath(C, r))
        ispath(s) ? visit(r, 0, s.device) : (complain(C, "‘$(r)’: $(absence(fullpath(C, r)))"); status = 1)
    end
    foreach(f -> f(), batches)
    foreach(w -> (flushwriter!(w); w.dst ∈ (C.out.dst, C.err) || closestream(w.dst)), values(sinks))
    status
end
kindletter(s) = isfile(s) ? 'f' : isdir(s) ? 'd' : islink(s) ? 'l' : isfifo(s) ? 'p' : issocket(s) ? 's' : isblockdev(s) ? 'b' : 'c'
"One of the parts of a time that `-printf` can show."
function timepart(K::Clock, t::Float64, c::Char)
    whole = floor(Int, t)
    fraction = lpad(string(round(Int, (t - whole) * 1e9)), 9, '0') * "0"
    c == '@' && return "$whole.$fraction"
    c == ' ' && return formattime(K, "%a %b %e %H:%M:%S.$fraction %Y", whole, false)
    c == '+' && return formattime(K, "%Y-%m-%d+%H:%M:%S.$fraction", whole, false)
    return formattime(K, c == 'S' ? "%S.$fraction" : c == 'T' ? "%H:%M:%S.$fraction" : "%$c", whole, false)
end

# ----------------------------------------------------------------------------
# xargs

@command "xargs" attempt(C) do
    # with `-P` the commands still run one after the other, which is one of the orders there can be
    opts, words = takeoptions(C, "0rtx", "aEdILnPs", Dict("null" => '0', "arg-file" => 'a', "delimiter" => 'd', "eof" => 'e', "replace" => 'i',
        "max-lines" => 'l', "max-args" => 'n', "max-procs" => 'P', "no-run-if-empty" => 'r', "max-chars" => 's', "verbose" => 't', "exit" => 'x');
        optional = "eil", optionallong = "eil", first = true)
    function number(c, least = 1)
        given = value(opts, c)
        n = tryparse(Int, given)
        n ≡ nothing && throw(CommandError("invalid number \"$given\" for -$c option"))
        n < least && throw(CommandError("value $given for -$c option should be >= $least"))
        return n
    end
    has(opts, 'P') && number('P', 0)
    size = has(opts, 's') ? number('s') : 131072
    mode = lastgiven(opts, "ILnil")             # the last of these counts
    longname(c) = c ∈ "Ii" ? "--replace/-I/-i" : c ∈ "Ll" ? "--max-lines/-L/-l" : "--max-args"
    for c ∈ unique(x[1] for x ∈ get(opts, '\0', String[]))
        c ∈ "ILnil" && longname(c) ≠ longname(mode) &&
            complain(C, "warning: options $(longname(c)) and $(longname(mode)) are mutually exclusive, ignoring previous $(longname(c)) value")
    end
    mark = mode == 'I' ? value(opts, 'I') : mode == 'i' ? value(opts, 'i') |> x -> isempty(x) ? "{}" : x : ""
    lines = mode == 'L' ? number('L') : mode == 'l' ? (isempty(value(opts, 'l')) ? 1 : number('l')) : 0
    most = mode == 'n' ? number('n') : typemax(Int)
    isempty(words) && (words = ["echo"])
    data = has(opts, 'a') ? wholefile(C, value(opts, 'a')) : Vector{UInt8}(readall(C.in))
    data isa Int && throw(CommandError("Cannot open input file '$(value(opts, 'a'))': $(errortext(data))"))
    text = String(data)
    flushwriter!(C.out)
    eof_ = value(opts, 'E', value(opts, 'e'))
    trouble = ""
    groups = Vector{String}[]                   # the arguments, by lines of the input
    if has(opts, '0') || has(opts, 'd')
        d = lastgiven(opts, "0d") == '0' ? "\0" : cescapes(value(opts, 'd'); octalzero = false)[1]
        length(d) == 1 || throw(CommandError("Invalid input delimiter specification $(value(opts, 'd')): the delimiter must be either a single character or an escape sequence starting with \\."))
        items = String.(split(text, d))
        isempty(items[end]) && pop!(items)
        append!(groups, [[x] for x ∈ items])
    else
        groups, trouble = quotedlines(text, !isempty(mark), eof_)
    end
    sub = subshell(C.sh)
    has(opts, 'a') || (sub.fds[1] = NullIO())
    status = 0
    function run_(command)
        sum(ncodeunits, command) + length(command) > size && throw(CommandError(isempty(mark) ? "argument line too long" : "command too long"))
        if has(opts, 't')
            write(C.err, join((Base.match(r"^[\w@%+=:,./-]+$", x) ≡ nothing ? singlequoted(x) : x for x ∈ command), ' '), "\n")
            flush(C.err)
        end
        if findcommand(command[1]) ≡ nothing && !occursin('/', command[1])
            throw(CommandError("$(command[1]): No such file or directory", 127))
        end
        s = invoke(sub, command; functions = false)
        s == 255 && throw(CommandError("$(command[1]): exited with status 255; aborting", 124))
        s > 128 && haskey(DEATHS, s - 128) && throw(CommandError("$(command[1]): terminated by signal $(s - 128)", 125))
        s ∈ (126, 127) && throw(CommandError("", s))
        s == 0 || (status = 123)
    end
    if !isempty(mark)
        for x ∈ groups
            run_([replace(w, mark => x[1]) for w ∈ words])
        end
    else
        batch, taken = String[], 0
        length_(x) = sum(ncodeunits, x; init = 0) + length(x)
        used = length_(words)
        go() = (run_([words; batch]); empty!(batch); taken = 0; used = length_(words))
        # with `-L`, or `-x` and `-n`, a list that does not fit is an error rather than cut in two
        whole = lines > 0 || (has(opts, 'x') && has(opts, 'n'))
        for group ∈ groups
            for x ∈ group
                if !isempty(batch) && (length(batch) ≥ most || used + ncodeunits(x) + 1 > size)
                    whole && length(batch) < most && throw(CommandError("argument list too long"))
                    go()
                end
                push!(batch, x)
                used += ncodeunits(x) + 1
            end
            taken += 1
            lines > 0 && taken == lines && go()
        end
        isempty(batch) && (!isempty(groups) || has(opts, 'r') || !isempty(trouble)) || go()
    end
    isempty(trouble) || throw(CommandError(trouble))
    status
end

"""
The words of a text by lines, with quotes and backslashes as `xargs` treats them; a line that ends
in a blank goes on. With `whole`, each line is one word. Also returns what is wrong with the text.
"""
function quotedlines(text::String, whole::Bool, stop::String)
    groups, line = Vector{String}[], String[]
    word, open = IOBuffer(), false
    quoting = '\0'
    escaped = false
    before = '\n'
    trouble = ""
    function endword()
        open && push!(line, String(take!(word)))
        open = false
        return !isempty(stop) && !isempty(line) && line[end] == stop && !whole
    end
    for c ∈ text
        if escaped
            print(word, c)
            open, escaped = true, false
        elseif quoting ≠ '\0'
            if c == '\n'
                trouble = "unmatched $(quoting == '"' ? "double" : "single") quote; by default quotes are special to xargs unless you use the -0 option"
                open = false
                break
            end
            c == quoting ? (quoting = '\0') : print(word, c)
        elseif c == '\\'
            escaped = true
        elseif c == '\'' || c == '"'
            quoting, open = c, true
        elseif c == '\n'
            endword() && (pop!(line); stop = "\0"; break)
            isempty(line) || before ∈ (' ', '\t') && !whole || (push!(groups, line); line = String[])
        elseif isspace(c) && !(whole && open)
            endword() && (pop!(line); stop = "\0"; break)
        else
            print(word, c)
            open = true
        end
        before = c
    end
    if stop ≠ "\0" && isempty(trouble)
        quoting == '\0' || (trouble = "unmatched $(quoting == '"' ? "double" : "single") quote; by default quotes are special to xargs unless you use the -0 option"; open = false)
        endword() && pop!(line)
    end
    isempty(line) || push!(groups, line)
    return groups, trouble
end
