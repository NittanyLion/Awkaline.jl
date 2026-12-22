# A small shell, written in Julia.
#
# It stands in for `/bin/sh` wherever an awk program names a command: `system`, pipes,
# and `getline` from a command. The commands themselves are Julia functions, see
# commands.jl. No process is ever started. Commands that are connected by pipes run as
# tasks that take turns on one thread.

# ----------------------------------------------------------------------------
# syntax tree

struct Part
    kind::Symbol                # :text, :param, :command, :arith, :julia
    text::String
    quoted::Bool
    op::String                  # `:-` and the like in `${x:-y}`
    word::Vector{Part}
    node::Any                   # command to substitute
end
Part(kind::Symbol, text::String, quoted::Bool) = Part(kind, text, quoted, "", Part[], nothing)
const Word = Vector{Part}

struct Redirection
    fd::Int
    op::String                  # < > >> >| <& >& <> << <<< &> &>>
    target::Word
    body::Base.RefValue{Word}   # of a here-document
end

mutable struct ShNode
    kind::Symbol                # :simple :pipe :not :and :or :list :background :subshell :group :if :while :until
    kids::Vector{ShNode}        #   :for :case :clause :function
    words::Vector{Word}
    assigns::Vector{Tuple{String,Word}}
    redirs::Vector{Redirection}
    name::String
end
ShNode(kind::Symbol, kids::ShNode...) = ShNode(kind, collect(ShNode, kids), Word[], Tuple{String,Word}[], Redirection[], "")

struct ShellSyntax <: Exception
    msg::String
    incomplete::Bool            # more text could make it right
end

# ----------------------------------------------------------------------------
# parsing

mutable struct ShellParser
    const src::Vector{UInt8}
    pos::Int
    const pending::Vector{Tuple{Redirection,String,Bool,Bool}}  # here-documents whose text is still to come
    const julia::Bool                                           # `$(...)` may be a Julia expression
    const exprs::Vector{Tuple{Any,Union{Nothing,String}}}       # those, and the word if it may also be a command
    const names::Vector{String}                                 # variables mentioned
end
ShellParser(text::AbstractString; julia::Bool = false) =
    ShellParser(Vector{UInt8}(codeunits(String(text))), 1, [], julia, [], String[])
"A parser for text within the text."
subparser(P::ShellParser, text::String) = ShellParser(Vector{UInt8}(codeunits(text)), 1, [], P.julia, P.exprs, P.names)

@inline here(P::ShellParser, k::Int = 0) = P.pos + k ≤ length(P.src) ? @inbounds(P.src[P.pos+k]) : 0x00
atend(P::ShellParser) = P.pos > length(P.src)
char(c::Char) = UInt8(c)
ismeta(b::UInt8) = b ∈ b" \t\n;&|<>()"
follows(P::ShellParser, s::String) = all(k -> here(P, k - 1) == codeunit(s, k), 1:ncodeunits(s))

function skipspace!(P::ShellParser)
    while true
        b = here(P)
        if b == 0x20 || b == 0x09 || b == 0x0d
            P.pos += 1
        elseif b == char('\\') && here(P, 1) == 0x0a
            P.pos += 2
            continued(P)
        elseif b == char('#') && !atend(P)
            while !atend(P) && here(P) ≠ 0x0a
                P.pos += 1
            end
        else
            return
        end
    end
end

"After a backslash at the end of a line there has to be more."
continued(P::ShellParser) = P.julia && atend(P) && throw(ShellSyntax("Syntax error: end of file unexpected", true))

"Skip newlines as well, and read the here-documents that begin after them."
function skiplines!(P::ShellParser)
    while true
        skipspace!(P)
        here(P) == 0x0a && !atend(P) || return
        newline!(P)
    end
end
function newline!(P::ShellParser)
    P.pos += 1
    while !isempty(P.pending)
        r, stop, quoted, tabs = popfirst!(P.pending)
        body = UInt8[]
        while true
            atend(P) && P.julia && throw(ShellSyntax("Syntax error: here-document without `$stop' at its end", true))
            atend(P) && break
            a = P.pos
            while !atend(P) && here(P) ≠ 0x0a
                P.pos += 1
            end
            line = P.src[a:P.pos-1]
            P.pos += 1
            tabs && while !isempty(line) && line[1] == 0x09
                popfirst!(line)
            end
            String(copy(line)) == stop && break
            append!(body, line)
            push!(body, 0x0a)
        end
        text = String(body)
        r.body[] = quoted ? [Part(:text, text, true)] : heretext(P, text)
    end
end
function heretext(P::ShellParser, text::String)
    out = Part[]
    dquoted!(subparser(P, text), out, 0x00)
    return out
end

"The operator at the current place, or an empty string."
function operator(P::ShellParser)
    b = here(P)
    c = here(P, 1)
    b == char('&') && return c == char('&') ? "&&" : c == char('>') ? "" : "&"
    b == char('|') && return c == char('|') ? "||" : c == char('&') ? "|&" : c == char('>') && P.julia ? "|>" : "|"
    b == char(';') && return c == char(';') ? ";;" : ";"
    b == char('(') && return "("
    b == char(')') && return ")"
    b == 0x0a && return "\n"
    return ""
end

"The word at the current place if it is plain letters, to compare with reserved words."
function plainword(P::ShellParser)
    k = 0
    while !ismeta(here(P, k)) && P.pos + k ≤ length(P.src)
        here(P, k) ∈ b"\\'\"`$" && return ""
        k += 1
    end
    return String(P.src[P.pos:P.pos+k-1])
end
const CLOSERS = ("then", "else", "elif", "fi", "do", "done", "esac", "}")

function parselist(P::ShellParser)
    out = ShNode(:list)
    while true
        skiplines!(P)
        atend(P) && break
        op = operator(P)
        (op == ")" || op == ";;" || plainword(P) ∈ CLOSERS) && break
        n = parseandor(P)
        skipspace!(P)
        op = operator(P)
        if op == "&"
            P.pos += 1
            n = ShNode(:background, n)
        elseif op == ";"
            P.pos += 1
        elseif op == "\n"
            newline!(P)
        elseif !(op == ")" || op == ";;" || atend(P))
            unexpected(P)
        end
        push!(out.kids, n)
    end
    return out
end
function unexpected(P::ShellParser)
    atend(P) && throw(ShellSyntax("Syntax error: end of file unexpected", true))
    op = operator(P)
    word = op == "\n" ? "newline" : isempty(op) ? string('"', plainword(P), '"') : string('"', op, '"')
    throw(ShellSyntax("Syntax error: $word unexpected", false))
end

function parseandor(P::ShellParser)
    n = parsepipe(P)
    while true
        skipspace!(P)
        op = operator(P)
        (op == "&&" || op == "||") || return n
        P.pos += 2
        skiplines!(P)
        n = ShNode(op == "&&" ? :and : :or, n, parsepipe(P))
    end
end

function parsepipe(P::ShellParser)
    skipspace!(P)
    negated = false
    while plainword(P) == "!"
        P.pos += 1
        negated = !negated
        skipspace!(P)
    end
    n = parsecommand(P)
    skipspace!(P)
    if operator(P) ∈ ("|", "|&")
        n = ShNode(:pipe, n)
        while operator(P) ∈ ("|", "|&")
            if operator(P) == "|&"
                push!(n.kids[end].redirs, Redirection(2, ">&", [Part(:text, "1", false)], Ref(Word())))
                P.pos += 1
            end
            P.pos += 1
            skiplines!(P)
            push!(n.kids, parsecommand(P))
            skipspace!(P)
        end
    end
    return negated ? ShNode(:not, n) : n
end

function expectword(P::ShellParser, word::String)
    skiplines!(P)
    plainword(P) == word || (atend(P) ? throw(ShellSyntax("Syntax error: end of file unexpected (expecting \"$word\")", true)) : unexpected(P))
    P.pos += ncodeunits(word)
end

function parsecommand(P::ShellParser)
    skipspace!(P)
    atend(P) && throw(ShellSyntax("Syntax error: end of file unexpected", true))
    if here(P) == char('(')
        P.pos += 1
        n = ShNode(:subshell, parselist(P))
        skiplines!(P)
        here(P) == char(')') || (atend(P) ? throw(ShellSyntax("Syntax error: end of file unexpected (expecting \")\")", true)) : unexpected(P))
        P.pos += 1
        return redirections!(P, n)
    end
    word = plainword(P)
    if word == "{"
        P.pos += 1
        n = ShNode(:group, parselist(P))
        expectword(P, "}")
        return redirections!(P, n)
    elseif word == "if"
        P.pos += 2
        n = ShNode(:if)
        while true
            push!(n.kids, parselist(P))
            expectword(P, "then")
            push!(n.kids, parselist(P))
            skiplines!(P)
            plainword(P) == "elif" || break
            P.pos += 4
        end
        if plainword(P) == "else"
            P.pos += 4
            push!(n.kids, parselist(P))
        end
        expectword(P, "fi")
        return redirections!(P, n)
    elseif word == "while" || word == "until"
        P.pos += 5
        c = parselist(P)
        expectword(P, "do")
        b = parselist(P)
        expectword(P, "done")
        return redirections!(P, ShNode(Symbol(word), c, b))
    elseif word == "for"
        P.pos += 3
        skipspace!(P)
        n = ShNode(:for)
        n.name = plainword(P)
        P.pos += ncodeunits(n.name)
        skiplines!(P)
        if plainword(P) == "in"
            P.pos += 2
            while true
                skipspace!(P)
                (operator(P) ∈ (";", "\n") || atend(P)) && break
                push!(n.words, readword(P))
            end
        else
            push!(n.words, [Part(:param, "@", true)])
        end
        skipspace!(P)
        operator(P) == ";" && (P.pos += 1)
        expectword(P, "do")
        push!(n.kids, parselist(P))
        expectword(P, "done")
        return redirections!(P, n)
    elseif word == "case"
        P.pos += 4
        skipspace!(P)
        n = ShNode(:case)
        push!(n.words, readword(P))
        expectword(P, "in")
        while true
            skiplines!(P)
            plainword(P) == "esac" && break
            atend(P) && throw(ShellSyntax("Syntax error: end of file unexpected (expecting \"esac\")", true))
            c = ShNode(:clause)
            here(P) == char('(') && (P.pos += 1)
            while true
                skipspace!(P)
                push!(c.words, readword(P))
                skipspace!(P)
                here(P) == char('|') || break
                P.pos += 1
            end
            here(P) == char(')') || unexpected(P)
            P.pos += 1
            push!(c.kids, parselist(P))
            push!(n.kids, c)
            skiplines!(P)
            operator(P) == ";;" && (P.pos += 2)
        end
        P.pos += 4
        return redirections!(P, n)
    end
    return parsesimple(P)
end

function redirections!(P::ShellParser, n::ShNode)
    while true
        skipspace!(P)
        r = redirection(P)
        r ≡ nothing && return n
        push!(n.redirs, r)
    end
end

"A redirection at the current place, or `nothing`."
function redirection(P::ShellParser)
    k = 0
    while isdigitbyte(here(P, k))
        k += 1
    end
    b = here(P, k)
    both = k == 0 && b == char('&') && here(P, 1) == char('>')
    (b == char('<') || b == char('>') || both) || return nothing
    fd = k > 0 ? parse(Int, String(P.src[P.pos:P.pos+k-1])) : b == char('<') ? 0 : 1
    P.pos += k
    op = ""
    for x ∈ ("<<<", "<<-", "&>>", "<<", ">>", "<&", ">&", ">|", "<>", "&>", "<", ">")
        follows(P, x) && (op = x; break)
    end
    P.pos += ncodeunits(op)
    skipspace!(P)
    (atend(P) || (isempty(operator(P)) && ismeta(here(P))) || !isempty(operator(P))) && unexpected(P)
    target = readword(P)
    if op == "<<" || op == "<<-"
        stop = join(p.text for p ∈ target)
        r = Redirection(fd, "<<", target, Ref(Word()))
        push!(P.pending, (r, stop, any(p -> p.quoted, target), op == "<<-"))
        return r
    end
    return Redirection(fd, op, target, Ref(Word()))
end

function parsesimple(P::ShellParser)
    n = ShNode(:simple)
    while true
        skipspace!(P)
        atend(P) && break
        r = redirection(P)
        if r ≢ nothing
            push!(n.redirs, r)
            continue
        end
        isempty(operator(P)) || break
        if isempty(n.words)
            k = 0
            while isnamebyte(here(P, k))
                k += 1
            end
            if k > 0 && isnamestart(here(P)) && here(P, k) == char('=')
                name = String(P.src[P.pos:P.pos+k-1])
                P.pos += k + 1
                push!(n.assigns, (name, atend(P) || ismeta(here(P)) ? Word() : readword(P)))
                continue
            elseif k > 0 && here(P, k) == char('(') && isempty(n.assigns)
                name = String(P.src[P.pos:P.pos+k-1])
                P.pos += k + 1
                skipspace!(P)
                here(P) == char(')') || unexpected(P)
                P.pos += 1
                skiplines!(P)
                f = ShNode(:function, parsecommand(P))
                f.name = name
                return f
            end
        end
        push!(n.words, readword(P))
    end
    isempty(n.words) && isempty(n.assigns) && isempty(n.redirs) && unexpected(P)
    return n
end

"One word, up to a blank or an operator outside quotes."
function readword(P::ShellParser)
    out = Part[]
    buf = UInt8[]
    flush() = isempty(buf) || (push!(out, Part(:text, String(copy(buf)), false)); empty!(buf))
    start = P.pos
    while !atend(P)
        b = here(P)
        if ismeta(b)
            break
        elseif b == char('\\')
            if here(P, 1) == 0x0a
                P.pos += 2
                continued(P)
            elseif P.pos == length(P.src)
                push!(buf, b)
                P.pos += 1
                continued(P)
            else
                flush()
                w = charlen(P.src, P.pos + 1)
                push!(out, Part(:text, String(P.src[P.pos+1:P.pos+w]), true))
                P.pos += 1 + w
            end
        elseif b == char('\'')
            flush()
            a = P.pos + 1
            z = findnext(==(b), P.src, a)
            z ≡ nothing && throw(ShellSyntax("Syntax error: Unterminated quoted string", true))
            push!(out, Part(:text, String(P.src[a:z-1]), true))
            P.pos = z + 1
        elseif b == char('"')
            flush()
            P.pos += 1
            dquoted!(P, out, b)
        elseif b == char('$') && here(P, 1) == char('\'')
            flush()
            push!(out, Part(:text, ansiquoted!(P), true))
        elseif b == char('$')
            p = dollar!(P, false)
            p isa Part ? (flush(); push!(out, p)) : push!(buf, b)
        elseif b == char('`')
            flush()
            push!(out, backquoted!(P, false))
        else
            push!(buf, b)
            P.pos += 1
        end
    end
    flush()
    P.pos == start && unexpected(P)
    return out
end
charlen(src::Vector{UInt8}, i::Int) = GC.@preserve src max(1, charwidth(pointer(src), length(src), i - 1, false))

"What stands between double quotes, or in a here-document when `stop` is 0."
function dquoted!(P::ShellParser, out::Vector{Part}, stop::UInt8)
    buf = UInt8[]
    push!(out, Part(:text, "", true))
    flush() = isempty(buf) || (push!(out, Part(:text, String(copy(buf)), true)); empty!(buf))
    while true
        if atend(P)
            stop == 0x00 && break
            throw(ShellSyntax("Syntax error: Unterminated quoted string", true))
        end
        b = here(P)
        if b == stop && stop ≠ 0x00
            P.pos += 1
            break
        elseif b == char('\\')
            c = here(P, 1)
            if c == 0x0a
                P.pos += 2
            elseif c ∈ b"$`\\" || (c == char('"') && stop ≠ 0x00)
                push!(buf, c)
                P.pos += 2
            else
                push!(buf, b)
                P.pos += 1
            end
        elseif b == char('$')
            p = dollar!(P, true)
            p isa Part ? (flush(); push!(out, p)) : push!(buf, b)
        elseif b == char('`')
            flush()
            push!(out, backquoted!(P, true))
        else
            push!(buf, b)
            P.pos += 1
        end
    end
    flush()
    return
end

"`\$'...'` with the escape sequences of C."
function ansiquoted!(P::ShellParser)
    P.pos += 2
    raw = UInt8[]
    while true
        atend(P) && throw(ShellSyntax("Syntax error: Unterminated quoted string", true))
        b = here(P)
        b == char('\'') && break
        push!(raw, b)
        P.pos += 1
        b == char('\\') && (push!(raw, here(P)); P.pos += 1)
    end
    P.pos += 1
    return cescapes(String(raw); octalzero = false)[1]
end

"Escape sequences of `echo` and `printf`; also returns whether `\\c` ended the text."
function cescapes(s::String; octalzero::Bool)
    b = codeunits(s)
    n = length(b)
    out = UInt8[]
    i = 1
    while i ≤ n
        if b[i] ≠ char('\\') || i == n
            push!(out, b[i])
            i += 1
            continue
        end
        c = b[i+1]
        i += 2
        k = findfirst(==(c), b"abefnrtv\\'\"?")
        if k ≢ nothing
            push!(out, b"\a\b\e\f\n\r\t\v\\'\"?"[k])
        elseif c == char('c')
            return (String(out), true)
        elseif char('0') ≤ c ≤ char('7')
            j = octalzero && c == char('0') ? i : i - 1
            stop = min(n, j + 2)
            v = 0
            while j ≤ stop && char('0') ≤ b[j] ≤ char('7')
                v = 8v + (b[j] - 0x30)
                j += 1
            end
            push!(out, v % UInt8)
            i = j
        elseif c ∈ b"xuU"
            j = i
            width = c == char('x') ? 2 : c == char('u') ? 4 : 8
            v = UInt32(0)
            while j ≤ n && j < i + width && isxdigit(Char(b[j]))
                v = 16v + parse(UInt32, Char(b[j]); base = 16)
                j += 1
            end
            if j == i
                push!(out, char('\\'), c)
            elseif c == char('x')
                push!(out, v % UInt8)
            else
                pushchar!(out, v)
            end
            i = j
        else
            push!(out, char('\\'), c)
        end
    end
    return (String(out), false)
end

"What follows a `\$`: a `Part`, or `nothing` when the `\$` stands for itself."
function dollar!(P::ShellParser, quoted::Bool)
    c = here(P, 1)
    if c == char('(')
        if here(P, 2) == char('(')
            a = P.pos + 3
            z = closing(P.src, a)
            if z > 0
                P.pos = z + 2
                body = Part[]
                dquoted!(subparser(P, String(P.src[a:z-1])), body, 0x00)
                return Part(:arith, "", quoted, "", body, nothing)
            end
        end
        if P.julia
            p = juliapart!(P, quoted)
            p ≡ nothing || return p
        end
        P.pos += 2
        n = parselist(P)
        skiplines!(P)
        here(P) == char(')') || (atend(P) ? throw(ShellSyntax("Syntax error: end of file unexpected (expecting \")\")", true)) : unexpected(P))
        P.pos += 1
        return Part(:command, "", quoted, "", Part[], n)
    elseif c == char('{')
        P.pos += 2
        return braced!(P, quoted)
    end
    k = 1
    if isnamestart(c)
        while isnamebyte(here(P, k))
            k += 1
        end
    elseif isdigitbyte(c) || c ∈ b"@*#?-$!"
        k = 2
    end
    if k == 1
        P.pos += 1
        return nothing
    end
    name = String(P.src[P.pos+1:P.pos+k-1])
    P.pos += k
    push!(P.names, name)
    return Part(:param, name, quoted)
end

"The place of the `))` that ends an arithmetic expression, or 0."
function closing(src::Vector{UInt8}, i::Int)
    depth = 0
    while i < length(src)
        b = src[i]
        if b == char('(')
            depth += 1
        elseif b == char(')')
            depth == 0 && return src[i+1] == char(')') ? i : 0
            depth -= 1
        end
        i += 1
    end
    return 0
end

function braced!(P::ShellParser, quoted::Bool)
    op = ""
    if here(P) == char('#') && here(P, 1) ≠ char('}')
        op = "length"
        P.pos += 1
    end
    k = 0
    while isnamebyte(here(P, k))
        k += 1
    end
    k == 0 && here(P) ∈ b"@*#?-$!" && (k = 1)
    k == 0 && throw(ShellSyntax("Syntax error: Bad substitution", atend(P)))
    name = String(P.src[P.pos:P.pos+k-1])
    push!(P.names, name)
    P.pos += k
    word = Part[]
    if isempty(op) && here(P) ≠ char('}')
        for x ∈ (":-", ":=", ":+", ":?", "##", "%%", "-", "=", "+", "?", "#", "%", "//", "/", ":")
            follows(P, x) && (op = x; break)
        end
        isempty(op) && throw(ShellSyntax("Syntax error: Bad substitution", atend(P)))
        P.pos += ncodeunits(op)
        word = bracedword!(P, quoted)
    end
    here(P) == char('}') || throw(ShellSyntax("Syntax error: Missing '}'", atend(P)))
    P.pos += 1
    return Part(:param, name, quoted, op, word, nothing)
end

"The word after an operator in `\${x:-word}`, up to the closing brace."
function bracedword!(P::ShellParser, quoted::Bool)
    out = Part[]
    buf = UInt8[]
    flush() = isempty(buf) || (push!(out, Part(:text, String(copy(buf)), quoted)); empty!(buf))
    while !atend(P) && here(P) ≠ char('}')
        b = here(P)
        if b == char('\\')
            flush()
            push!(out, Part(:text, String([here(P, 1)]), true))
            P.pos += 2
        elseif b == char('\'') && !quoted
            flush()
            z = findnext(==(b), P.src, P.pos + 1)
            z ≡ nothing && throw(ShellSyntax("Syntax error: Unterminated quoted string", true))
            push!(out, Part(:text, String(P.src[P.pos+1:z-1]), true))
            P.pos = z + 1
        elseif b == char('"')
            flush()
            P.pos += 1
            dquoted!(P, out, b)
        elseif b == char('$')
            p = dollar!(P, quoted)
            p isa Part ? (flush(); push!(out, p)) : push!(buf, b)
        elseif b == char('`')
            flush()
            push!(out, backquoted!(P, quoted))
        else
            push!(buf, b)
            P.pos += 1
        end
    end
    flush()
    return out
end

function backquoted!(P::ShellParser, quoted::Bool)
    P.pos += 1
    text = UInt8[]
    while true
        atend(P) && throw(ShellSyntax("Syntax error: EOF in backquote substitution", true))
        b = here(P)
        if b == char('`')
            P.pos += 1
            break
        elseif b == char('\\') && (here(P, 1) ∈ b"`\\$" || (quoted && here(P, 1) == char('"')))
            push!(text, here(P, 1))
            P.pos += 2
        else
            push!(text, b)
            P.pos += 1
        end
    end
    Q = subparser(P, String(text))
    n = parselist(Q)
    atend(Q) || unexpected(Q)
    return Part(:command, "", quoted, "", Part[], n)
end

"`\$(...)` as a Julia expression, if it is one."
function juliapart!(P::ShellParser, quoted::Bool)
    text = String(P.src[P.pos+1:end])
    ex, next = try
        Meta.parse(text, 1; greedy = false, raise = false)
    catch
        return nothing
    end
    (ex isa Expr && ex.head ∈ (:error, :incomplete)) && return nothing
    ex ≡ nothing && return nothing
    stop = P.pos + next                         # after the closing parenthesis
    # `ls -l` is a difference to Julia: when the first word names a command, see whether
    # the shell can read it too, and leave the choice for later
    word = Base.match(r"^\(\s*([A-Za-z_][A-Za-z_0-9]*)", text)
    node = nothing
    if word ≢ nothing && !(ex isa Bool) && findcommand(String(word[1])) ≢ nothing
        Q = ShellParser(P.src, P.pos + 2, [], true, P.exprs, P.names)
        kept = length(P.exprs)
        node = try
            n = parselist(Q)
            skiplines!(Q)
            here(Q) == char(')') && Q.pos + 1 == stop ? n : nothing
        catch e
            e isa ShellSyntax || rethrow()
            nothing
        end
        node ≡ nothing && resize!(P.exprs, kept)
    end
    P.pos = stop
    push!(P.exprs, (ex, node ≡ nothing ? nothing : String(word[1])))
    return Part(:julia, string(length(P.exprs)), quoted, "", Part[], node)
end

"""
The command line after `@awk`: commands connected by `|`, `&&` or `||`. It ends at a
newline, at `;`, at a parenthesis that was not opened, and before Julia's operator `|>`.
"""
function parseline(P::ShellParser)
    n = parseandor(P)
    op = operator(P)
    op == "&" && throw(ShellSyntax("Syntax error: \"&\" unexpected, there are no jobs in the background", false))
    if !isempty(P.pending)                      # the text of here-documents follows the line
        op == "\n" || (atend(P) ? throw(ShellSyntax("Syntax error: here-document missing", true)) : unexpected(P))
        newline!(P)
        P.pos = min(P.pos, length(P.src) + 1)
        P.src[P.pos-1] == 0x0a && (P.pos -= 1)
    end
    return n
end

"Parse a whole command."
function parseshell(text::AbstractString)
    P = ShellParser(text)
    n = parselist(P)
    skiplines!(P)
    atend(P) || unexpected(P)
    return n
end

# ----------------------------------------------------------------------------
# the state of a shell

mutable struct Shell
    vars::Dict{String,String}
    exported::Set{String}
    params::Vector{String}
    name::String
    funcs::Dict{String,ShNode}
    fds::Vector{Any}            # streams 0 to 9
    dir::String
    status::Int
    pid::Int
    depth::Int
    lookup::Any                 # finds Julia variables, or `nothing`
    exprs::Vector{Any}          # values of Julia expressions
    options::Set{Char}
    terminal::Any               # as in `World`
    strict::Bool                # variables without a value are an error
end

const NEXTPID = Ref(0)
newpid() = Int(getpid()) + (NEXTPID[] += 1)

function Shell(W::World; name::String = "sh")
    fds = Any[nothing for _ ∈ 1:10]
    fds[1], fds[2], fds[3] = W.stdin, W.stdout, W.stderr
    vars = Dict{String,String}(String(k) => String(v) for (k, v) ∈ W.env)
    exported = Set(keys(vars))
    vars["PWD"] = isempty(W.dir) ? pwd() : W.dir
    return Shell(vars, exported, String[], name, Dict{String,ShNode}(), fds, W.dir, 0, newpid(), 0, nothing, [], Set{Char}(),
                 W.terminal, false)
end

"A copy for a subshell or a stage of a pipe."
subshell(sh::Shell) = Shell(copy(sh.vars), copy(sh.exported), copy(sh.params), sh.name, copy(sh.funcs), copy(sh.fds),
                            sh.dir, sh.status, sh.pid, sh.depth + 1, sh.lookup, sh.exprs, copy(sh.options), sh.terminal, sh.strict)

environment(sh::Shell) = Dict{String,String}(k => sh.vars[k] for k ∈ sh.exported if haskey(sh.vars, k))

struct ShellExit <: Exception
    status::Int
end
"The shell itself was killed by a signal."
struct ShellKilled <: Exception
    signal::Int
end
struct ShellJump <: Exception
    kind::Symbol                # :break, :continue, :return
    count::Int
end
"An error that ends the shell with a message."
struct ShellFailure <: Exception
    msg::String
    status::Int
end

const SIGPIPE = 13

"""
Run a command as `sh -c` would. The result is the exit status, or 256 plus the number of
the signal that ended it.
"""
function runshell(command::String, W::World; name::String = "sh", params::Vector{String} = String[])
    sh = Shell(W; name)
    sh.params = params
    tree = try
        parseshell(command)
    catch e
        e isa ShellSyntax || rethrow()
        printerr(W, "$name: 1: $(e.msg)\n")
        return 2
    end
    return runtree(sh, tree)
end

function runtree(sh::Shell, tree::ShNode)
    try
        return runnode(sh, tree) & 0xff
    catch e
        e isa ShellExit && return e.status & 0xff
        e isa ShellKilled && return 256 + e.signal
        e isa ShellFailure && (shellmessage(sh, e.msg); return e.status)
        e isa ShellJump && return 0
        rethrow()
    end
end

function shellmessage(sh::Shell, text::String)
    err = sh.fds[3]
    err ≡ nothing && return
    try
        write(err, string(sh.name, ": 1: ", text, "\n"))
        flush(err)
    catch e
        e isa InterruptException && rethrow()
    end
    return
end

# ----------------------------------------------------------------------------
# execution

function runnode(sh::Shell, n::ShNode)::Int
    k = n.kind
    if k == :list
        for x ∈ n.kids
            sh.status = runnode(sh, x)
            'e' ∈ sh.options && sh.status ≠ 0 && x.kind ∈ (:simple, :pipe, :subshell) && throw(ShellExit(sh.status))
        end
        return sh.status
    elseif k == :simple
        return runsimple(sh, n)
    elseif k == :pipe
        return runpipe(sh, n)
    elseif k == :not
        return Int(runnode(sh, n.kids[1]) == 0)
    elseif k == :and || k == :or
        sh.status = runnode(sh, n.kids[1])
        (sh.status == 0) == (k == :and) && (sh.status = runnode(sh, n.kids[2]))
        return sh.status
    elseif k == :background
        child = subshell(sh)
        child.fds[1] = NullIO()
        @async guarded(child, n.kids[1])
        return 0
    elseif k == :function
        sh.funcs[n.name] = n.kids[1]
        return 0
    elseif k == :subshell
        return guarded(redirected(subshell(sh), n.redirs), n.kids[1])
    end
    isempty(n.redirs) && return runcompound(sh, n)
    saved = copy(sh.fds)
    opened = Any[]
    try
        redirect!(sh, n.redirs, opened) || return 2
        return runcompound(sh, n)
    finally
        sh.fds = saved
        foreach(closestream, opened)
    end
end

redirected(sh::Shell, redirs) = (isempty(redirs) || redirect!(sh, redirs, Any[]) || (sh.options = Set('!')); sh)

function runcompound(sh::Shell, n::ShNode)::Int
    k = n.kind
    if k == :group
        return runnode(sh, n.kids[1])
    elseif k == :if
        i = 1
        while i < length(n.kids)
            runnode(sh, n.kids[i]) == 0 && return runnode(sh, n.kids[i+1])
            i += 2
        end
        return i == length(n.kids) ? runnode(sh, n.kids[i]) : 0
    elseif k == :while || k == :until
        status = 0
        while (runnode(sh, n.kids[1]) == 0) == (k == :while)
            go, status = loopbody(sh, n.kids[2])
            go || break
            GC.safepoint()
        end
        return status
    elseif k == :for
        status = 0
        for w ∈ expandwords(sh, n.words)
            sh.vars[n.name] = w
            go, status = loopbody(sh, n.kids[1])
            go || break
        end
        return status
    elseif k == :case
        s = expandstring(sh, n.words[1])
        for c ∈ n.kids, w ∈ c.words
            pattern, mask = expandpattern(sh, w)
            globmatches(pattern, mask, s) && return runnode(sh, c.kids[1])
        end
        return 0
    end
    error("unknown kind of command $k")
end

function loopbody(sh::Shell, body::ShNode)
    try
        return (true, runnode(sh, body))
    catch e
        e isa ShellJump && e.kind ≠ :return || rethrow()
        e.count > 1 && throw(ShellJump(e.kind, e.count - 1))
        return (e.kind == :continue, 0)
    end
end

"Run a node in a shell of its own; the result is a status below 256."
function guarded(sh::Shell, n::ShNode)::Int
    '!' ∈ sh.options && return 2
    try
        return runnode(sh, n) & 0xff
    catch e
        e isa ShellExit && return e.status & 0xff
        e isa ShellKilled && return sh.depth > 0 ? 128 + e.signal : rethrow()
        e isa ShellFailure && (shellmessage(sh, e.msg); return e.status)
        e isa ShellJump && return 0
        rethrow()
    end
end

function runpipe(sh::Shell, n::ShNode)::Int
    m = length(n.kids)
    tasks = Task[]
    from = sh.fds[1]
    last = 0
    for (j, x) ∈ enumerate(n.kids)
        child = subshell(sh)
        child.fds[1] = from
        pipe = j < m ? MemPipe() : nothing
        j < m && (child.fds[2] = pipe)
        source = from
        function stage()
            try
                return guarded(child, x)
            finally
                pipe ≡ nothing || closewrite!(pipe)
                j > 1 && closeread!(source::MemPipe)
            end
        end
        if j < m
            push!(tasks, @async stage())
            from = pipe
        else
            last = stage()
        end
    end
    for t ∈ tasks
        try
            wait(t)
        catch e
            e isa TaskFailedException ? throw(e.task.exception) : rethrow()
        end
    end
    return last
end

closestream(io) = try close(io) catch end

"Carry out redirections; returns false after a message if one fails."
function redirect!(sh::Shell, redirs::Vector{Redirection}, opened::Vector{Any})
    for r ∈ redirs
        r.fd > 9 && throw(ShellFailure("$(r.fd): Bad file descriptor", 2))
        if r.op == "<<"
            sh.fds[r.fd+1] = IOBuffer(expandstring(sh, r.body[]))
            continue
        elseif r.op == "<<<"
            sh.fds[r.fd+1] = IOBuffer(expandstring(sh, r.target) * "\n")
            continue
        end
        name = expandstring(sh, r.target)
        if r.op == "<&" || r.op == ">&"
            if name == "-"
                sh.fds[r.fd+1] = nothing
                continue
            elseif !isempty(name) && all(isdigit, name)
                k = parse(Int, name)
                (k > 9 || sh.fds[k+1] ≡ nothing) && (shellmessage(sh, "$name: Bad file descriptor"); return false)
                sh.fds[r.fd+1] = sh.fds[k+1]
                continue
            end
        end
        W = World(sh.fds[1], sh.fds[2], sh.fds[3], sh.dir, ENV, sh.terminal)
        io = if name == "/dev/null"
            NullIO()
        elseif r.op == "<"
            openinput(W, name)
        elseif r.op == "<>"
            isfile(inworld(W, name)) || touch(inworld(W, name))
            openinput(W, name)
        else
            openoutput(W, name, endswith(r.op, ">>"))
        end
        if io isa Int
            verb = r.op == "<" ? "open" : "create"
            text = io == Libc.ENOENT ? (verb == "open" ? "No such file" : "Directory nonexistent") : errortext(io)
            shellmessage(sh, "cannot $verb $name: $text")
            return false
        end
        io ∈ (W.stdin, W.stdout, W.stderr) || (sh.terminal ≢ nothing && io ∈ sh.terminal) || push!(opened, io)
        sh.fds[r.fd+1] = io
        startswith(r.op, "&>") && (sh.fds[3] = io)
        r.op == ">&" && (sh.fds[3] = io)
    end
    return true
end

function runsimple(sh::Shell, n::ShNode)::Int
    sh.status, before = 0, sh.status
    args = String[]
    try
        sh.status = before
        args = expandwords(sh, n.words)
    catch e
        e isa ShellFailure || rethrow()
        shellmessage(sh, e.msg)
        sh.depth == 0 && throw(ShellExit(e.status))
        return e.status
    end
    if isempty(args)
        sh.status = 0
        for (name, w) ∈ n.assigns
            sh.vars[name] = expandstring(sh, w)
        end
        status = sh.status                      # of a command substitution
        if !isempty(n.redirs)
            saved = copy(sh.fds)
            opened = Any[]
            ok = redirect!(sh, n.redirs, opened)
            sh.fds = saved
            foreach(closestream, opened)
            ok || return 2
        end
        return status
    end
    saved = copy(sh.fds)
    opened = Any[]
    kept = [(name, get(sh.vars, name, nothing), name ∈ sh.exported) for (name, _) ∈ n.assigns]
    lasting = args[1] ∈ ("exec", "export", "eval", ":", ".")
    try
        redirect!(sh, n.redirs, opened) || return 2
        for (name, w) ∈ n.assigns
            sh.vars[name] = expandstring(sh, w)
            push!(sh.exported, name)
        end
        return invoke(sh, args)
    finally
        if args[1] == "exec" && length(args) == 1
            empty!(opened)                      # the redirections stay
        else
            sh.fds = saved
        end
        if !lasting
            for (name, old, wasexported) ∈ kept
                old ≡ nothing ? delete!(sh.vars, name) : (sh.vars[name] = old)
                wasexported || delete!(sh.exported, name)
            end
        end
        foreach(closestream, opened)
    end
end

"What a command gets to work with."
struct Invocation
    name::String
    args::Vector{String}
    in::Any
    out::Writer
    err::Any
    sh::Shell
end

"Commands that a shell runs itself; a signal such as the one for a broken pipe then ends the shell."
const BUILTINCOMMANDS = Set([".", ":", "[", "cd", "chdir", "command", "echo", "eval", "exec", "export", "false", "hash", "kill",
    "printf", "pwd", "read", "readonly", "set", "test", "trap", "true", "type", "ulimit", "umask", "unset", "wait"])

"Run a function of the shell or a command."
function invoke(sh::Shell, args::Vector{String})::Int
    name = args[1]
    f = get(sh.funcs, name, nothing)
    if f ≢ nothing
        saved = sh.params
        sh.params = args[2:end]
        try
            return runnode(sh, f)
        catch e
            e isa ShellJump && e.kind == :return || rethrow()
            return e.count
        finally
            sh.params = saved
        end
    end
    command = findcommand(name)
    if command ≡ nothing
        found = occursin('/', name) && ispath(isabspath(name) ? name : joinpath(sh.dir, name))
        if found
            status = runscript(sh, name, args[2:end])
            status ≡ nothing || return status
            shellmessage(sh, "$name: Permission denied")
            return 126
        end
        shellmessage(sh, "$name: not found")
        return 127
    end
    out = sh.fds[2] ≡ nothing ? NullIO() : sh.fds[2]
    C = Invocation(basename(name), args[2:end], sh.fds[1] ≡ nothing ? NullIO() : sh.fds[1],
                   Writer("standard output", out; owned = false), sh.fds[3] ≡ nothing ? NullIO() : sh.fds[3], sh)
    try
        status = command(C)
        flushwriter!(C.out)
        return status isa Int ? status : 0
    catch e
        if isbroken(e)
            name ∈ BUILTINCOMMANDS && throw(ShellKilled(SIGPIPE))
            return 128 + SIGPIPE
        elseif e isa SystemError || e isa Base.IOError
            complain(C, "write error: $(errortext(errornumber(e)))")
            return 1
        elseif e isa ShellExit || e isa ShellKilled || e isa ShellJump
            flushwriter!(C.out)
        end
        rethrow()
    end
end

"A file with shell or awk commands; `nothing` if it is something else."
function runscript(sh::Shell, name::String, args::Vector{String})
    path = isabspath(name) ? name : joinpath(isempty(sh.dir) ? pwd() : sh.dir, name)
    isfile(path) || return nothing
    text = try read(path, String) catch; return nothing end
    first = Base.match(r"^#!\s*(\S+)\s*(.*)", text)
    interpreter = first ≡ nothing ? "sh" : basename(first.captures[1])
    if interpreter ∈ ("sh", "bash", "dash")
        isvalid(text) || return nothing
        W = World(sh.fds[1], sh.fds[2], sh.fds[3], sh.dir, environment(sh), sh.terminal)
        return endstatus(runshell(text, W; name, params = args))
    elseif interpreter ∈ ("awk", "gawk", "nawk", "mawk")
        options = split(first.captures[2])
        return invoke(sh, ["awk"; String.(options); path; args])
    end
    return nothing
end
"The status that a shell reports for a command that may have been killed."
endstatus(status::Int) = status ≥ 256 ? 128 + status - 256 : status

# ----------------------------------------------------------------------------
# expansion of words

mutable struct Fields
    const done::Vector{Tuple{Vector{UInt8},Vector{Bool}}}
    text::Vector{UInt8}
    mask::Vector{Bool}          # bytes that were quoted
    open::Bool
end
Fields() = Fields([], UInt8[], Bool[], false)

function finishfield!(F::Fields)
    F.open || return
    push!(F.done, (F.text, F.mask))
    F.text = UInt8[]
    F.mask = Bool[]
    F.open = false
end
function addtext!(F::Fields, s::AbstractString, quoted::Bool)
    append!(F.text, codeunits(s))
    append!(F.mask, Iterators.repeated(quoted, ncodeunits(s)))
    F.open = true
    return
end

"Add the value of an expansion outside quotes, dividing it at blanks."
function addsplit!(F::Fields, sh::Shell, s::String)
    ifs = codeunits(get(sh.vars, "IFS", " \t\n"))
    blank(b) = b ∈ ifs && (b == 0x20 || b == 0x09 || b == 0x0a)
    b = codeunits(s)
    i = 1
    n = length(b)
    while i ≤ n
        if b[i] ∈ ifs
            hard = !blank(b[i])
            hard && (F.open = true)
            finishfield!(F)
            i += 1
            while i ≤ n && blank(b[i])
                i += 1
            end
            if !hard && i ≤ n && b[i] ∈ ifs && !blank(b[i])     # blanks around a separator
                i += 1
                while i ≤ n && blank(b[i])
                    i += 1
                end
            end
        else
            push!(F.text, b[i])
            push!(F.mask, false)
            F.open = true
            i += 1
        end
    end
end

function expandparts!(F::Fields, sh::Shell, parts::Word, divide::Bool)
    for (j, p) ∈ enumerate(parts)
        if p.kind == :text
            if j == 1 && !p.quoted && startswith(p.text, '~')
                addtilde!(F, sh, p.text, length(parts) == 1)
            else
                addtext!(F, p.text, p.quoted)
            end
            continue
        end
        value = p.kind == :param ? parameter(sh, p) : p.kind == :command ? substitution(sh, p.node) :
                p.kind == :julia ? juliavalue(sh, p) : string(arithmetic(sh, expandstring(sh, p.word)))
        if value isa Vector{String}
            if divide
                for (k, s) ∈ enumerate(value)
                    k > 1 && finishfield!(F)
                    addtext!(F, s, true)
                end
            else
                addtext!(F, join(value, ' '), true)
            end
        elseif value isa Word                   # the alternative in `${x:-word}`
            expandparts!(F, sh, value, divide)
        elseif value isa String
            p.quoted || !divide || p.kind == :julia ? addtext!(F, value, p.quoted || p.kind == :julia) : addsplit!(F, sh, value)
        end
    end
    return F
end

function addtilde!(F::Fields, sh::Shell, s::String, whole::Bool)
    j = findfirst('/', s)
    user = j ≡ nothing ? s[2:end] : s[2:j-1]
    if (j ≢ nothing || whole) && isempty(user)
        addtext!(F, get(sh.vars, "HOME", "~"), true)
        j ≡ nothing || addtext!(F, s[j:end], false)
    else
        home = j ≢ nothing || whole ? homeof(user) : nothing
        home ≡ nothing ? addtext!(F, s, false) : (addtext!(F, home, true); j ≡ nothing || addtext!(F, s[j:end], false))
    end
end
"The home directory of a user, or `nothing`."
function homeof(user::String)
    isfile("/etc/passwd") && for line ∈ eachline("/etc/passwd")
        f = split(line, ':')
        length(f) > 5 && f[1] == user && return String(f[6])
    end
    return nothing
end

"The words as arguments: divided at blanks, and with patterns replaced by file names."
function expandwords(sh::Shell, words::Vector{Word})
    out = String[]
    for w ∈ words
        F = Fields()
        expandparts!(F, sh, w, true)
        finishfield!(F)
        for (text, mask) ∈ F.done
            if 'f' ∉ sh.options && any(k -> !mask[k] && text[k] ∈ b"*?[", eachindex(text))
                files = globfiles(sh, text, mask)
                isempty(files) ? push!(out, String(text)) : append!(out, files)
            else
                push!(out, String(text))
            end
        end
    end
    return out
end

"A word as one string, as in an assignment."
function expandstring(sh::Shell, w::Word)
    F = Fields()
    expandparts!(F, sh, w, false)
    return String(F.text)
end
function expandpattern(sh::Shell, w::Word)
    F = Fields()
    expandparts!(F, sh, w, false)
    return (F.text, F.mask)
end

"The value of a parameter without its operator; `nothing` if it has none."
function plainparameter(sh::Shell, name::String)
    c = name[1]
    if isdigit(c)
        k = parse(Int, name)
        return k == 0 ? sh.name : k ≤ length(sh.params) ? sh.params[k] : nothing
    elseif name == "@" || name == "*"
        return sh.params
    elseif name == "#"
        return string(length(sh.params))
    elseif name == "?"
        return string(sh.status)
    elseif name == "\$"
        return string(sh.pid)
    elseif name == "!"
        return nothing
    elseif name == "-"
        return join(sort!(collect(sh.options)))
    elseif sh.lookup ≢ nothing
        v = sh.lookup(name)
        v ≡ nothing || return v
    end
    v = get(sh.vars, name, nothing)
    v ≡ nothing && name == "PPID" && return string(getpid())
    v ≡ nothing && name == "RANDOM" && return string(rand(0:32767))
    return v
end

function parameter(sh::Shell, p::Part)
    name = p.text
    v = plainparameter(sh, name)
    op = p.op
    if isempty(op)
        if v ≡ nothing
            sh.strict && isnamestart(codeunit(name, 1)) && throw(UndefVarError(Symbol(name)))
            'u' ∈ sh.options && throw(ShellFailure("$name: parameter not set", 2))
            return ""
        elseif name == "*" && p.quoted
            ifs = get(sh.vars, "IFS", " ")
            return join(v::Vector{String}, isempty(ifs) ? "" : string(first(ifs)))
        elseif v isa Vector{String} && isempty(v)
            return nothing
        end
        return v
    end
    text = v ≡ nothing ? "" : v isa Vector{String} ? join(v, ' ') : v
    isset = v ≢ nothing && !(v isa Vector{String} && isempty(v))
    if op == "length"
        return string(v isa Vector{String} && name ∈ ("@", "*") ? length(v) : charcount(text, false))
    elseif op ∈ (":-", "-", ":=", "=", ":?", "?")
        (startswith(op, ':') ? isset && !isempty(text) : isset) && return v
        if endswith(op, '-')
            return p.word
        elseif endswith(op, '=')
            s = expandstring(sh, p.word)
            sh.vars[name] = s
            return s
        end
        s = isempty(p.word) ? (startswith(op, ':') ? "parameter not set or null" : "parameter not set") : expandstring(sh, p.word)
        throw(ShellFailure("$name: $s", 2))
    elseif op == ":+" || op == "+"
        return (op == ":+" ? isset && !isempty(text) : isset) ? p.word : ""
    elseif op ∈ ("#", "##", "%", "%%")
        pattern, mask = expandpattern(sh, p.word)
        return trimmatch(text, pattern, mask, op)
    elseif op == "/" || op == "//"
        pattern, mask = expandpattern(sh, p.word)
        j = findfirst(k -> pattern[k] == char('/') && !mask[k], eachindex(pattern))
        new = j ≡ nothing ? "" : String(pattern[j+1:end])
        j ≡ nothing || (pattern = pattern[1:j-1]; mask = mask[1:j-1])
        return replacematches(text, pattern, mask, new, op == "//")
    elseif op == ":"
        nums = split(expandstring(sh, p.word), ':')
        n = charcount(text, false)
        from = arithmetic(sh, String(nums[1]))
        from < 0 && (from = max(0, n + from))
        len = length(nums) > 1 ? arithmetic(sh, String(nums[2])) : n
        len < 0 && (len = max(0, n + len - from))
        chars = collect(text)
        return String(chars[clamp(from + 1, 1, n + 1):min(n, from + len)])
    end
    return text
end

"Remove what a pattern matches at the start ( `#` ) or the end ( `%` )."
function trimmatch(s::String, pattern, mask, op::String)
    n = ncodeunits(s)
    cuts = [i for i ∈ 0:n if i == n || isvalid(s, i + 1) || !isvalid(s)]
    op ∈ ("##", "%") && reverse!(cuts)
    for i ∈ cuts
        if op[1] == '#'
            globmatches(pattern, mask, slice(s, 0, i)) && return slice(s, i, n)
        else
            globmatches(pattern, mask, slice(s, i, n)) && return slice(s, 0, i)
        end
    end
    return s
end

function replacematches(s::String, pattern, mask, new::String, all::Bool)
    isempty(pattern) && return s
    n = ncodeunits(s)
    out = IOBuffer()
    i = 0
    while i < n
        j = n
        while j > i && !globmatches(pattern, mask, slice(s, i, j))
            j -= 1
        end
        if j > i
            print(out, new)
            i = j
            all || break
        else
            w = GC.@preserve s charwidth(pointer(s), n, i, false)
            print(out, slice(s, i, i + w))
            i += w
        end
    end
    print(out, slice(s, i, n))
    return String(take!(out))
end

"The output of a command, without the newlines at its end."
function substitution(sh::Shell, n::ShNode)
    child = subshell(sh)
    out = IOBuffer()
    child.fds[2] = out
    sh.status = guarded(child, n)
    data = take!(out)
    k = length(data)
    while k > 0 && data[k] == 0x0a
        k -= 1
    end
    return String(filter!(≠(0x00), resize!(data, k)))
end

"The value of a Julia expression, or the output of the command with that name."
function juliavalue(sh::Shell, p::Part)
    v = sh.exprs[parse(Int, p.text)]
    v isa Undefined || return shelltext(v)
    s = substitution(sh, p.node)
    return p.quoted ? s : String.(split(s))
end
"What stands for the value of an expression that is the text of a command."
struct Undefined
    name::Symbol
end
shelltext(v::AbstractString) = String(v)
shelltext(v::Union{AbstractArray,Tuple,AbstractSet,Base.Generator}) = String[string(x) for x ∈ v]
shelltext(v) = string(v)

# ----------------------------------------------------------------------------
# file name patterns

"Whether the pattern, in which bytes marked in `mask` stand for themselves, matches the whole string."
globmatches(pattern::Vector{UInt8}, mask::Vector{Bool}, s::String) = globmatches(pattern, mask, codeunits(s), 1, 1)
function globmatches(p::Vector{UInt8}, mask::Vector{Bool}, s, i::Int, j::Int)
    np, ns = length(p), length(s)
    while i ≤ np
        c = p[i]
        if mask[i]
            j ≤ ns && s[j] == c || return false
            i += 1; j += 1
        elseif c == char('*')
            while i ≤ np && p[i] == char('*') && !mask[i]
                i += 1
            end
            i > np && return true
            for k ∈ j:ns+1
                globmatches(p, mask, s, i, k) && return true
            end
            return false
        elseif c == char('?')
            j ≤ ns || return false
            j += 1
            while j ≤ ns && s[j] & 0xc0 == 0x80
                j += 1
            end
            i += 1
        elseif c == char('[')
            j ≤ ns || return false
            next, hit, w = globset(p, mask, i, s, j)
            if next == 0                        # not a set
                s[j] == c || return false
                i += 1; j += 1
            else
                hit || return false
                i = next; j += w
            end
        elseif c == char('\\') && i < np
            j ≤ ns && s[j] == p[i+1] || return false
            i += 2; j += 1
        else
            j ≤ ns && s[j] == c || return false
            i += 1; j += 1
        end
    end
    return j == ns + 1
end

function globset(p, mask, i::Int, s, j::Int)
    text = Vector{UInt8}(s)
    x, w = GC.@preserve text decodechar(pointer(text), length(text), j - 1)
    np = length(p)
    k = i + 1
    negate = k ≤ np && (p[k] == char('!') || p[k] == char('^')) && !mask[k]
    negate && (k += 1)
    hit = false
    first = true
    while true
        k ≤ np || return (0, false, w)
        p[k] == char(']') && !mask[k] && !first && break
        first = false
        if p[k] == char('[') && k < np && p[k+1] == char(':') && !mask[k]
            z = findnext(==(char(']')), p, k)
            z ≡ nothing && return (0, false, w)
            bit = classbit(String(p[k+2:z-2]))
            bit ≠ 0 && charclass(x) & bit ≠ 0 && (hit = true)
            k = z + 1
            continue
        end
        lo, len = GC.@preserve p decodechar(pointer(p), np, k - 1)
        k += len
        hi = lo
        if k < np && p[k] == char('-') && !mask[k] && !(p[k+1] == char(']') && !mask[k+1])
            hi, len = GC.@preserve p decodechar(pointer(p), np, k)
            k += 1 + len
        end
        lo ≤ x ≤ hi && (hit = true)
    end
    return (k + 1, hit ≠ negate, w)
end

"The files whose names match, sorted; none if there is no match."
function globfiles(sh::Shell, text::Vector{UInt8}, mask::Vector{Bool})
    pieces = Tuple{Vector{UInt8},Vector{Bool}}[]
    a = 1
    for k ∈ 1:length(text)+1
        if k > length(text) || text[k] == char('/')
            push!(pieces, (text[a:k-1], mask[a:k-1]))
            a = k + 1
        end
    end
    found = [""]
    if isempty(pieces[1][1])
        found = ["/"]
        popfirst!(pieces)
    end
    base = isempty(sh.dir) ? "." : sh.dir
    for (j, (p, m)) ∈ enumerate(pieces)
        next = String[]
        last = j == length(pieces)
        for dir ∈ found
            if !any(k -> !m[k] && p[k] ∈ b"*?[", eachindex(p))
                path = dir * String(copy(p))
                full = isabspath(path) ? path : joinpath(base, path)
                (isempty(p) ? isdir(full) : ispath(full)) && push!(next, last ? path : path * "/")
                continue
            end
            names = try readdir(isempty(dir) ? base : isabspath(dir) ? dir : joinpath(base, dir)) catch; String[] end
            for name ∈ sort!(names)
                startswith(name, '.') && !(p[1] == char('.')) && continue
                globmatches(p, m, name) || continue
                path = dir * name
                last || isdir(isabspath(path) ? path : joinpath(base, path)) || continue
                push!(next, last ? path : path * "/")
            end
        end
        found = next
    end
    return found
end

# ----------------------------------------------------------------------------
# arithmetic

"The value of an expression in `\$((...))`."
function arithmetic(sh::Shell, text::String)::Int
    tokens = [String(m.match) for m ∈ eachmatch(r"0[xX][0-9a-fA-F]+|\d+|[A-Za-z_]\w*|<<=|>>=|&&|\|\||<<|>>|[-+*/%&|^=!<>]=|\+\+|--|[-+*/%&|^=!<>~?:(),]|\S", text)]
    isempty(tokens) && return 0
    i = 1
    peek() = i ≤ length(tokens) ? tokens[i] : ""
    take() = (i += 1; tokens[i-1])
    bad() = throw(ShellFailure("arithmetic expression: syntax error: \"$text\"", 2))
    value(name) = (v = plainparameter(sh, name); s = v isa String ? strip(v) : ""; isempty(s) ? 0 : something(tonumber(s), 0))
    function tonumber(s)
        s = String(s)
        startswith(lowercase(s), "0x") && return tryparse(Int, s[3:end]; base = 16)
        length(s) > 1 && s[1] == '0' && all(isdigit, s) && return tryparse(Int, s; base = 8)
        return tryparse(Int, s)
    end
    levels = (("||",), ("&&",), ("|",), ("^",), ("&",), ("==", "!="), ("<", "<=", ">", ">="), ("<<", ">>"), ("+", "-"), ("*", "/", "%"))
    function apply(op, x, y)
        op == "||" && return Int(x ≠ 0 || y ≠ 0)
        op == "&&" && return Int(x ≠ 0 && y ≠ 0)
        op ∈ ("/", "%") && y == 0 && throw(ShellFailure("arithmetic expression: division by zero: \"$text\"", 2))
        return op == "|" ? x | y : op == "^" ? x ⊻ y : op == "&" ? x & y : op == "==" ? Int(x == y) : op == "!=" ? Int(x ≠ y) :
               op == "<" ? Int(x < y) : op == "<=" ? Int(x ≤ y) : op == ">" ? Int(x > y) : op == ">=" ? Int(x ≥ y) :
               op == "<<" ? x << (y & 63) : op == ">>" ? x >> (y & 63) : op == "+" ? x + y : op == "-" ? x - y :
               op == "*" ? x * y : op == "/" ? div(x, y) : rem(x, y)
    end
    function primary()
        t = peek()
        isempty(t) && bad()
        take()
        t == "(" && (x = comma(); peek() == ")" ? take() : bad(); return x)
        t == "-" && return -primary()
        t == "+" && return primary()
        t == "!" && return Int(primary() == 0)
        t == "~" && return ~primary()
        if t == "++" || t == "--"
            name = take()
            x = value(name) + (t == "++" ? 1 : -1)
            sh.vars[name] = string(x)
            return x
        end
        isdigit(t[1]) && return something(tonumber(t), 0)
        (isletter(t[1]) || t[1] == '_') || bad()
        x = value(t)
        if peek() == "++" || peek() == "--"
            sh.vars[t] = string(x + (take() == "++" ? 1 : -1))
        end
        return x
    end
    function binary(level)
        level > length(levels) && return primary()
        x = binary(level + 1)
        while peek() ∈ levels[level]
            op = take()
            x = apply(op, x, binary(level + 1))
        end
        return x
    end
    function conditional()
        x = binary(1)
        peek() == "?" || return x
        take()
        a = comma()
        peek() == ":" ? take() : bad()
        b = conditional()
        return x ≠ 0 ? a : b
    end
    function assignment()
        if i < length(tokens) && occursin(r"^[A-Za-z_]", tokens[i]) && occursin(r"^([-+*/%&|^]|<<|>>)?=$", tokens[i+1])
            name = take()
            op = take()
            y = assignment()
            x = op == "=" ? y : apply(op[1:end-1], value(name), y)
            sh.vars[name] = string(x)
            return x
        end
        return conditional()
    end
    function comma()
        x = assignment()
        while peek() == ","
            take()
            x = assignment()
        end
        return x
    end
    result = comma()
    i > length(tokens) || bad()
    return result
end

# ----------------------------------------------------------------------------
# commands of an awk program

mutable struct Job
    const command::String
    task::Any
    status::Int
end

"The environment of a command: `ENVIRON` with the changes that the program made."
function environment(I::Interp{N}) where {N}
    I.opts.traditional && return I.world.env
    v = I.special[S_ENVIRON].val
    v.tag == T_ARRAY || return I.world.env
    A = v.obj::AwkArray{N}
    env = Dict{String,String}()
    for k ∈ indices(A)
        key = tostr(I, k)
        x = getelement(A, key)
        x.tag == T_ARRAY || (env[key] = tostr(I, x))
    end
    for name ∈ ("AWKPATH", "AWKLIBPATH")        # added by awk itself
        haskey(I.world.env, name) || delete!(env, name)
    end
    return env
end

function startcommand(I::Interp, command::String, in, out; terminal = nothing)
    W = World(in, out, I.world.stderr, I.world.dir, environment(I), terminal)
    job = Job(command, nothing, 0)
    job.task = @async try
        job.status = runshell(command, W)
    finally
        in isa MemPipe && closeread!(in)
        out isa MemPipe && closewrite!(out)
    end
    return job
end

"Wait for the end of a command; returns its status as `close` and `system` do."
function waitcommand(job::Job)
    try
        wait(job.task)
    catch e
        e isa TaskFailedException ? throw(e.task.exception) : rethrow()
    end
    return job.status
end
