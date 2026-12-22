# From tokens to a syntax tree. Each function returns with the token after what it
# parsed as the current one.

node(P::Parser, kind::Symbol, kids...; text::String = "", n::Int = 0, line::Int = P.tokline, note = nothing) =
    Ast(kind, isempty(kids) ? NOKIDS : Ast[kids...], text, n, line, P.src, note)

expect!(P::Parser, tok::Symbol) = P.tok == tok ? advance!(P) : syntaxerror(P)

"Skip newlines; the result is the comment among them, if it is kept."
function skipnl!(P::Parser)
    note = nothing
    while P.tok == :newline
        c = P.note
        if c ≢ nothing
            note ≡ nothing ? (note = c) : note.own ? joinnotes!(note, c) : (note.next = c)
        end
        advance!(P)
    end
    return note
end

# Where comments go in a listing, and which of them get lost, is as with gawk.

"Make one comment of a comment and the one below it."
function onenote!(a::Note)
    a.next ≡ nothing && return a
    a.text = string(a.text, "\n", a.next.text)
    a.own = true
    a.next = nothing
    return a
end

"Make one comment of two, when there are two."
function joinnotes!(a::Note, b::Note)
    onenote!(a).text *= onenote!(b).text
    a.own = true
    return a
end
joinnotes!(a::Note, ::Nothing) = a
joinnotes!(::Nothing, b::Union{Nothing,Note}) = b

"A comment as an item among statements."
remark(P::Parser, note::Note) = node(P, :comment; note)
"A statement that does nothing, where that makes a difference for the comments around it."
nothingness(P::Parser) = node(P, :noop)

"The statement `s` with a comment behind it, or in front of it."
notebehind(P::Parser, s::Ast, note::Union{Nothing,Note}) =
    note ≡ nothing ? s : Ast(:block, Ast[s, remark(P, note)], "", 0, s.line, s.src)
notebefore(P::Parser, s::Ast, note::Union{Nothing,Note}) =
    note ≡ nothing ? s : Ast(:block, Ast[remark(P, note), s.kind == :block && isempty(s.kids) ? nothingness(P) : s], "", 0, s.line, s.src)

"Drop the parentheses around an expression."
bare(e::Ast) = e.kind == :paren ? bare(e.kids[1]) : e

isregex(e::Ast) = bare(e).kind == :regex

# ----------------------------------------------------------------------------
# expressions

const RELOPS = (:lt, :le, :eq, :ne, :gt, :ge)
isvariable(e::Ast) = e.kind ∈ (:var, :local, :index, :field, :fieldinc)

"An expression. In a print statement outside parentheses, `>` and `|` do not belong to it."
function parseexp(P::Parser)
    c = parseor(P)
    P.tok == :question || return c
    line, first = P.tokline, P.note
    advance!(P)
    a = parseexp(P)
    P.tok == :colon || syntaxerror(P)
    P.ternaries -= 1
    note = P.note
    advance!(P)
    b = parseexp(P)
    e = node(P, :cond, c, a, b; line, note)
    first ≡ nothing || push!(e.kids, remark(P, first))
    return e
end

function parseor(P::Parser)
    a = parseand(P)
    while P.tok == :or
        line, note = P.tokline, P.note
        advance!(P)
        a = node(P, :or, a, parseand(P); line, note)
    end
    return a
end

function parseand(P::Parser)
    a = parsein(P)
    while P.tok == :and
        line, note = P.tokline, P.note
        advance!(P)
        a = node(P, :and, a, parsein(P); line, note)
    end
    return a
end

function parsein(P::Parser)
    a = parsematch(P)
    while P.tok == :in
        line = P.tokline
        P.opts.lintold && lint(P, line, "old awk does not support the keyword `in' except after `for'")
        advance!(P)
        a = node(P, :in, arrayname(P), a; line)
    end
    return a
end

"The array after `in`: a name, possibly with subscripts."
function arrayname(P::Parser)
    P.tok == :name || syntaxerror(P)
    return simplevariable(P)
end

function parsematch(P::Parser)
    a = parserelation(P)
    while P.tok == :match || P.tok == :nomatch
        kind = P.tok; line = P.tokline
        isregex(a) && P.diag(:warning, srcname(P), P.tokline, "regular expression on left of `~' or `!~' operator")
        advance!(P)
        b = P.tok == :at ? typedregex(P) : parserelation(P)
        a = node(P, kind, a, b; line)
    end
    return a
end

function typedregex(P::Parser)
    from = P.tokpos
    byteat(P, from + 1) == UInt8('/') || return parserelation(P)
    P.tokline = P.line
    text = lexregex!(P, from + 2)
    checkregex(P, text)
    line = P.tokline
    advance!(P)
    return node(P, :tregex; text, line)
end

outputop(P::Parser) = P.inprint && P.depth == 0

function parserelation(P::Parser)
    a = parseoperand(P)
    isrel(t) = t ∈ RELOPS && !(t == :gt && outputop(P))
    isrel(P.tok) || return a
    kind = P.tok; line = P.tokline
    advance!(P)
    b = parseoperand(P)
    P.opts.lint && b.kind == :regex && lint(P, line, "regular expression on right of comparison")
    isrel(P.tok) && syntaxerror(P)
    return node(P, kind, a, b; line)
end

"An operand of the operators above: an assignment, or arithmetic and concatenation."
function parseoperand(P::Parser)
    first = parseprimary(P)
    if isvariable(first)
        t = P.tok
        if t == :assign || t == :opassign || t == :diveq
            line = P.tokline
            op = P.val
            advance!(P)
            if t == :assign && P.tok == :at && byteat(P, P.tokpos + 1) == UInt8('/')
                rhs = typedregex(P)
            else
                rhs = parseexp(P)
            end
            first.kind == :fieldinc && syntaxerror(P, "cannot assign a value to the result of a field post-increment expression")
            P.opts.lint && rhs.kind == :regex && lint(P, line, "regular expression on right of assignment")
            return t == :assign ? node(P, :assign, first, rhs; line) : node(P, :opassign, first, rhs; text = op, line)
        end
    end
    return parseconcat(P, first)
end

"Whether the token can start an expression that is concatenated to what precedes it."
startsoperand(t::Symbol) = t ∈ (:name, :funcname, :builtin, :length, :num, :str, :intl, :dollar, :not, :lparen,
                                :incr, :decr, :getline, :at, :diveq)

function parseconcat(P::Parser, first::Ast)
    left = parsearith(P, first, 1)
    parts = Ast[left]
    joined() = length(parts) == 1 ? parts[1] : Ast(:concat, parts, "", 0, parts[1].line, P.src)
    while true
        t = P.tok
        if (t == :pipe || t == :coproc) && !outputop(P)
            line = P.tokline
            advance!(P)
            P.tok == :getline || syntaxerror(P)
            advance!(P)
            cmd = joined()
            v = optvariable(P)
            kind = t == :pipe ? :getpipe : :getcoproc
            g = v ≡ nothing ? node(P, kind, cmd; line) : node(P, kind, cmd, v; line)
            parts = Ast[parsearith(P, g, 1)]
        elseif startsoperand(t)
            push!(parts, parsearith(P, parseprimary(P), 1))
        else
            return joined()
        end
    end
end

precedence(t::Symbol) = t == :plus || t == :minus ? 1 : t == :star || t == :slash || t == :percent || t == :diveq ? 2 :
                        t == :caret ? 4 : 0
const ARITH = Dict(:plus => :add, :minus => :sub, :star => :mul, :slash => :div, :percent => :mod, :caret => :pow)

"Binary operators of precedence `least` and up, with `left` already parsed."
function parsearith(P::Parser, left::Ast, least::Int)
    while true
        t = P.tok
        t == :diveq && return left
        p = precedence(t)
        (p == 0 || p < least) && return left
        line = P.tokline
        advance!(P)
        right = parsearith(P, parseprimary(P), p == 4 ? 4 : p + 1)
        if (t == :slash || t == :percent) && iszero(something(knownvalue(P, right), 1))
            seterror!(P, P.line, t == :slash ? "division by zero attempted" : "division by zero attempted in `%'")
        end
        left = node(P, ARITH[t], left, right; line)
    end
end

"Whether constants are combined before the program runs."
folds(P::Parser) = P.opts.optimize && !P.opts.pretty && !P.opts.profile

"The value of an operand that is a constant without parentheses, else `nothing`."
function knownvalue(P::Parser, e::Ast)
    if e.kind == :num
        P.opts.bignum && any(c -> c ∈ e.text, ".eE") && !startswith(e.text, r"0[xX]") && return nothing
        return constvalue(e)
    elseif e.kind == :neg
        x = knownvalue(P, e.kids[1])
        return x ≡ nothing ? nothing : -x
    elseif e.kind == :pos && (P.opts.pretty || P.opts.profile)
        return knownvalue(P, e.kids[1])     # for a listing the sign belongs to the number
    elseif e.kind == :not && folds(P)
        k = e.kids[1]
        k.kind == :str && return Float64(isempty(k.text))
        P.opts.bignum && k.kind ≠ :not && return nothing
        x = knownvalue(P, k)
        return x ≡ nothing ? nothing : Float64(iszero(x))
    elseif e.kind == :pow && folds(P) && !P.opts.bignum
        x, y = knownvalue(P, e.kids[1]), knownvalue(P, e.kids[2])
        return x ≡ nothing || y ≡ nothing ? nothing : power(x, y)
    end
    return nothing
end

"Double value of a numeric constant, for checks while parsing."
function constvalue(e::Ast)
    s = e.text
    x = GC.@preserve s begin
        p = pointer(s); n = ncodeunits(s)
        i = startswith(s, r"[-+]") ? 1 : 0              # after `case`
        numberbase(p, i, n) == 10 ? decimalvalue(p, i, n) : nondecimal(p, i, n)[1]
    end
    return startswith(s, '-') ? -x : x
end

function parseprimary(P::Parser)
    t = P.tok
    line = P.tokline
    if t == :num
        e = node(P, :num; text = P.val, n = P.opts.traditional ? 1 : 0)
        advance!(P)
        return e
    elseif t == :str || t == :intl
        e = node(P, t; text = P.val)
        advance!(P)
        return e
    elseif t == :name
        return postfix(P, simplevariable(P))
    elseif t == :dollar
        return postfix(P, fieldref(P))
    elseif t == :funcname
        return callexp(P, false)
    elseif t == :lparen
        return parenexp(P)
    elseif t == :minus || t == :plus || t == :not
        advance!(P)
        x = parsearith(P, parseprimary(P), 4)
        if t == :not
            return isregex(x) ? node(P, :notmatchrec, bare(x); line) : node(P, :not, x; line)
        end
        return node(P, t == :minus ? :neg : :pos, x; line)
    elseif t == :incr || t == :decr
        advance!(P)
        P.tok == :name || P.tok == :dollar || syntaxerror(P)
        v = P.tok == :name ? simplevariable(P) : fieldref(P)
        v.kind == :fieldinc && syntaxerror(P, "cannot assign a value to the result of a field post-increment expression"; pos = P.lastpos)
        return node(P, t == :incr ? :preinc : :predec, v; line)
    elseif t == :builtin
        return builtinexp(P)
    elseif t == :length
        advance!(P)
        P.tok == :lparen && return builtincall(P, "length", line)
        P.opts.lint && lintonce(P, :length, line, "call of `length' without parentheses is not portable")
        return node(P, :builtin; text = "length", line)
    elseif t == :slash || t == :diveq
        text = lexregex!(P, P.tokpos + 1)
        P.opts.lint && lintcomment(P, text)
        checkregex(P, text)
        advance!(P)
        return node(P, :regex; text, line)
    elseif t == :getline
        advance!(P)
        v = optvariable(P)
        if P.tok == :lt
            advance!(P)
            file = parsearith(P, parseprimary(P), 1)
            return v ≡ nothing ? node(P, :getfile, file; line) : node(P, :getfile, file, v; line)
        end
        !P.infunc && P.rulekind ∈ (:beginfile, :endfile) &&
            seterror!(P, line, "non-redirected `getline' invalid inside `$(ruletitle(P.rulekind))' rule")
        P.opts.lint && P.rulekind == :end && !P.infunc &&
            lint(P, line, "non-redirected `getline' undefined inside END action")
        return v ≡ nothing ? node(P, :getline; line) : node(P, :getline, v; line)
    elseif t == :at
        advance!(P)
        P.tok == :funcname || syntaxerror(P; pos = P.tok == :slash ? P.tokpos - 1 : P.tokpos)
        return callexp(P, true)
    end
    syntaxerror(P)
end

"Warn about a regular expression that looks like a comment."
function lintcomment(P::Parser, text::String)
    if isempty(text)
        lint(P, P.line, "regexp constant `//' looks like a C++ comment, but is not")
    elseif startswith(text, '*') && endswith(text, '*')
        lint(P, P.line, "regexp constant `/$text/' looks like a C comment, but is not")
    end
end

"Compile a constant expression once to report its errors and warnings."
function checkregex(P::Parser, text::String)
    o = P.opts
    try
        re = AwkRegex(text; bytemode = o.bytemode, gnu = !o.traditional, intervals = o.intervals,
                      literalescapes = o.traditional && !o.posix)
        append!(P.warnings, re.warnings)
        flushwarnings!(P, P.tokline)
    catch e
        e isa RegexError || rethrow()
        seterror!(P, P.tokline, "$(e.msg): /$text/")
        throw(AwkSyntaxError(1))            # nothing behind it is looked at
    end
end

"`x++` and `x--`."
function postfix(P::Parser, v::Ast)
    v.kind == :fieldinc && return v
    (P.tok == :incr || P.tok == :decr) || return v
    kind = P.tok == :incr ? :postinc : :postdec
    e = node(P, kind, v)
    advance!(P)
    return e
end

function simplevariable(P::Parser)
    name = P.val
    line = P.tokline
    k = findfirst(==(name), P.params)
    if k ≡ nothing
        if isfunction(P, name)
            seterror!(P, line, "function `$name' called with space between name and `(',\nor used as a variable or an array")
        else
            notevariable!(P, name, line)
        end
        v = node(P, :var; text = name)
    else
        v = node(P, :local; text = name, n = k)
    end
    advance!(P)
    P.tok == :lbracket || return v
    while P.tok == :lbracket
        depth = P.depth
        P.depth += 1
        advance!(P)
        P.tok == :rbracket && syntaxerror(P)
        subs = explist(P)
        P.tok == :rbracket || syntaxerror(P)
        P.depth = depth
        again = P.aftersub              # another subscript follows without a blank
        again && P.opts.traditional && fatal!(P, P.tokline, "multidimensional arrays are a gawk extension")
        v = Ast(:index, pushfirst!(subs, v), name, 0, line, P.src)
        advance!(P)
        again || break
    end
    return v
end

"`\$` and the operand that gives the number of the field, with `++` or `--` after it."
function fieldref(P::Parser)
    line = P.tokline
    advance!(P)
    t = P.tok
    x = if t == :dollar
        fieldref(P)
    elseif t == :name
        simplevariable(P)
    elseif t == :getline
        syntaxerror(P)
    else
        parseprimary(P)
    end
    f = node(P, :field, x; line)
    if P.tok == :incr || P.tok == :decr
        kind = P.tok == :incr ? 1 : 2
        advance!(P)
        return node(P, :fieldinc, f; n = kind, line)
    end
    return f
end

"The variable that a `getline` may set."
function optvariable(P::Parser)
    P.tok == :name && return simplevariable(P)
    P.tok == :dollar || return nothing
    v = fieldref(P)
    if v.kind == :fieldinc
        P.tok == :incr || P.tok == :decr ? parseprimary(P) : nothing
        syntaxerror(P, "cannot assign a value to the result of a field post-increment expression"; pos = P.lastpos)
    end
    return v
end

"Expressions separated by commas; a typed regular expression is allowed."
function explist(P::Parser)
    list = Ast[]
    while true
        push!(list, P.tok == :at && byteat(P, P.tokpos + 1) == UInt8('/') ? typedregex(P) : parseexp(P))
        P.tok == :comma || return list
        advance!(P)
        note = skipnl!(P)
        if note ≢ nothing && list[end].kind ∈ (:and, :or, :cond)        # their notes go with the operator
            list[end] = node(P, :noted, list[end]; note)
        elseif note ≢ nothing
            list[end].note = note
        end
    end
end

function parenexp(P::Parser)
    line = P.tokline
    start = P.inprint && P.depth == 0
    P.depth += 1
    advance!(P)
    list = explist(P)
    P.tok == :rparen || syntaxerror(P)
    P.depth -= 1
    advance!(P)
    length(list) == 1 && return node(P, :paren, list[1]; line)
    if P.tok == :in
        if P.opts.lintold
            P.diag(:warning, srcname(P), P.tokline, "old awk does not support the keyword `in' except after `for'")
            lint(P, P.tokline, "old awk does not support multidimensional arrays")
        end
        advance!(P)
        return Ast(:in, pushfirst!(list, arrayname(P)), "", 1, line, P.src)
    end
    start && P.tok ∈ (:newline, :semi, :rbrace, :eof, :gt, :append, :pipe, :coproc) || syntaxerror(P)
    return Ast(:group, list, "", 0, line, P.src)        # `print (a, b) > "file"`
end

function arguments(P::Parser)
    P.depth += 1
    advance!(P)
    args = P.tok == :rparen ? Ast[] : explist(P)
    P.tok == :rparen || syntaxerror(P)
    P.depth -= 1
    return args
end

function callexp(P::Parser, indirect::Bool)
    name = P.val
    line = P.tokline
    advance!(P)
    args = arguments(P)
    checkarguments(P, args)
    if indirect
        P.opts.lintext && lintonce(P, :indirect, P.line, "indirect function calls are a gawk extension")
        k = findfirst(==(name), P.params)
        k ≡ nothing && notevariable!(P, name, line)
        e = Ast(:indirect, args, name, something(k, 0), line, P.src)
    else
        name ∈ P.params || (haskey(P.vars, name) && !isfunction(P, name)) || name ∈ SPECIALSET ?
            seterror!(P, line, "attempt to use non-function `$name' in function call") : push!(P.calls, (name, line, P.src))
        e = Ast(:call, args, name, 0, line, P.src)
    end
    advance!(P)
    return e
end

isfunction(P::Parser, name::String) = haskey(P.prog.funcs, name) || (P.infunc && P.funcname == name) || haskey(P.library, name)

"Take note of the first use of a global variable."
function notevariable!(P::Parser, name::String, line::Int)
    haskey(P.vars, name) && return
    P.vars[name] = (line, P.src)
    push!(P.prog.globals, name)
end

"A regular expression as the argument of a function of the program is a comparison with `\$0`."
function checkarguments(P::Parser, args::Vector{Ast})
    for (k, a) ∈ enumerate(args)
        a.kind == :regex && P.diag(:warning, srcname(P), a.line, "regexp constant for parameter #$k yields boolean value")
    end
end

function builtinexp(P::Parser)
    name = P.val
    line = P.tokline
    advance!(P)
    P.tok == :lparen || syntaxerror(P)
    return builtincall(P, name, line)
end

function builtincall(P::Parser, name::String, line::Int)
    args = arguments(P)
    lo, hi = BUILTINS[name]
    lo ≤ length(args) ≤ hi || syntaxerror(P, "$(length(args)) is invalid as number of arguments for $name")
    n = length(args)
    if name == "sub" || name == "gsub"
        n == 3 && checktarget(P, name, args[3])
    elseif P.opts.lintext && ((name == "match" && n == 3) || (name == "close" && n == 2))
        lintonce(P, Symbol(name), P.line, name == "match" ? "match: third argument is a gawk extension" :
                                                             "close: second argument is a gawk extension")
    end
    P.opts.genpot && name ∈ ("dcgettext", "dcngettext") && notetranslation!(P, name, args)
    e = Ast(:builtin, args, name, 0, line, P.src)
    advance!(P)
    return e
end

"Option `-g`: note constant strings that are given to `dcgettext` or `dcngettext`."
function notetranslation!(P::Parser, name::String, args::Vector{Ast})
    texts = args[1:(name == "dcgettext" ? 1 : 2)]
    constant(x) = x.kind == :str ? x.text : x.kind == :concat && all(y -> y.kind == :str, x.kids) ? join(y.text for y ∈ x.kids) : nothing
    if any(x -> x.kind == :intl, texts)
        all(x -> x.kind == :intl || constant(x) ≢ nothing, texts) || return
        P.diag("warning", srcname(P), P.line, "use of $name($(join(("_\"...\"" for _ ∈ texts), ", "))) is incorrect: remove leading underscore")
    elseif all(x -> constant(x) ≢ nothing, texts)
        push!(P.prog.strings, (srcname(P), P.line, constant(texts[1]), length(texts) > 1 ? constant(texts[2]) : nothing))
    end
    return
end

"The third argument of `sub` and `gsub` must be something that can be assigned to, or a constant."
function checktarget(P::Parser, name::String, x::Ast)
    if isconstant(x)
        P.opts.lint && lint(P, P.line, "$name: string literal as last argument of substitute has no effect")
    elseif !isvariable(x) || x.kind == :fieldinc
        syntaxerror(P, "$name third parameter is not a changeable object")
    end
end
isconstant(x::Ast) = x.kind ∈ (:num, :str, :intl) || (x.kind ∈ CONSTANTOPS && all(isconstant, x.kids))
const CONSTANTOPS = (:neg, :pos, :not, :add, :sub, :mul, :div, :mod, :pow, :concat)

# ----------------------------------------------------------------------------
# statements

"""
The end of a simple statement: a newline, `;`, or what closes the block. Returns the comment
that follows, as do other functions that go past the end of something.
"""
function endstatement!(P::Parser)
    t = P.tok
    if t == :semi
        advance!(P)
    elseif t ≠ :newline
        t == :rbrace || t == :eof || syntaxerror(P)
        return nothing
    end
    return skipnl!(P)
end

"A block, up to its `}`."
function block(P::Parser)
    line = P.tokline
    expect!(P, :lbrace)
    list = Ast[]
    note = skipnl!(P)
    if note ≢ nothing
        push!(list, remark(P, note))
        note.next ≡ nothing || push!(list, remark(P, note.next))
        note.next = nothing
    end
    statements!(P, list, (:rbrace,))
    return Ast(:block, list, "", 0, line, P.src)
end

"Statements up to one of the tokens `stop`."
function statements!(P::Parser, list::Vector{Ast}, stop)
    empty = true
    while true
        skipnl!(P)
        P.tok ∈ stop && break
        P.tok == :eof && syntaxerror(P)
        if P.tok == :semi
            advance!(P)
            note = skipnl!(P)
            note ≡ nothing && continue
            push!(list, nothingness(P), remark(P, onenote!(note)))
        else
            s = statement(P)
            P.opts.lint && s.kind == :expr && noeffect(s.kids[1]) && lint(P, s.kids[1].line, "statement has no effect")
            push!(list, s)
            if P.trailing ≢ nothing
                push!(list, remark(P, P.trailing))
                P.trailing = nothing
            end
        end
        empty = false
    end
    empty && P.prog.remarks.keep && push!(list, nothingness(P))
    return list
end

"Whether an expression does nothing, as far as can be told without looking into functions."
function noeffect(e::Ast)
    k = e.kind
    if k == :var
        return e.text ∉ ("NF", "NR", "FNR")
    elseif k == :index || k == :in
        return e.kids[1].kind ≠ :index && all(noeffect, @view e.kids[2:end])
    end
    return k ∈ (:num, :str, :intl, :local, :regex) || (k ∈ IDLEOPS && all(noeffect, e.kids))
end
const IDLEOPS = (:add, :sub, :mul, :div, :mod, :pow, :neg, :not, :notmatchrec, :and, :or, :lt, :le, :eq, :ne, :gt, :ge,
                 :match, :nomatch, :concat, :field)

function closeblock!(P::Parser)
    advance!(P)
    return skipnl!(P)
end

"The statement controlled by `if`, `while` and so on, after the comment in front of it."
function body(P::Parser)
    note = skipnl!(P)
    P.tok == :eof && syntaxerror(P)
    return note, statement(P)
end

"The statement `;`, which is dropped unless a comment follows."
function emptystatement(P::Parser)
    line = P.tokline
    advance!(P)
    note = skipnl!(P)
    note ≡ nothing || return Ast(:block, Ast[nothingness(P), remark(P, onenote!(note))], "", 0, line, P.src)
    return Ast(:block, Ast[], "", 1, line, P.src)
end

function condition(P::Parser)
    P.tok == :lparen || syntaxerror(P)
    advance!(P)
    e = parseexp(P)
    P.tok == :rparen || syntaxerror(P)
    advance!(P)
    return e
end

function statement(P::Parser)
    t = P.tok
    line = P.tokline
    if t == :lbrace
        b = block(P)
        P.trailing = closeblock!(P)
        return b
    elseif t == :if
        advance!(P)
        c = condition(P)
        note, a = body(P)
        P.tok == :else || return node(P, :if, c, a; line, note)
        advance!(P)
        behind, b = body(P)
        behind ≡ nothing || (b = Ast(:block, Ast[b], "", 0, b.line, b.src, behind))
        return node(P, :if, c, a, b; line, note)
    elseif t == :while
        advance!(P)
        c = condition(P)
        note, b = body(P)
        note ≡ nothing || (note.own = true)
        P.loops -= 1
        return node(P, :while, c, notebefore(P, b, note); line)
    elseif t == :do
        advance!(P)
        note, b = body(P)
        P.tok == :while || syntaxerror(P)
        advance!(P)
        c = condition(P)
        P.loops -= 2                            # both words count
        s = node(P, :do, notebefore(P, b, note), c; line)
        if P.tok == :semi
            e = emptystatement(P)
            isempty(e.kids) || (s = Ast(:block, Ast[s, e], "", 0, line, P.src))
        else
            s.note = skipnl!(P)
        end
        return s
    elseif t == :for
        return forstatement(P)
    elseif t == :switch && !P.opts.traditional
        return switchstatement(P)
    elseif t == :semi
        return emptystatement(P)
    elseif t == :break || t == :continue
        advance!(P)
        s = node(P, t; line)
        note = endstatement!(P)
        checkjump(P, t, line)
        return notebehind(P, s, note)
    elseif t == :next || t == :nextfile
        advance!(P)
        k = P.rulekind
        if !P.infunc && (k == :begin || k == :end || k == :endfile || (k == :beginfile && t == :next))
            seterror!(P, line, "`$t' used in $(ruletitle(k)) action")
        end
        s = node(P, t; line)
    elseif t == :exit || t == :return
        t == :return && !P.infunc && syntaxerror(P, "`return' used outside function context")
        advance!(P)
        s = P.tok ∈ (:newline, :semi, :rbrace, :eof) ? node(P, t; line) :
            node(P, t, P.tok == :at && byteat(P, P.tokpos + 1) == UInt8('/') ? typedregex(P) : parseexp(P); line)
    else
        s = simplestatement(P)
    end
    return notebehind(P, s, endstatement!(P))
end

ruletitle(k::Symbol) = k == :begin ? "BEGIN" : k == :end ? "END" : k == :beginfile ? "BEGINFILE" : k == :endfile ? "ENDFILE" : "Rule"

function simplestatement(P::Parser)
    t = P.tok
    line = P.tokline
    if t == :print || t == :printf
        return printstatement(P)
    elseif t == :delete
        advance!(P)
        if P.tok == :lparen
            advance!(P)
            P.tok == :name || syntaxerror(P)
            v = simplevariable(P)
            v.kind == :index && syntaxerror(P)
            expect!(P, :rparen)
            text = "`delete(array)' is a non-portable tawk extension"
            P.opts.lint && lintonce(P, :tawkdelete, line, text)
            P.opts.traditional && seterror!(P, line, text)
            return node(P, :deleteall, v; line)
        end
        P.tok == :name || syntaxerror(P)
        v = simplevariable(P)
        for name ∈ ("SYMTAB", "FUNCTAB")
            v.text == name && fatal!(P, P.line, "`delete' is not allowed with $name")
        end
        return node(P, v.kind == :index ? :delete : :deleteall, v; line)
    end
    return node(P, :expr, parseexp(P); line)
end

function printstatement(P::Parser)
    kind = P.tok
    line = P.tokline
    saveprint, savedepth = P.inprint, P.depth
    P.inprint = true; P.depth = 0
    advance!(P)
    args = P.tok ∈ (:newline, :semi, :rbrace, :eof, :gt, :append, :pipe, :coproc) ? Ast[] : explist(P)
    if length(args) == 1 && args[1].kind == :group
        args = args[1].kids
    elseif any(a -> a.kind == :group, args)
        syntaxerror(P)
    end
    P.inprint = false
    if P.opts.lint && kind == :print && isempty(args) && !P.infunc && P.rulekind ∈ (:begin, :end)
        lintonce(P, :plainprint, line, "plain `print' in BEGIN or END rule should probably be `print \"\"'")
    end
    redirect = 0
    if P.tok ∈ (:gt, :append, :pipe, :coproc)
        redirect = P.tok == :gt ? 1 : P.tok == :append ? 2 : P.tok == :pipe ? 3 : 4
        advance!(P)
        target = parseconcat(P, parseprimary(P))
        redirect == 4 && target.kind == :getcoproc && syntaxerror(P, "multistage two-way pipelines don't work")
        P.opts.lint && redirect == 1 && target.kind == :concat &&
            lint(P, P.line, "concatenation as I/O `>' redirection target is ambiguous")
        args = pushfirst!(copy(args), target)
    end
    P.inprint, P.depth = saveprint, savedepth
    return Ast(kind, args, "", redirect, line, P.src)
end

function forstatement(P::Parser)
    line = P.tokline
    advance!(P)
    P.tok == :lparen || syntaxerror(P)
    advance!(P)
    if P.tok == :name && isforin(P)
        v = simplevariable(P)
        advance!(P)
        a = arrayname(P)
        while P.tok == :lbracket                # an array within an array
            advance!(P)
            subs = explist(P)
            expect!(P, :rbracket)
            a = Ast(:index, pushfirst!(subs, a), a.text, 0, line, P.src)
        end
        expect!(P, :rparen)
        note, b = body(P)
        note ≡ nothing || onenote!(note)
        P.loops -= 1
        return node(P, :forin, v, a, notebefore(P, b, note); line)
    end
    none = Ast(:none, NOKIDS, "", 0, line, P.src)
    first = P.tok == :semi ? none : simplestatement(P)
    expect!(P, :semi)
    note1 = skipnl!(P)
    cond = P.tok == :semi ? none : parseexp(P)
    expect!(P, :semi)
    note2 = skipnl!(P)
    last = P.tok == :rparen ? none : simplestatement(P)
    expect!(P, :rparen)
    note, b = body(P)
    P.loops -= 1
    s = node(P, :for, first, cond, last, notebefore(P, b, note); line, note = note1 ≡ nothing ? nothing : onenote!(note1))
    note2 ≡ nothing || push!(s.kids, remark(P, onenote!(note2)))
    return s
end

"Whether `for (name in array)` follows; the current token is the name."
function isforin(P::Parser)
    save = (P.pos, P.line, P.tok, P.val, P.tokpos, P.tokline, P.lastpos, P.aftersub)
    advance!(P)
    found = P.tok == :in
    P.pos, P.line, P.tok, P.val, P.tokpos, P.tokline, P.lastpos, P.aftersub = save
    return found
end

function switchstatement(P::Parser)
    line = P.tokline
    advance!(P)
    c = condition(P)
    note = skipnl!(P)
    expect!(P, :lbrace)
    note = joinnotes!(note, skipnl!(P))
    kids = Ast[c]
    clauses = Tuple{Int,Union{Nothing,String}}[]    # line and constant; `nothing` for `default`
    while true
        skipnl!(P)
        P.tok == :rbrace && break
        cline = P.tokline
        if P.tok == :case
            advance!(P)
            v = casevalue(P)
            if v.kind == :num || v.kind == :str
                push!(clauses, (cline, v.kind == :num ? numtext(NumLocale(false), constvalue(v)) : v.text))
            end
        elseif P.tok == :default
            advance!(P)
            push!(clauses, (cline, nothing))
            v = nothing
        else
            syntaxerror(P)
        end
        P.tok == :colon || syntaxerror(P)
        advance!(P)
        behind = skipnl!(P)
        b = Ast(:block, statements!(P, Ast[], (:case, :default, :rbrace)), "", 0, cline, P.src)
        push!(kids, v ≡ nothing ? node(P, :default, b; line = cline, note = behind) :
                                  node(P, :case, v, b; line = cline, note = behind))
    end
    last = closeblock!(P)
    seen = Set{Union{Nothing,String}}()
    for (cline, key) ∈ Iterators.reverse(clauses)
        key ∈ seen && seterror!(P, cline, key ≡ nothing ? "duplicate `default' detected in switch body" :
                                                          "duplicate case values in switch body: $key")
        push!(seen, key)
    end
    P.switches -= 1
    last ≡ nothing || push!(kids, remark(P, last))
    return Ast(:switch, kids, "", 0, line, P.src, note)
end

function casevalue(P::Parser)
    t = P.tok
    line = P.tokline
    if t == :num || t == :str
        e = node(P, t; text = P.val)
        advance!(P)
        return e
    elseif t == :minus || t == :plus
        advance!(P)
        P.tok == :num || syntaxerror(P)
        e = node(P, :num; text = (t == :minus ? "-" : "+") * P.val, line)
        advance!(P)
        return e
    elseif t == :slash || t == :diveq
        text = lexregex!(P, P.tokpos + 1)
        checkregex(P, text)
        advance!(P)
        return node(P, :regex; text, line)
    elseif t == :at && byteat(P, P.tokpos + 1) == UInt8('/')
        return typedregex(P)
    end
    syntaxerror(P)
end

# ----------------------------------------------------------------------------
# rules and functions

"""
Read the rules and functions of a file or of an argument. The function `atstart` is called when
the first token has been read.
"""
function parsesource!(P::Parser, source::SourceText, ns::String = "awk"; atstart = identity)
    save = (P.src, P.text, P.pos, P.line, P.tok, P.val, P.tokpos, P.tokline, P.lastpos, P.added, P.note, P.ns)
    push!(P.prog.sources, source)
    P.src = length(P.prog.sources)
    P.text = Vector{UInt8}(codeunits(source.text))
    P.added = !isempty(P.text) && P.text[end] ≠ 0x0a
    P.added && push!(P.text, 0x0a)
    P.pos = 1; P.line = 1; P.tok = :none; P.tokpos = 1; P.ns = ns
    if P.opts.lint && isempty(P.text)
        incommand = isempty(source.name)
        lintonce(P, incommand ? :emptytext : :emptyfile, incommand ? 1 : 0,
                 incommand ? "empty program text on command line" : "source file `$(source.name)' is empty")
        lint(P, incommand ? 1 : 0, "source file does not end in newline")
    end
    advance!(P)
    atstart(P)
    while P.tok ≠ :eof
        rule!(P)
    end
    P.src, P.text, P.pos, P.line, P.tok, P.val, P.tokpos, P.tokline, P.lastpos, P.added, P.note, P.ns = save
    return
end

function rule!(P::Parser)
    t = P.tok
    line = P.tokline
    if t == :newline
        note = skipnl!(P)
        note ≡ nothing || (P.prog.remarks.first = note)
        return
    elseif t == :function
        return funcdef!(P)
    elseif t == :at && !P.opts.traditional && directive!(P)
        return
    end
    kind = t == :BEGIN ? :begin : t == :END ? :end : t == :BEGINFILE ? :beginfile : t == :ENDFILE ? :endfile : :main
    P.rulekind = kind
    if P.opts.lintold && (kind == :begin || kind == :end) && count(r -> r.kind == kind, P.prog.rules) == 1
        lint(P, line, "old awk does not support multiple `BEGIN' or `END' rules")
    end
    pats = Ast[]
    notes = Note[]
    if kind ≠ :main
        advance!(P)
    elseif t ≠ :lbrace
        t == :semi && return ruleerror!(P, "each rule must have a pattern or an action part")
        push!(pats, parseexp(P))
        if P.tok == :comma
            advance!(P)
            note = skipnl!(P)
            note ≡ nothing || push!(notes, note)
            push!(pats, parseexp(P))
        end
    end
    remarks = P.prog.remarks
    if P.tok == :lbrace
        b = block(P)
        note = closeaction!(P)
    else
        P.tok ∈ (:newline, :semi, :eof) || syntaxerror(P)
        kind ≠ :main && return ruleerror!(P, "$(ruletitle(kind)) blocks must have an action part")
        b = nothing
        behind = endstatement!(P)
        behind ≡ nothing || push!(notes, behind)
        note = nothing
    end
    if remarks.waiting ≢ nothing && (kind ≠ :main || !isempty(pats))
        pushfirst!(notes, remarks.waiting)
        remarks.waiting = nothing
    end
    push!(P.prog.rules, Rule(kind, pats, b, line, P.src, Heading(notes, remarks.spaces)))
    remarks.spaces = []
    note ≡ nothing || (remarks.waiting = note)
    return
end

"After a rule or function: go past its `}`."
function closeaction!(P::Parser)
    note = closeblock!(P)
    P.tok == :semi || return note
    advance!(P)
    return joinnotes!(note, skipnl!(P))
end

"Report a rule without a pattern or an action, for the line on which the next one begins."
function ruleerror!(P::Parser, msg::String)
    P.tok == :semi && advance!(P)
    skipnl!(P)
    n = length(P.text)
    line = P.tok ≠ :eof ? P.tokline : count(==(0x0a), P.text) + (n == 0 || P.text[n] ≠ 0x0a)
    P.errors += 1
    P.diag(:plain, srcname(P), line, msg)
    return
end

"`@include`, `@load`, `@namespace`; returns false when it is none of them."
function directive!(P::Parser)
    save = (P.pos, P.line, P.tok, P.val, P.tokpos, P.tokline)
    line = P.tokline
    ns = P.ns
    P.ns = "awk"
    advance!(P)
    P.ns = ns
    word = P.tok == :name ? P.val : ""
    if word ∉ ("include", "load", "namespace", "nsinclude")
        P.pos, P.line, P.tok, P.val, P.tokpos, P.tokline = save
        return false
    end
    P.infunc && syntaxerror(P)
    lintword!(P, word)
    advance!(P)
    P.tok == :str || syntaxerror(P)
    arg = P.val
    advance!(P)
    P.tok ∈ (:newline, :semi, :eof) || syntaxerror(P)
    remarks = P.prog.remarks
    if word == "namespace"
        valid = setnamespace!(P, arg, line)
        note = endstatement!(P)
        valid && push!(remarks.spaces, (P.ns, note))
    elseif word == "load"
        loadlibrary!(P, arg, line)
        note = endstatement!(P)
        note ≡ nothing || get!(remarks.loads, arg, note)
    elseif includefile!(P, arg, line, word == "nsinclude")
        P.tok == :eof || advance!(P)
    else
        endstatement!(P)
    end
    return true
end

"A fatal error in a directive is given for the line on which the lexer is."
endline(P::Parser, line::Int) = line == 0 ? 0 : line + (P.tok == :newline)

function loadlibrary!(P::Parser, name::String, line::Int)
    isempty(name) && return
    P.opts.sandbox && fatal!(P, endline(P, line), "extensions are not allowed in sandbox mode")
    if name ∈ P.prog.loads
        P.opts.lint && lint(P, line, "already loaded shared library `$name'")
        return
    end
    lib = libraryname(name)
    if lib ≡ nothing && P.prog.remarks.keep         # it is not needed for a listing
        push!(P.prog.loads, name)
        return
    elseif lib ≡ nothing
        why = basename(name) ∈ ("fork", "fork.so") ? "this awk starts no processes" : Libc.strerror(Libc.ENOENT)
        seterror!(P, line, "cannot open shared library `$name' for reading: $why")
        throw(AwkSyntaxError(1))
    end
    push!(P.prog.loads, name)
    for f ∈ extensionfunctions(lib)
        P.library[f] = lib
    end
    return
end

"""
Read an included file at once. The comment at its start and the one after the directive are
one. Returns false if there is nothing to read.
"""
function includefile!(P::Parser, name::String, line::Int, keepns::Bool)
    isempty(name) && (P.opts.lint && lint(P, line, "empty filename after @include"); return false)
    path, text, err = P.reader(name)
    if path ≡ nothing
        seterror!(P, line, "cannot open source file `$name' for reading: $(Libc.strerror(err))")
        throw(AwkSyntaxError(1))
    end
    firstread!(P, path, name, :include, line) || return false
    push!(P.includes, (srcname(P), line))
    note = P.note
    parsesource!(P, SourceText(name, text), keepns ? P.ns : "awk"; atstart = P -> begin
        behind = skipnl!(P)
        if note ≡ nothing || note.own
            note = joinnotes!(note, behind)
        elseif behind ≢ nothing
            note.next = behind
        end
    end)
    push!(P.prog.remarks.includes, (name, note))
    pop!(P.includes)
    return true
end

"""
Note that a file is read. Returns false if it was included before; a file cannot be both
included and given with `-f`.
"""
function firstread!(P::Parser, path::String, name::String, kind::Symbol, line::Int)
    id = ispath(path) ? realpath(path) : path
    before = get(P.included, id, nothing)
    if before ≢ nothing && before ≠ kind
        fatal!(P, endline(P, line), "cannot include `$name' and use it as a program file")
    elseif before == :include
        P.opts.lint && lint(P, line, "already included source file `$name'")
        return false
    end
    P.included[id] = kind
    return true
end

"Change the namespace, if the name is a valid one."
function setnamespace!(P::Parser, name::String, line::Int)
    b = codeunits(name)
    if isempty(b) || !isnamestart(b[1]) || !all(isnamebyte, b)
        seterror!(P, line, "namespace name `$name' must meet identifier naming rules")
    elseif name ≠ "awk" && (wordkind(P, name) ≠ :name && name ∉ EXTENSIONS)
        seterror!(P, line, "using reserved identifier `$name' as a namespace is not allowed")
    else
        P.ns = name
        return P.prog.remarks.changes = true
    end
    return false
end

function funcdef!(P::Parser)
    line = P.tokline
    P.plainname = false
    advance!(P)
    t = P.tok
    if t == :builtin || t == :length
        syntaxerror(P, "`$(P.val)' is a built-in function, it cannot be redefined")
    end
    t == :name || t == :funcname || syntaxerror(P)
    name = P.val
    if haskey(P.prog.funcs, name) || haskey(P.vars, name) || haskey(P.library, name)
        seterror!(P, line, "function name `$name' previously defined")
        throw(AwkSyntaxError(1))
    end
    advance!(P)
    P.tok == :lparen || syntaxerror(P)
    params = String[]
    note = nothing
    P.plainname = true
    advance!(P)
    while P.tok ≠ :rparen
        (P.tok == :name || P.tok == :funcname) || syntaxerror(P)
        word = P.val
        ns = P.ns
        if occursin("::", word)
            plain = split(word, "::")[2]
            if startswith(word, ns * "::") && String(P.text[P.tokpos:P.pos-1]) == plain
                word = String(plain)            # parameters have no namespace
            else
                seterror!(P, P.tokline, "function `$name': parameter `$word' cannot contain a namespace")
            end
        end
        k = findfirst(==(word), params)
        if word == name
            seterror!(P, P.tokline, "function `$name': cannot use function name as parameter name")
        elseif word ∈ SPECIALSET
            seterror!(P, P.tokline, "function `$name': parameter `$word': POSIX disallows using a special variable as a function parameter")
        elseif k ≢ nothing
            seterror!(P, P.tokline, "function `$name': parameter #$(length(params)+1), `$word', duplicates parameter #$k")
        end
        push!(params, word)
        advance!(P)
        if P.tok == :comma
            advance!(P)
            note = joinnotes!(note, skipnl!(P))
            P.tok == :rparen && syntaxerror(P)
        elseif P.tok ≠ :rparen
            syntaxerror(P)
        end
    end
    P.plainname = false
    P.params = params
    P.infunc = true
    P.funcname = name
    advance!(P)
    note = joinnotes!(note, skipnl!(P))
    P.tok == :lbrace || syntaxerror(P)
    b = block(P)
    P.infunc = false
    P.params = String[]
    remarks = P.prog.remarks
    remarks.waiting ≡ nothing || (note = joinnotes!(onenote!(remarks.waiting), note))
    isempty(remarks.spaces) && push!(remarks.spaces, (P.ns, nothing))
    if !haskey(P.prog.funcs, name)
        P.prog.funcs[name] = FuncDef(name, params, b, line, P.src, Heading(note ≡ nothing ? Note[] : [note], remarks.spaces))
        push!(P.prog.funcorder, name)
    end
    remarks.spaces = []
    remarks.waiting = closeaction!(P)
    return
end

"Checks that need the whole program."
function finish!(P::Parser)
    funcs = P.prog.funcs
    P.src = 0
    P.opts.posix && for f ∈ values(funcs), name ∈ f.params
        haskey(funcs, name) && seterror!(P, 0, "function `$(f.name)': cannot use function `$name' as a parameter name")
    end
    P.opts.lint && lintfunctions(P)
    P.errors > 0 && throw(AwkSyntaxError(1))
    P.opts.lint && lintparameters(P)
    P.opts.lint && isempty(P.prog.rules) && lint(P, 0, "no program text at all!")
    return P.prog
end

"Warn about functions that are called but not defined, or the other way around."
function lintfunctions(P::Parser)
    called = unique!([c[1] for c ∈ P.calls])
    names = unique!([called; P.prog.funcorder])
    sort!(names; by = s -> gawkhash(s) % 1021, alg = MergeSort)         # the order of gawk's table
    for name ∈ names
        haskey(P.prog.funcs, name) || lint(P, 0, "function `$name' called but never defined")
        name ∈ called || lint(P, 0, "function `$name' defined but never called directly")
    end
end

"Warn about parameters that have the name of a variable or function."
function lintparameters(P::Parser)
    shadows = false
    for name ∈ sort!(collect(keys(P.prog.funcs)))
        f = P.prog.funcs[name]
        P.src = f.src
        for x ∈ f.params
            haskey(P.vars, x) || haskey(P.prog.funcs, x) || haskey(BUILTINS, x) || x ∈ SPECIALSET || continue
            P.diag(:warning, srcname(P), f.line, "function `$name': parameter `$x' shadows global variable")
            shadows = true
        end
    end
    P.src = 0
    shadows && P.opts.lintfatal && fatal!(P, 0, "there were shadowed variables")
end
