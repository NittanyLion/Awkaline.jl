# Translations: message catalogs in the format of GNU gettext ( `.mo` files ).

mutable struct Catalogs
    const dirs::Dict{String,String}
    const loaded::Dict{String,Any}
end
Catalogs() = Catalogs(Dict{String,String}(), Dict{String,Any}())

const LOCALEDIR = "/usr/share/locale"
const CATEGORIES = ("LC_ALL", "LC_COLLATE", "LC_CTYPE", "LC_MESSAGES", "LC_MONETARY", "LC_NUMERIC", "LC_TIME")

catalogs(I::Interp) = (I.catalogs ≡ nothing && (I.catalogs = Catalogs()); I.catalogs::Catalogs)
textdomain(I::Interp{N}) where {N} = I.opts.traditional ? "messages" : tostr(I, I.special[S_TEXTDOMAIN].val)

"The messages of one catalog file, and the rule for plural forms."
function readcatalog(path::String)
    data = try read(path) catch; return nothing end
    length(data) ≥ 28 || return nothing
    magic = reinterpret(UInt32, data[1:4])[1]
    swap = magic == 0xde120495
    magic == 0x950412de || swap || return nothing
    word(i) = (x = reinterpret(UInt32, data[i+1:i+4])[1]; Int(swap ? bswap(x) : x))
    count, original, translated = word(8), word(12), word(16)
    out = Dict{String,String}()
    try
        for k ∈ 0:count-1
            n, at = word(original + 8k), word(original + 8k + 4)
            m, to = word(translated + 8k), word(translated + 8k + 4)
            key = String(data[at+1:at+n])
            out[String(first(split(key, '\0')))] = String(data[to+1:to+m])
        end
    catch e
        e isa BoundsError || rethrow()
        return nothing
    end
    return out
end

"The languages asked for in the environment."
function languages(env, category::String)
    value(name) = get(env, name, "")
    loc = localename(env, category)
    (isempty(loc) || loc == "C" || loc == "POSIX" || startswith(loc, "C.")) && return String[]
    list = isempty(value("LANGUAGE")) ? [loc] : String.(split(value("LANGUAGE"), ':'; keepempty = false))
    out = String[]
    for name ∈ list
        for x ∈ (name, first(split(name, '@')), first(split(name, '.')), first(split(name, r"[._@]")))
            x ∈ out || push!(out, String(x))
        end
    end
    return out
end

function findcatalog(I::Interp, domain::String, category::String)
    C = catalogs(I)
    dir = get(C.dirs, domain, LOCALEDIR)
    for lang ∈ languages(I.world.env, category)
        path = joinpath(dir, lang, category, domain * ".mo")
        file = get!(() -> readcatalog(path), C.loaded, path)
        file ≡ nothing || return file
    end
    return nothing
end

"The translation of a message."
function translate(I::Interp, s::String, domain::String = textdomain(I), category::String = "LC_MESSAGES")
    isempty(s) && return s
    file = findcatalog(I, domain, category)
    file ≡ nothing && return s
    t = get(file, s, "")
    return isempty(t) ? s : String(first(split(t, '\0')))
end

"The translation of a message whose form depends on a number."
function translateplural(I::Interp, one::String, many::String, k::Int, domain::String, category::String)
    file = findcatalog(I, domain, category)
    t = file ≡ nothing ? "" : get(file, one, "")
    isempty(t) && return k == 1 ? one : many
    forms = split(t, '\0')
    header = get(file, "", "")
    m = Base.match(r"plural=([^;\n]*)", header)
    j = m ≡ nothing ? Int(k ≠ 1) : pluralform(String(m.captures[1]), k)
    return String(forms[clamp(j + 1, 1, length(forms))])
end

"Evaluate the C expression for the plural form."
function pluralform(text::String, n::Int)
    tokens = [String(m.match) for m ∈ eachmatch(r"\d+|n|&&|\|\||[=!<>]=|[-+*/%<>?:()!]", text)]
    i = 1
    next() = i ≤ length(tokens) ? tokens[i] : ""
    take() = (i += 1; tokens[i-1])
    levels = (("||",), ("&&",), ("==", "!="), ("<", ">", "<=", ">="), ("+", "-"), ("*", "/", "%"))
    function primary()
        t = isempty(next()) ? "0" : take()
        t == "!" && return Int(primary() == 0)
        if t == "("
            x = conditional()
            next() == ")" && take()
            return x
        end
        return t == "n" ? n : something(tryparse(Int, t), 0)
    end
    function binary(level)
        level > length(levels) && return primary()
        x = binary(level + 1)
        while next() ∈ levels[level]
            t = take()
            y = binary(level + 1)
            x = t == "||" ? Int(x ≠ 0 || y ≠ 0) : t == "&&" ? Int(x ≠ 0 && y ≠ 0) : t == "==" ? Int(x == y) :
                t == "!=" ? Int(x ≠ y) : t == "<" ? Int(x < y) : t == ">" ? Int(x > y) : t == "<=" ? Int(x ≤ y) :
                t == ">=" ? Int(x ≥ y) : t == "+" ? x + y : t == "-" ? x - y : t == "*" ? x * y :
                y == 0 ? 0 : t == "/" ? x ÷ y : x % y
        end
        return x
    end
    function conditional()
        x = binary(1)
        next() == "?" || return x
        take()
        a = conditional()
        next() == ":" && take()
        b = conditional()
        return x ≠ 0 ? a : b
    end
    return conditional()
end

function dogettext(I::Interp{N}, o::Op{N}) where {N}
    args = o.args
    n = length(args)
    name = BUILTINNAMES[o.i]
    vals = [ev(I, x) for x ∈ args]
    text(k) = tostr(I, vals[k])
    function category(k)
        n ≥ k || return "LC_MESSAGES"
        c = text(k)
        c ∈ CATEGORIES || fatal(I, "dcgettext: `$c' is not a valid locale category")
        return c
    end
    if name == "dcgettext"
        c = category(3)
        return string_(N, translate(I, text(1), n ≥ 2 ? text(2) : textdomain(I), c))
    elseif name == "dcngettext"
        argcheck(I, name, n, 3, 5)
        c = category(5)
        k = Float64(tonum(I, vals[3]))
        k = isfinite(k) ? unsafe_trunc(Int, k) : 0
        return string_(N, translateplural(I, text(1), text(2), k, n ≥ 4 ? text(4) : textdomain(I), c))
    end
    domain = n == 2 ? text(2) : textdomain(I)
    dir = text(1)
    isempty(domain) && return string_(N, "")
    C = catalogs(I)
    isempty(dir) || (C.dirs[domain] = dir)
    return string_(N, get(C.dirs, domain, LOCALEDIR))
end
