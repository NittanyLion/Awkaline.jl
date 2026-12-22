# From program text to tokens.

mutable struct Parser
    prog::Program
    opts::Options
    diag::Any                   # called as diag(kind, sourcename, line, message)
    reader::Any                 # finds and reads files for `@include`
    src::Int
    text::Vector{UInt8}
    pos::Int                    # next byte
    line::Int
    # current token
    tok::Symbol
    val::String
    tokpos::Int
    tokline::Int
    lastpos::Int                # of the token before
    added::Bool                 # a newline has been added at the end of the text
    note::Union{Nothing,Note}   # the comment in a newline token, or in the lines after `&&`, `||`, `?`, `:`
    trailing::Union{Nothing,Note}       # the comment after the `}` of the last statement
    # context
    ns::String                  # current namespace
    params::Vector{String}
    infunc::Bool
    funcname::String
    rulekind::Symbol
    loops::Int
    switches::Int
    ternaries::Int
    depth::Int                  # parentheses inside a print statement
    inprint::Bool
    plainname::Bool             # the next word is a name even if it is a built-in function
    aftersub::Bool
    errors::Int
    seen::Set{String}
    calls::Vector{Tuple{String,Int,Int}}
    vars::Dict{String,Tuple{Int,Int}}
    included::Dict{String,Symbol}           # files read so far, as `:include` or `:file`
    library::Dict{String,String}            # functions of loaded libraries, with the library
    includes::Vector{Tuple{String,Int}}     # where the current file was included, outermost first
    warned::Set{Symbol}
    warnings::Vector{Tuple{Symbol,String}}
end

Parser(prog::Program, opts::Options, diag, reader, warned::Set{Symbol} = Set{Symbol}()) =
    Parser(prog, opts, diag, reader, 0, UInt8[], 1, 1, :none, "", 1, 1, 1, false, nothing, nothing, "awk", String[], false,
           "", :main, 0, 0, 0, 0,
           false, false, false, 0, Set{String}(), Tuple{String,Int,Int}[], Dict{String,Tuple{Int,Int}}(),
           Dict{String,Symbol}(), Dict{String,String}(), Tuple{String,Int}[], warned, Tuple{Symbol,String}[])

srcname(P::Parser) = P.src == 0 ? "" : P.prog.sources[P.src].name
byteat(P::Parser, i::Int) = 1 ≤ i ≤ length(P.text) ? @inbounds(P.text[i]) : 0x00

"Before an error in an included file: how it came to be read."
function includedfrom(P::Parser)
    for k ∈ length(P.includes):-1:1
        name, line = P.includes[k]
        isempty(name) && continue
        P.diag(:plain, "", 0, string(k == length(P.includes) ? "In file included from " : "                 from ",
                                     name, ":", line, k == 1 ? ":" : ","))
    end
end

"Report an error that does not keep the rest of the program from being checked."
function seterror!(P::Parser, line::Int, msg::String)
    P.errors += 1
    includedfrom(P)
    P.diag(:error, srcname(P), line, msg)
end

"""
Report a syntax error with the line that it is in, and give up. At the end of the text
the last token before it is shown.
"""
function syntaxerror(P::Parser, msg::String = "syntax error"; pos::Int = P.tokpos, line::Int = P.tokline)
    includedfrom(P)
    n = length(P.text)
    atend = P.tok == :eof
    infile = !isempty(srcname(P))
    generic = msg == "syntax error"
    if atend
        pos = P.lastpos
        line = max(1, count(==(0x0a), P.text))
        if infile && !P.added                   # what is shown then is the start of the file
            pos = 1
            if n > 0 && P.text[1] == 0x0a
                stop = something(findnext(==(0x0a), P.text, 2), n + 1)
                P.diag(:plain, srcname(P), line, stop == 2 ? "\n" : String(P.text[2:stop-1]))
                P.diag(:plain, srcname(P), line, "^ unexpected newline or end of string")
                throw(AwkSyntaxError(1))
            end
        end
    elseif P.tok == :newline
        line += 1
        if infile && P.added && P.pos > n       # the file does not end in a newline
            atend = true
            pos = P.lastpos
        end
    end
    newline = pos > n || P.text[pos] == 0x0a
    from = min(pos, n)
    newline && from ≥ 1 && pos ≤ n && (from -= 1)
    while from ≥ 1 && P.text[from] ≠ 0x0a
        from -= 1
    end
    from += 1
    if newline && !(atend && infile)
        msg = "unexpected newline or end of string"
    elseif atend && generic
        msg = "source files / command-line arguments must contain complete functions or rules"
        newline && (from = pos)
        P.diag(:plain, srcname(P), line, "(END OF FILE)")
        @goto caret
    end
    to = from
    while to ≤ n && P.text[to] ≠ 0x0a
        to += 1
    end
    P.diag(:plain, srcname(P), line, String(P.text[from:to-1]))
    @label caret
    lead = String(UInt8[i ≤ n && P.text[i] == 0x09 ? 0x09 : 0x20 for i ∈ from:pos-1])
    P.diag(:plain, srcname(P), line, lead * "^ " * msg)
    throw(AwkSyntaxError(1))
end

fatal!(P::Parser, line::Int, msg::String) = (P.diag(:fatal, srcname(P), line, msg); throw(AwkSyntaxError(2)))

"Pass on warnings; most of those about an escape sequence are given once only."
function flushwarnings!(P::Parser, line::Int)
    for (key, msg) ∈ P.warnings
        if key ≠ :lint && key ≠ :always
            key ∈ P.warned && continue
            push!(P.warned, key)
        end
        startswith(String(key), "lint") ? lint(P, line, msg) : P.diag(:warning, srcname(P), line, msg)
    end
    empty!(P.warnings)
end

"A warning about a dubious construction, for the options `--lint` and `--lint-old`."
@noinline function lint(P::Parser, line::Int, msg::String)
    P.opts.lintfatal && fatal!(P, line, msg)
    P.diag(:warning, srcname(P), line, msg)
    return
end
function lintonce(P::Parser, key::Symbol, line::Int, msg::String)
    key ∈ P.warned && return
    push!(P.warned, key)
    lint(P, line, msg)
end

"Warn about a word that some awks do not know, the first time that it occurs."
function lintword!(P::Parser, word::String)
    o = P.opts
    (o.lint || o.lintold) || return
    key = Symbol("word ", word)
    key ∈ P.warned && return
    push!(P.warned, key)
    o.lintext && (word ∈ EXTENSIONS || word ∈ DIRECTIVES) && lint(P, P.line, "`$word' is a gawk extension")
    o.lint && word == "func" && lint(P, P.line, "POSIX does not allow `func'")
    o.lintold && word ∈ NEWWORDS && lint(P, P.line, "`$word' is not supported in old awk")
    return
end

"The same for the operators `**`, `**=`, `^` and `^=`."
function lintoperator!(P::Parser, op::String)
    o = P.opts
    (o.lint || o.lintold) || return
    key = Symbol("operator ", op)
    key ∈ P.warned && return
    push!(P.warned, key)
    o.lint && op[1] == '*' && lint(P, P.line, "POSIX does not allow operator `$op'")
    o.lintold && lint(P, P.line, "operator `$op' is not supported in old awk")
    return
end

"Skip blanks and continued lines."
function skipblanks!(P::Parser)
    while true
        b = byteat(P, P.pos)
        if b == 0x20 || b == 0x09 || b == 0x0d
            P.pos += 1
        elseif b == UInt8('\\')
            k = P.pos + 1
            byteat(P, k) == 0x0d && (k += 1)
            if byteat(P, k) == 0x0a
                P.pos = k + 1
                P.line += 1
            else
                k > length(P.text) && return
                P.tokpos = P.pos; P.tokline = P.line; P.tok = :error
                syntaxerror(P, "backslash not last character on line")
            end
        else
            return
        end
    end
end

"Skip blanks, comments and newlines, where a statement goes on for certain."
function skipnewlines!(P::Parser)
    while true
        skipblanks!(P)
        b = byteat(P, P.pos)
        if b == 0x0a
            P.pos += 1
            P.line += 1
        elseif b == UInt8('#')
            readcomment!(P, false)
        else
            return
        end
    end
end

"""
Move to the end of the line, or to that of the last comment when more of them follow one
that is on a line of its own. They are kept in `P.note` for a listing.
"""
function readcomment!(P::Parser, own::Bool)
    n = length(P.text)
    text = UInt8[]
    keep = P.prog.remarks.keep
    while true
        from = P.pos
        while P.pos ≤ n && P.text[P.pos] ≠ 0x0a
            P.pos += 1
        end
        keep || return
        append!(text, Iterators.filter(≠(0x0d), @view P.text[from:P.pos-1]))
        P.pos < n || !P.added || isempty(srcname(P)) ? push!(text, 0x0a) : nothing      # as in the file
        own || break
        i = P.pos + 1
        lines = 1
        while i ≤ n && (P.text[i] == 0x20 || 0x09 ≤ P.text[i] ≤ 0x0d)
            P.text[i] == 0x0a && (lines += 1)
            i += 1
        end
        i ≤ n && P.text[i] == UInt8('#') || break
        append!(text, Iterators.repeated(0x0a, lines - 1))
        P.pos = i
        P.line += lines
    end
    P.note = Note(String(text), own, nothing)
    return
end

@inline settok!(P::Parser, tok::Symbol, len::Int, val::String = "") = (P.pos += len; P.val = val; P.tok = tok)

"Control characters cannot be part of a program."
function badcharacter(P::Parser, b::UInt8)
    (b < 0x20 && !(0x07 ≤ b ≤ 0x0d)) || b == 0x7f || return
    fatal!(P, P.line, "error: invalid character '\\$(string(b; base = 8, pad = 3))' in source code")
end

"Read the next token into `P.tok` and `P.val`."
function advance!(P::Parser)
    P.tok == :eof || (P.lastpos = P.tokpos)
    P.note = nothing
    newline = P.tok == :newline || P.tok == :none || (P.tok == :rbracket && !P.aftersub)      # the last one as in gawk
    skipblanks!(P)
    P.tokpos = P.pos
    P.tokline = P.line
    P.val = ""
    if P.pos > length(P.text)
        return P.tok = :eof
    end
    b = P.text[P.pos]
    c = byteat(P, P.pos + 1)
    ext = !P.opts.traditional
    if isnamestart(b)
        return lexname!(P)
    elseif isdigitbyte(b) || (b == UInt8('.') && isdigitbyte(c))
        return lexnumber!(P)
    elseif b == 0x0a
        P.added && P.opts.lint && lintending(P)
        P.pos += 1
        P.line += 1
        return P.tok = :newline
    elseif b == UInt8('#')
        readcomment!(P, newline)
        P.added && P.opts.lint && lintending(P)
        P.pos += 1
        P.line += 1
        return P.tok = :newline
    elseif b == UInt8('"')
        return lexstring!(P, :str)
    elseif b == UInt8('{')
        return settok!(P, :lbrace, 1)
    elseif b == UInt8('}')
        return settok!(P, :rbrace, 1)
    elseif b == UInt8('(')
        return settok!(P, :lparen, 1)
    elseif b == UInt8(')')
        return settok!(P, :rparen, 1)
    elseif b == UInt8('[')
        return settok!(P, :lbracket, 1)
    elseif b == UInt8(']')
        P.aftersub = c == UInt8('[')
        P.aftersub && P.opts.lintext && lint(P, P.line, "multidimensional arrays are a gawk extension")
        return settok!(P, :rbracket, 1)
    elseif b == UInt8(';')
        return settok!(P, :semi, 1)
    elseif b == UInt8(',')
        return settok!(P, :comma, 1)
    elseif b == UInt8('$')
        return settok!(P, :dollar, 1)
    elseif b == UInt8('?')
        settok!(P, :question, 1)
        P.ternaries += 1
        P.opts.posix || skipnewlines!(P)
        return P.tok
    elseif b == UInt8(':')
        settok!(P, :colon, 1)
        P.ternaries > 0 && !P.opts.posix && skipnewlines!(P)
        return P.tok
    elseif b == UInt8('@')
        return settok!(P, :at, 1)
    elseif b == UInt8('+')
        c == UInt8('+') && return settok!(P, :incr, 2)
        c == UInt8('=') && return settok!(P, :opassign, 2, "+")
        return settok!(P, :plus, 1)
    elseif b == UInt8('-')
        c == UInt8('-') && return settok!(P, :decr, 2)
        c == UInt8('=') && return settok!(P, :opassign, 2, "-")
        return settok!(P, :minus, 1)
    elseif b == UInt8('*')
        if c == UInt8('*') && !P.opts.posix
            long = byteat(P, P.pos + 2) == UInt8('=')
            lintoperator!(P, long ? "**=" : "**")
            return long ? settok!(P, :opassign, 3, "^") : settok!(P, :caret, 2, "**")
        end
        c == UInt8('=') && return settok!(P, :opassign, 2, "*")
        return settok!(P, :star, 1)
    elseif b == UInt8('/')
        c == UInt8('=') && return settok!(P, :diveq, 2, "/")
        return settok!(P, :slash, 1)
    elseif b == UInt8('%')
        c == UInt8('=') && return settok!(P, :opassign, 2, "%")
        return settok!(P, :percent, 1)
    elseif b == UInt8('^')
        P.opts.lintold && lintoperator!(P, c == UInt8('=') ? "^=" : "^")
        c == UInt8('=') && return settok!(P, :opassign, 2, "^")
        return settok!(P, :caret, 1, "^")
    elseif b == UInt8('=')
        c == UInt8('=') && return settok!(P, :eq, 2)
        return settok!(P, :assign, 1)
    elseif b == UInt8('!')
        c == UInt8('=') && return settok!(P, :ne, 2)
        c == UInt8('~') && return settok!(P, :nomatch, 2)
        return settok!(P, :not, 1)
    elseif b == UInt8('<')
        c == UInt8('=') && return settok!(P, :le, 2)
        return settok!(P, :lt, 1)
    elseif b == UInt8('>')
        c == UInt8('=') && return settok!(P, :ge, 2)
        c == UInt8('>') && P.inprint && P.depth == 0 && return settok!(P, :append, 2)
        return settok!(P, :gt, 1)
    elseif b == UInt8('~')
        return settok!(P, :match, 1)
    elseif b == UInt8('&') && c == UInt8('&')
        settok!(P, :and, 2)
        skipnewlines!(P)
        return P.tok
    elseif b == UInt8('|')
        if c == UInt8('|')
            settok!(P, :or, 2)
            skipnewlines!(P)
            return P.tok
        end
        c == UInt8('&') && ext && return settok!(P, :coproc, 2)
        return settok!(P, :pipe, 1)
    end
    P.tok = :error
    badcharacter(P, b)
    b == UInt8('.') || b == UInt8('&') ? syntaxerror(P) : syntaxerror(P, "invalid char '$(firstchar(P))' in expression")
end

lintending(P::Parser) = P.pos == length(P.text) && !isempty(srcname(P)) &&
                        lint(P, P.line, "source file does not end in newline")

function firstchar(P::Parser)
    t = P.text
    len = GC.@preserve t charwidth(pointer(t), length(t), P.pos - 1, P.opts.bytemode)
    return String(t[P.pos:P.pos+len-1])
end

function lexnumber!(P::Parser)
    t = P.text
    i = P.pos
    if t[i] == UInt8('0') && (byteat(P, i + 1) | 0x20) == UInt8('x') && hexvalue(byteat(P, i + 2)) ≥ 0 && !P.opts.traditional
        i += 2
        while hexvalue(byteat(P, i)) ≥ 0
            i += 1
        end
    else
        i = GC.@preserve t scandecimal(pointer(t), length(t), i - 1) + 1
    end
    P.val = String(t[P.pos:i-1])
    if P.opts.lint && !P.opts.traditional
        base = GC.@preserve t numberbase(pointer(t), P.pos - 1, i - 1)
        base == 10 || lint(P, P.line, "numeric constant `$(P.val)' treated as $(base == 8 ? "octal" : "hexadecimal")")
    end
    P.pos = i
    return P.tok = :num
end

function lexstring!(P::Parser, kind::Symbol)
    t = P.text
    i = P.pos + 1
    raw = UInt8[]
    line = P.line
    while true
        b = byteat(P, i)
        if i > length(t) || b == 0x0a
            P.tok = :error
            syntaxerror(P, "unterminated string"; pos = P.pos, line)
        elseif b == UInt8('"')
            break
        elseif b == UInt8('\\')
            k = byteat(P, i + 1) == 0x0d && byteat(P, i + 2) == 0x0a ? i + 2 : i + 1
            if byteat(P, k) == 0x0a
                P.opts.posix && fatal!(P, line, "POSIX does not allow physical newlines in string values")
                P.opts.lint && lint(P, line, "backslash string continuation is not portable")
                i = k + 1
                line += 1
                continue
            end
            push!(raw, b)
            i += 1
            i > length(t) && continue
            b = t[i]
        elseif b == 0x00
            badcharacter(P, b)
        end
        push!(raw, b)
        i += 1
    end
    P.pos = i + 1
    P.line = line
    P.val = unescapestring(raw, P.opts, P.warnings)
    flushwarnings!(P, line)
    P.opts.genpot && kind == :intl && push!(P.prog.strings, (srcname(P), line, P.val, nothing))
    return P.tok = kind
end

"Replace the escape sequences of a string constant or of an assigned value."
function unescapestring(raw::AbstractVector{UInt8}, opts::Options, warnings)
    UInt8('\\') ∈ raw || return String(copy(raw))
    out = sizehint!(UInt8[], length(raw))
    i = 1
    n = length(raw)
    while i ≤ n
        b = raw[i]
        i += 1
        if b ≠ UInt8('\\')
            push!(out, b)
            continue
        elseif i > n
            opts.lint && push!(warnings, (:lint, "backslash at end of string"))
            push!(out, UInt8('\\'))
            break
        end
        c = raw[i]
        (opts.lint || opts.lintold) && lintescape!(warnings, raw, i, opts)
        if c ∈ b"abfnrtv01234567" || (c ∈ b"xu" && !opts.posix)
            i, _ = parseescape!(out, raw, i, opts.bytemode, warnings)
        elseif c == UInt8('\\') || c == UInt8('"')
            push!(out, c)
            i += 1
        else
            len = GC.@preserve raw charwidth(pointer(raw), n, i - 1, opts.bytemode)
            ch = String(raw[i:i+len-1])
            push!(warnings, (Symbol("str\\", ch), "escape sequence `\\$ch' treated as plain `$ch'"))
            append!(out, codeunits(ch))
            i += len
        end
    end
    return String(out)
end

"Warn about escape sequences that some awks do not know."
function lintescape!(warnings, raw::AbstractVector{UInt8}, i::Int, opts::Options)
    c = raw[i]
    opts.lintold && c ∈ b"abfr" && push!(warnings, (:lint, "old awk does not support the `\\$(Char(c))' escape sequence"))
    opts.lint && c ∈ b"xu" || return
    push!(warnings, (Symbol("lint\\", Char(c)), "POSIX does not allow `\\$(Char(c))' escapes"))
    if c == UInt8('x') && !opts.posix && i + 3 ≤ length(raw) && all(j -> hexvalue(raw[j]) ≥ 0, i+1:i+3)
        push!(warnings, (:lint, "hex escape \\x$(String(raw[i+1:i+3])) of 3 characters probably not interpreted the way you expect"))
    end
    return
end

"Read a regular expression, whose text starts at `from`, up to the slash that ends it."
function lexregex!(P::Parser, from::Int)
    t = P.text
    n = length(t)
    i = from
    out = UInt8[]
    open = 0                    # nested brackets, as in `[[:alpha:]/]`
    first = -1                  # where the outer one started
    line = P.tokline
    while true
        b = byteat(P, i)
        if i > n || b == 0x0a
            P.tok = :error
            syntaxerror(P, i > n && n > 0 && t[n] ≠ 0x0a && P.src > 0 && !isempty(srcname(P)) ?
                           "unterminated regexp at end of file" : "unterminated regexp"; pos = from, line)
        elseif b == UInt8('[')
            if open == 0 || byteat(P, i + 1) == UInt8(':')
                open += 1
                open == 1 && (first = length(out))
            end
        elseif b == UInt8(']')
            k = length(out) - first
            literal = open > 0 && (k == 1 || (k == 2 && out[end] == UInt8('^')))
            literal || (open -= 1)
        elseif b == UInt8('\\')
            k = byteat(P, i + 1) == 0x0d && byteat(P, i + 2) == 0x0a ? i + 2 : i + 1
            if k > n
                P.tok = :error
                syntaxerror(P, "unterminated regexp ends with `\\' at end of file"; pos = from, line)
            elseif t[k] == 0x0a
                i = k + 1
                line += 1
                continue
            end
            push!(out, b)
            i += 1
            b = t[i]
            b == 0x00 && badcharacter(P, b)
        elseif b == UInt8('/') && open ≤ 0
            break
        elseif b == 0x00
            badcharacter(P, b)
        end
        push!(out, b)
        i += 1
    end
    P.pos = i + 1
    P.line = line
    if P.opts.lint && byteat(P, i + 1) ∈ (UInt8('i'), UInt8('s'))
        where = isempty(srcname(P)) ? "" : "$(srcname(P)): $line: "
        lint(P, line, "$(where)tawk regex modifier `/.../$(Char(byteat(P, i + 1)))' doesn't work in gawk")
    end
    return String(out)
end

"Whether a word is taken, given the options."
function wordkind(P::Parser, w::AbstractString)
    P.opts.traditional && w ∈ EXTENSIONS && return :name
    P.opts.posix && w == "func" && return :name
    w ∈ KEYWORDS && return :keyword
    haskey(BUILTINS, w) && return :builtin
    return :name
end
"Whether a word belongs to the language that every awk has."
isreserved(P::Parser, w::AbstractString) = wordkind(P, w) ≠ :name && w ∉ EXTENSIONS

function lexname!(P::Parser)
    t = P.text
    i = P.pos
    while true
        while isnamebyte(byteat(P, i))
            i += 1
        end
        !P.opts.traditional && byteat(P, i) == UInt8(':') && byteat(P, i + 1) == UInt8(':') || break
        i += 2
        isnamebyte(byteat(P, i)) || break
    end
    word = String(t[P.pos:i-1])
    P.pos = i
    P.val = word
    if word == "_" && byteat(P, i) == UInt8('"') && P.tok ≠ :dollar && !P.opts.traditional
        return lexstring!(P, :intl)                     # `_"..."`
    end
    call = byteat(P, i) == UInt8('(')
    if occursin(':', word)
        error = badname(word)
        error ≡ nothing || seterror!(P, P.line, error)
        space, name = split(word, "::"; limit = 2)
        if isreserved(P, space)
            seterror!(P, P.line, "using reserved identifier `$space' as a namespace is not allowed")
            word = String(space)
        elseif isreserved(P, name) || (space == "awk" && wordkind(P, name) == :keyword)
            seterror!(P, P.line, "using reserved identifier `$name' as second component of a qualified name is not allowed")
            word = String(name)
        elseif space == "awk"
            word = String(name)
            if wordkind(P, word) == :name
                P.val = word
                return P.tok = call ? :funcname : :name
            end
        else
            return P.tok = call ? :funcname : :name
        end
    elseif P.ns ≠ "awk" && wordkind(P, word) == :builtin && word ∈ EXTENSIONS
        P.val = qualify(P, word)                        # other namespaces may use these names
        return P.tok = call ? :funcname : :name
    end
    kind = wordkind(P, word)
    P.val = word
    if kind == :builtin && !P.plainname && word ∉ P.params
        lintword!(P, word)
        return P.tok = word == "length" ? :length : :builtin
    elseif kind == :keyword
        lintword!(P, word)
        word == "func" && (word = "function")
        P.tok = Symbol(word)
        if P.tok ∈ (:while, :do, :for)          # the parser takes note of where they end
            P.loops += 1
        elseif P.tok == :switch
            P.switches += 1
        elseif P.tok == :break || P.tok == :continue
            checkjump(P, P.tok, P.line)
        end
        return P.tok
    end
    P.val = qualify(P, word)
    return P.tok = call ? :funcname : :name
end

"""
Report a `break` or `continue` that has nothing to refer to. This is done when it is read
and again when the statement is complete, as gawk does.
"""
function checkjump(P::Parser, t::Symbol, line::Int)
    (P.loops > 0 || (t == :break && P.switches > 0)) && return
    seterror!(P, line, t == :break ? "`break' is not allowed outside a loop or switch" :
                                     "`continue' is not allowed outside a loop")
end

"What is wrong with a name with colons, or `nothing`."
function badname(word::AbstractString)
    j = findfirst(':', word)
    j ≡ nothing && return nothing
    rest = SubString(word, j + 1)
    startswith(rest, ':') || return "identifier $word: namespace separator is two colons, not one"
    rest = SubString(rest, 2)
    isempty(rest) || !isnamestart(codeunit(rest, 1)) ? "qualified identifier `$word' is badly formed" :
        occursin(':', rest) ? "identifier `$word': namespace separator can only appear once in a qualified name" : nothing
end

"The full name of `word` in the current namespace."
function qualify(P::Parser, word::String)
    (P.ns == "awk" || word ∈ P.params || word ∈ SPECIALSET) && return word
    all(b -> 0x41 ≤ b ≤ 0x5a, codeunits(word)) && return word       # all capitals: global
    return string(P.ns, "::", word)
end
