# Listings of a program: option `-o` writes it in a uniform layout, with its comments, and
# option `-p` after running it, with the number of times that each part was executed.
#
# The layout is that of gawk. It is different on purpose in a few places where what gawk
# writes is not the same program any more: `delete a[i, j]`, `- -3`, and the names of
# functions such as `awk::gensub` in other namespaces.

mutable struct Listing
    out::IOBuffer
    ns::String                              # the current namespace
    changes::Bool                           # the program has `@namespace` in it
    depth::Int                              # of the indentation
    empty::Bool                             # nothing has been written so far
    noted::Bool                             # a comment at the end of the last line has been written
    profile::Bool
    counts::Any                             # for a profile: from statements to nodes that were executed
    titles::Set{Symbol}                     # headings that have been written
end

"The number of times that a statement was executed."
times(L::Listing, s::Ast) = L.counts ≡ nothing ? 0 : haskey(L.counts, s) ? L.counts[s].count::Int : 0

"Begin a line; the first column of a profile is for counts."
function indent(L::Listing, count::Int = 0)
    if L.profile
        count == 0 ? print(L.out, '\t') : print(L.out, lpad(count, 6), "  ")
    end
    for _ ∈ 1:L.depth
        print(L.out, '\t')
    end
end

"Write an empty line, but not at the top."
separate(L::Listing) = L.empty ? (L.empty = false) : println(L.out)

"Write a heading of a profile the first time that it is asked for."
function title(L::Listing, key::Symbol, text::String)
    L.profile && key ∉ L.titles || return
    push!(L.titles, key)
    print(L.out, text)
end

# ----------------------------------------------------------------------------
# comments

"Write a comment and the one below it; `indented` when it starts a line."
function comment(L::Listing, note::Note, indented::Bool)
    note.own && (L.empty || L.depth > 0 ? (L.empty = false) : println(L.out))
    text = note.text
    indented && indent(L)
    for (i, line) ∈ enumerate(eachsplit(text, '\n'))
        if i > 1
            print(L.out, '\n')
            i == count(==('\n'), text) + 1 && isempty(line) && break
            indent(L)
        end
        print(L.out, line)
    end
    note.next ≡ nothing || comment(L, note.next, indented || !note.own)
    return
end

"Whether an item is a comment that belongs at the end of the line before it."
trails(list::Vector{Ast}, i::Int) = 1 ≤ i ≤ length(list) && list[i].kind == :comment && !(list[i].note::Note).own

"End a line after item `i`, with the comment that follows; returns the last item written."
function endline(L::Listing, list::Vector{Ast}, i::Int)
    if trails(list, i + 1)
        print(L.out, '\t')
        comment(L, list[i+1].note::Note, false)
        return i + 1
    end
    println(L.out)
    return i
end

# ----------------------------------------------------------------------------
# expressions

"An expression as text, with what decides about parentheses."
struct Phrase
    text::String
    level::Int                              # precedence of its operator
    single::Bool                            # a constant, a variable, a call, or one of these with a sign
    binary::Bool                            # with an operator between two operands
end
const LEVELS = Dict{Symbol,Tuple{Int,Bool,Bool}}(
    :num => (16, true, false), :str => (16, true, false), :intl => (16, true, false), :var => (16, true, false),
    :local => (16, true, false), :index => (16, true, false), :tregex => (16, true, false), :regex => (16, false, false),
    :call => (16, true, false), :builtin => (16, true, false), :indirect => (0, false, false),
    :field => (15, true, false), :fieldinc => (14, true, false), :preinc => (14, true, false), :predec => (14, true, false),
    :postinc => (14, true, false), :postdec => (14, true, false), :pow => (13, false, true),
    :neg => (12, true, false), :pos => (12, true, false), :not => (12, true, false), :notmatchrec => (12, true, false),
    :mul => (11, false, true), :div => (11, false, true), :mod => (11, false, true), :add => (10, false, true),
    :sub => (10, false, true), :concat => (9, false, true), :lt => (8, false, true), :le => (8, false, true),
    :eq => (8, false, true), :ne => (8, false, true), :gt => (8, false, true), :ge => (8, false, true),
    :match => (7, false, true), :nomatch => (7, false, true), :getline => (6, false, true), :getfile => (6, false, true),
    :getpipe => (6, false, true), :getcoproc => (6, false, true), :in => (5, false, true), :and => (4, false, true),
    :or => (3, false, true), :cond => (2, false, true), :assign => (1, false, true), :opassign => (1, false, true),
    :paren => (0, false, false))
const OPERATORS = Dict{Symbol,String}(
    :pow => " ^ ", :mul => " * ", :div => " / ", :mod => " % ", :add => " + ", :sub => " - ", :lt => " < ", :le => " <= ",
    :eq => " == ", :ne => " != ", :gt => " > ", :ge => " >= ", :match => " ~ ", :nomatch => " !~ ", :and => " && ",
    :or => " || ", :getpipe => " | ", :getcoproc => " |& ", :preinc => "++", :predec => "--", :postinc => "++",
    :postdec => "--")

inparentheses(p::Phrase) = startswith(p.text, '(') ? p.text : string('(', p.text, ')')
"An operand of something that binds more strongly than any operator between two operands."
operand(p::Phrase) = p.binary ? inparentheses(p) : p.text
"An operand of an operator with the given precedence."
operand(p::Phrase, level::Int) = p.level < level ? inparentheses(p) : p.text

"A name as it has to be written in the current namespace."
function localname(L::Listing, name::String)
    if occursin("::", name)
        prefix = L.ns * "::"
        return startswith(name, prefix) ? String(chopprefix(name, prefix)) : name
    end
    return L.ns == "awk" || all(b -> 0x41 ≤ b ≤ 0x5a, codeunits(name)) ? name : "awk::" * name
end

"Expressions separated by commas, with the comments behind these."
function enumeration(L::Listing, list::AbstractVector{Ast}, left::String = "(", right::String = ")")
    io = IOBuffer()
    print(io, left)
    for (i, e) ∈ enumerate(list)
        print(io, phrase(L, e).text)
        i < length(list) && print(io, ", ")
        note = e.kind ∈ (:and, :or, :cond) ? nothing : e.note       # theirs has been written
        note ≡ nothing || print(io, note.text, '\t'^(L.depth + 1))
    end
    print(io, right)
    return String(take!(io))
end

"""
The text of `r = r x`, where `x` needs no parentheses, or `nothing` if the expression is
something else, or if `x` can change the variable.
"""
function appending(L::Listing, e::Ast)
    e.kind == :assign && e.kids[1].kind ∈ (:var, :local) && e.kids[2].kind == :concat || return nothing
    v = e.kids[1]
    same(x) = x.kind == v.kind && x.text == v.text
    changes(x) = x.kind == :call || (x.kind ∈ CHANGING && any(same, x.kids)) || any(changes, x.kids)
    parts = e.kids[2].kids
    same(parts[1]) && !any(changes, @view(parts[2:end])) || return nothing
    name = expression(L, v)
    return string(name, " = ", name, ' ', length(parts) == 2 ? expression(L, parts[2]) : concatenation(L, parts[2:end]))
end
const CHANGING = (:assign, :opassign, :preinc, :predec, :postinc, :postdec, :getline, :getfile, :getpipe, :getcoproc, :builtin)

"The operands side by side, in parentheses where they could be taken for something else."
function concatenation(L::Listing, kids::Vector{Ast})
    parts = [phrase(L, x) for x ∈ kids]
    n = length(parts)
    minus(p) = startswith(p.text, '-') && !startswith(p.text, "--")
    out = String[]
    for (i, p) ∈ enumerate(parts)
        enclosed = if i == n
            minus(p) || (parts[n-1].level ≥ p.level && !p.single)
        elseif i > 1 && minus(p)
            true
        else
            q = parts[i+1]
            !(p.single && q.single) && (p.level ≤ q.level || q.single)
        end
        push!(out, enclosed ? inparentheses(p) : p.text)
    end
    return join(out, ' ')
end

phrase(L::Listing, e::Ast) = Phrase(expression(L, e), leveling(e)...)
function leveling(e::Ast)
    e.kind == :noted && return leveling(e.kids[1])
    e.kind == :builtin && e.text ∈ ("sub", "gsub", "gensub") && return (0, false, false)
    e.kind == :assign && e.kids[1].kind == :field && return (0, false, false)
    (e.kind == :neg || e.kind == :pos) && e.kids[1].kind == :num && return LEVELS[:num]
    return LEVELS[e.kind]
end

function expression(L::Listing, e::Ast)::String
    k = e.kind
    kids = e.kids
    if k == :num || k == :local
        return e.text
    elseif k == :str
        return quotetext(e.text, '"')
    elseif k == :intl
        return "_" * quotetext(e.text, '"')
    elseif k == :regex
        return quotetext(e.text, '/')
    elseif k == :tregex
        return "@" * quotetext(e.text, '/')
    elseif k == :notmatchrec
        return "! " * expression(L, kids[1])
    elseif k == :var
        return localname(L, e.text)
    elseif k == :index
        return expression(L, kids[1]) * enumeration(L, @view(kids[2:end]), "[", "]")
    elseif k == :paren
        return string('(', expression(L, kids[1]), ')')
    elseif k == :noted
        return expression(L, kids[1])
    elseif k == :field
        return "\$" * operand(phrase(L, kids[1]))
    elseif k == :fieldinc
        return expression(L, kids[1]) * (e.n == 1 ? "++" : "--")
    elseif k == :preinc || k == :predec
        return OPERATORS[k] * expression(L, kids[1])
    elseif k == :postinc || k == :postdec
        return expression(L, kids[1]) * OPERATORS[k]
    elseif k == :neg || k == :pos
        sign = k == :neg ? "-" : "+"
        p = phrase(L, kids[1])
        startswith(p.text, sign) || return sign * operand(p)
        return sign * (p.level == LEVELS[k][1] ? inparentheses(p) : " " * p.text)       # not `--`
    elseif k == :not
        return "! " * operand(phrase(L, kids[1]))
    elseif k == :assign || k == :opassign
        return string(expression(L, kids[1]), k == :assign ? " = " : " $(e.text)= ", expression(L, kids[2]))
    elseif k == :concat
        return concatenation(L, kids)
    elseif k == :match || k == :nomatch
        return string(operand(phrase(L, kids[1])), OPERATORS[k], operand(phrase(L, kids[2])))
    elseif k == :and || k == :or
        level = LEVELS[k][1]
        space = e.note ≡ nothing ? "" : e.note.text * '\t'^(L.depth + 1) * ' '
        return string(operand(phrase(L, kids[1]), level), OPERATORS[k], space, operand(phrase(L, kids[2]), level))
    elseif k == :cond
        behind(note) = note ≡ nothing ? "" : note.text * '\t'^(L.depth + 1) * "   "
        return string(expression(L, kids[1]), " ? ", behind(length(kids) == 4 ? kids[4].note : nothing), expression(L, kids[2]),
                      " : ", behind(e.note), expression(L, kids[3]))
    elseif k == :in
        array = expression(L, kids[1])
        length(kids) == 2 && return string(operand(phrase(L, kids[2]), LEVELS[:in][1]), " in ", array)
        return string(enumeration(L, @view kids[2:end]), " in ", array)
    elseif k == :getline
        return isempty(kids) ? "getline" : "getline " * expression(L, kids[1])
    elseif k == :getfile || k == :getpipe || k == :getcoproc
        source = operand(phrase(L, kids[1]))
        into = length(kids) == 2 ? "getline " * expression(L, kids[2]) : "getline"
        return k == :getfile ? string(into, " < ", source) : string(source, OPERATORS[k], into)
    elseif k == :call || k == :indirect
        return string(k == :indirect ? "@" : "", localname(L, e.text), enumeration(L, kids))
    elseif k == :builtin
        name = L.ns ≠ "awk" && e.text ∈ EXTENSIONS ? "awk::" * e.text : e.text
        return name * enumeration(L, builtinarguments(e))
    end
    operator = OPERATORS[k]
    level = LEVELS[k][1]
    return string(operand(phrase(L, kids[1]), level), operator, operand(phrase(L, kids[2]), level))
end

"The arguments of a built-in function, including what takes the place of a missing one."
function builtinarguments(e::Ast)
    name, n = e.text, length(e.kids)
    variable(text) = Ast(:var, NOKIDS, text, 0, e.line, e.src)
    if (name == "length" && n == 0) || (name ∈ ("sub", "gsub") && n == 2) || (name == "gensub" && n == 3)
        return [e.kids; Ast(:field, Ast[Ast(:num, NOKIDS, "0", 0, e.line, e.src)], "", 0, e.line, e.src)]
    elseif (name == "split" || name == "patsplit") && n == 2
        return [e.kids; variable(name == "split" ? "FS" : "FPAT")]
    end
    return e.kids
end

# ----------------------------------------------------------------------------
# statements

"The statements of a body, without the braces."
function items(s::Ast)
    list = Ast[]
    collectitems!(list, s)
    return list
end
function collectitems!(list::Vector{Ast}, s::Ast)
    if s.kind ≠ :block
        push!(list, s)
    else
        foreach(x -> collectitems!(list, x), s.kids)
    end
    return
end

"A statement that takes one line."
function simple(L::Listing, s::Ast)
    k = s.kind
    if k == :print || k == :printf
        s.n == 0 && return isempty(s.kids) ? String(k) : string(k, ' ', enumeration(L, s.kids, "", ""))
        args = @view s.kids[2:end]
        text = isempty(args) ? "" : enumeration(L, args)
        if length(args) == 1
            alone = expression(L, args[1])
            startswith(alone, '(') && endswith(alone, ')') && (text = alone)
        end
        return string(k, text, (" > ", " >> ", " | ", " |& ")[s.n], operand(phrase(L, s.kids[1])))
    elseif k == :expr
        return something(appending(L, s.kids[1]), expression(L, s.kids[1]))
    elseif k == :delete || k == :deleteall
        return "delete " * expression(L, s.kids[1])
    elseif k == :exit || k == :return
        return isempty(s.kids) ? String(k) : string(k, ' ', operand(phrase(L, s.kids[1])))
    end
    return k == :none ? "" : String(k)
end

function statements(L::Listing, list::Vector{Ast}, from::Int = 1)
    i = from
    while i ≤ length(list)
        written = L.noted && trails(list, i)
        L.noted = false
        written || (i = statement(L, list, i))
        i += 1
    end
end

"The body of something whose line has been begun; what it returns ends the line."
function braces(L::Listing, list::Vector{Ast})
    from = endline(L, list, 0) + 1
    L.depth += 1
    statements(L, list, from)
    L.depth -= 1
end

"Write item `i`; returns the last item that has been written."
function statement(L::Listing, list::Vector{Ast}, i::Int)::Int
    s = list[i]
    k = s.kind
    kids = s.kids
    out = L.out
    if k == :noop
        return i
    elseif k == :comment
        comment(L, s.note::Note, true)
        return i
    elseif k == :if
        indent(L, times(L, s))
        branches(L, s, list, i)
        return i
    elseif k == :while
        indent(L, times(L, kids[2]))
        print(out, "while (", expression(L, kids[1]), ") {")
        braces(L, items(kids[2]))
        indent(L)
        print(out, "}")
        return endline(L, list, i)
    elseif k == :do
        indent(L, times(L, kids[1]))
        print(out, "do {")
        braces(L, items(kids[1]))
        L.noted = false
        indent(L)
        print(out, "} while (", expression(L, kids[2]), ")")
        if s.note ≢ nothing
            print(out, '\t', s.note.text)
        else
            endline(L, list, i)
            L.noted = true
        end
        return i
    elseif k == :for || k == :forin
        count = times(L, k == :for ? kids[4] : kids[3])
        indent(L, count)
        print(out, "for (")
        if k == :for
            forheader(L, s, count)
        else
            name = kids[1].text
            print(out, occursin("::", name) ? name : expression(L, kids[1]), " in ", expression(L, kids[2]))
        end
        print(out, ") {")
        braces(L, items(k == :for ? kids[4] : kids[3]))
        indent(L)
        print(out, "}")
        endline(L, list, i)
        L.noted = true
        return i
    elseif k == :switch
        indent(L, times(L, s))
        print(out, "switch (", expression(L, kids[1]), ") {")
        s.note ≡ nothing ? println(out) : comment(L, s.note, true)
        for x ∈ @view kids[2:end]
            x.kind == :comment || clause(L, x)
        end
        indent(L)
        println(out, "}")
        kids[end].kind == :comment && comment(L, kids[end].note::Note, true)
        return i
    end
    indent(L, times(L, s))
    print(out, simple(L, s))
    return endline(L, list, i)
end

"""
An `if` statement, which is item `i` of `list`, or one that follows an `else` of it.
"""
function branches(L::Listing, s::Ast, list::Vector{Ast}, i::Int)
    kids = s.kids
    out = L.out
    print(out, "if (", expression(L, kids[1]), ") {")
    count = times(L, kids[2])
    count > 0 && print(out, " # ", count)
    body = items(kids[2])
    from = endline(L, body, 0) + 1
    L.depth += 1
    s.note ≡ nothing || comment(L, s.note, true)
    statements(L, body, from)
    L.depth -= 1
    if length(kids) == 2
        L.noted = false
        indent(L)
        print(out, "}")
        trails(list, i + 1) || println(out)     # else the comment will end the line
        return
    end
    indent(L, times(L, kids[3]))
    print(out, "} else ")
    body = items(kids[3])
    if length(body) == 1 && body[1].kind == :if
        branches(L, body[1], list, i)
        return
    end
    print(out, "{")
    from = endline(L, body, 0) + 1
    L.depth += 1
    kids[3].note ≡ nothing || comment(L, kids[3].note, true)
    statements(L, body, from)
    L.depth -= 1
    indent(L)
    print(out, "}")
    endline(L, list, i)
    L.noted = true
    return
end

"What is between the parentheses of a `for` loop."
function forheader(L::Listing, s::Ast, count::Int)
    first, test, last = s.kids
    behind = length(s.kids) == 5 ? s.kids[5].note : nothing
    if first.kind == test.kind == last.kind == :none && s.note ≡ nothing && behind ≡ nothing
        print(L.out, ";;")
        return
    end
    function broken(note)
        note ≡ nothing && return
        comment(L, note, true)
        indent(L, count)
        indent(L, 1)
    end
    print(L.out, simple(L, first), "; ")
    broken(s.note)
    print(L.out, test.kind == :none ? "" : expression(L, test), "; ")
    broken(behind)
    print(L.out, simple(L, last))
    return
end

"A `case` or `default` of a `switch` statement."
function clause(L::Listing, s::Ast)
    indent(L, times(L, s))
    print(L.out, s.kind == :case ? "case " * expression(L, s.kids[1]) : "default", ":")
    L.depth += 1
    note = s.note
    if note ≡ nothing
        println(L.out)
    elseif note.own
        println(L.out)
        comment(L, note, true)
    else
        print(L.out, '\t', note.text)
        note.next ≡ nothing || comment(L, note.next, true)
    end
    statements(L, items(s.kids[end]))
    L.depth -= 1
    return
end

# ----------------------------------------------------------------------------
# rules, functions, and all of the program

"Comments between rules."
function remarks(L::Listing, notes)
    for note ∈ notes
        L.noted && !note.own || comment(L, note, true)
        L.noted = false
    end
end

"The directives `@namespace` before a rule or function, unless that is where we are."
function namespaces(L::Listing, spaces)
    L.changes || return
    for (name, note) ∈ spaces
        name == L.ns && continue
        L.ns = name
        L.empty || println(L.out)
        L.profile && indent(L)
        directive(L, "@namespace", name, note)
        L.empty = false
    end
end
"Write a directive with its argument and the comment behind it."
function directive(L::Listing, word::String, name::String, note::Union{Nothing,Note})
    print(L.out, word, " \"", name, "\"")
    if note ≡ nothing
        println(L.out)
    else
        print(L.out, '\t')
        comment(L, note, true)
    end
end

function rule(L::Listing, r::Rule, tried::Int, taken::Int)
    out = L.out
    body = r.body ≡ nothing ? Ast[] : items(r.body)
    if r.kind ≠ :main
        name = ruletitle(r.kind)
        remarks(L, r.head.notes)
        L.noted = false
        namespaces(L, r.head.spaces)
        title(L, r.kind, "\t# $name rule(s)\n\n")
        L.profile ? indent(L) : separate(L)
        print(out, name, " {")
        braces(L, body)
    else
        L.noted = false
        namespaces(L, r.head.spaces)
        title(L, r.kind, "\t# Rule(s)\n\n")
        separate(L)
        if isempty(r.patterns)
            indent(L, taken)
            println(out, "{")
        else
            indent(L, tried)
            remarks(L, r.head.notes)
            print(out, join((expression(L, p) for p ∈ r.patterns), ", "), " {")
            taken > 0 && print(out, " # ", taken)
            if r.body ≢ nothing
                braces(L, body)
            else
                println(out)
            end
        end
        if r.body ≡ nothing
            L.depth += 1
            indent(L, taken)
            println(out, "print")
            L.depth -= 1
        elseif isempty(r.patterns)
            L.depth += 1
            statements(L, body)
            L.depth -= 1
        end
    end
    L.profile && indent(L)
    println(out, "}")
    return
end

function definition(L::Listing, f::FuncDef, calls::Int)
    out = L.out
    title(L, :function, "\n\t# Functions, listed alphabetically\n")
    namespaces(L, f.head.spaces)
    println(out)
    foreach(note -> comment(L, note, false), f.head.notes)
    indent(L, calls)
    println(out, "function ", localname(L, f.name), "(", join(f.params, ", "), ")")
    L.profile && indent(L)
    println(out, "{")
    L.noted = false
    L.depth += 1
    statements(L, items(f.body))
    L.depth -= 1
    L.profile && indent(L)
    println(out, "}")
    L.empty = false
    return
end

"Libraries that are loaded, and files that were included."
function libraries(L::Listing, prog::Program)
    isempty(prog.loads) && return
    title(L, :load, "\t# Loaded extensions (-l and/or @load)\n\n")
    for name ∈ prog.loads
        L.profile && print(L.out, '\t')
        directive(L, "@load", name, get(prog.remarks.loads, name, nothing))
    end
    L.empty = false
    return
end
function inclusions(L::Listing, prog::Program)
    (L.profile || isempty(prog.remarks.includes)) && return
    print(L.out, "\n# Included files (-i and/or @include)\n\n")
    for (name, note) ∈ prog.remarks.includes
        directive(L, "# @include", name, note)
    end
    L.empty = false
    return
end

const RULEORDER = (:begin, :beginfile, :main, :endfile, :end)

"The functions of the namespace `awk` come first."
functionorder(name::String) = (occursin("::", name), codeunits(name))

"The program as text. The counts of a profile come from the nodes that were executed."
function listprogram(I::Interp, counts)
    prog = I.prog
    profile = counts ≢ nothing
    L = Listing(IOBuffer(), "awk", prog.remarks.changes, 0, true, false, profile, counts, Set{Symbol}())
    if profile
        print(L.out, "\t# gawk profile, created ", formattime(clock(I), "%a %b %e %H:%M:%S %Y", floor(Int, time()), false), "\n\n")
    end
    libraries(L, prog)
    prog.remarks.first ≡ nothing || remarks(L, (prog.remarks.first,))
    if profile
        for list ∈ (I.begins, I.beginfiles, I.mains, I.endfiles, I.ends), r ∈ list
            rule(L, r.rule, r.tried, r.taken)
        end
    else
        for kind ∈ RULEORDER, r ∈ prog.rules
            r.kind == kind && rule(L, r, 0, 0)
        end
    end
    prog.remarks.waiting ≡ nothing || remarks(L, (prog.remarks.waiting,))
    inclusions(L, prog)
    for name ∈ sort!(collect(keys(prog.funcs)); by = functionorder)
        definition(L, prog.funcs[name], profile ? I.funcs[name].count : 0)
    end
    return take!(L.out)
end

"Open the file for a listing, if one is asked for."
function openlisting(I::Interp)
    file = nothing
    for name ∈ I.opts.listings
        file ≡ nothing || !file[2] || close(file[1])
        file = listingfile(I, name, "profile")
    end
    return file
end

function writelisting(I::Interp, (file, owned), counts)
    flushout(I)
    try
        write(file, listprogram(I, counts))
    finally
        owned ? close(file) : flush(file)
    end
    return
end
