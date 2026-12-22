# Extended regular expressions with the POSIX leftmost-longest rule.
#
# Julia's own `Regex` takes the first alternative that succeeds, awk takes the
# longest match, so awk's expressions need a matcher of their own. An expression
# is parsed into a small nondeterministic automaton. A deterministic automaton
# over classes of characters is built from it on demand, one transition at a time,
# and does nearly all of the matching.

struct RegexError <: Exception
    msg::String
end
Base.showerror(io::IO, e::RegexError) = print(io, e.msg)

# ----------------------------------------------------------------------------
# sets of characters

"A set of characters: ranges of code points and named classes, possibly negated."
struct CharSet
    ranges::Vector{UnitRange{UInt32}}
    classes::UInt16
    notclasses::UInt16          # classes whose complement belongs to the set
    negate::Bool
    icase::Bool
    top::UInt32                 # largest code point that a negated set can contain
end
CharSet(ranges, classes = UInt16(0); notclasses = UInt16(0), negate = false, icase = false, top = 0x7fffffff) =
    CharSet(ranges, classes, notclasses, negate, icase, top)

Base.:(==)(a::CharSet, b::CharSet) = a.ranges == b.ranges && a.classes == b.classes &&
    a.notclasses == b.notclasses && a.negate == b.negate && a.icase == b.icase && a.top == b.top

function rawmember(s::CharSet, c::UInt32, bits::UInt16)
    for r ∈ s.ranges
        first(r) ≤ c ≤ last(r) && return true
    end
    s.classes & bits ≠ 0 && return true
    return s.notclasses ≠ 0 && s.notclasses & ~bits ≠ 0
end

function member(s::CharSet, c::UInt32, bytemode::Bool)
    if bytemode
        bits = c < 0x80 ? ASCIICLASS[c+1] : UInt16(0)
        found = rawmember(s, c, bits)
        if s.icase && !found && c < 0x80
            found = rawmember(s, lowercode(c), bits) || rawmember(s, uppercode(c), bits)
        end
        return found ⊻ s.negate
    end
    if c ≥ BADBYTE       # only a literal bad byte matches a bad byte
        s.negate && return false
        return length(s.ranges) == 1 && first(s.ranges[1]) == c
    end
    bits = charclass(c)
    found = rawmember(s, c, bits)
    if s.icase && !found
        found = rawmember(s, lowercode(c), bits) || rawmember(s, uppercode(c), bits)
    end
    return s.negate ? !found && c ≤ s.top : found
end

# ----------------------------------------------------------------------------
# syntax tree

@enum RKind::UInt8 R_EMPTY R_SET R_CAT R_ALT R_STAR R_OPT R_GROUP R_ASSERT

mutable struct RNode
    kind::RKind
    n::Int                      # index of the set, number of the group, kind of assertion
    kids::Vector{RNode}
    flag::Bool                  # group: directly under `*`, `?` or an interval
end
RNode(kind::RKind, n::Int = 0, kids::Vector{RNode} = RNode[]) = RNode(kind, n, kids, false)
copytree(t::RNode) = RNode(t.kind, t.n, RNode[copytree(k) for k ∈ t.kids], false)

# assertions
const A_BOS, A_EOS, A_WBEG, A_WEND, A_INWORD, A_OUTWORD = 1, 2, 3, 4, 5, 6

mutable struct RegexParser
    src::Vector{UInt8}          # after translation of the escape sequences
    pos::Int
    icase::Bool
    bytemode::Bool
    gnu::Bool                   # GNU operators such as `\y`
    intervals::Bool
    sets::Vector{CharSet}
    ngroups::Int
end

peekbyte(P::RegexParser, k::Int = 0) = P.pos + k ≤ length(P.src) ? @inbounds(P.src[P.pos+k]) : 0x00
ateof(P::RegexParser) = P.pos > length(P.src)

function addset!(P::RegexParser, s::CharSet)
    k = findfirst(==(s), P.sets)
    k ≢ nothing && return k
    push!(P.sets, s)
    return length(P.sets)
end
setnode(P::RegexParser, s::CharSet) = RNode(R_SET, addset!(P, s))
charnode(P::RegexParser, c::UInt32) = setnode(P, CharSet([c:c]; icase = P.icase && hascase(c, P.bytemode)))
hascase(c::UInt32, bytemode::Bool) = c < BADBYTE && (!bytemode || c < 0x80) && (lowercode(c) ≠ c || uppercode(c) ≠ c)

function nextchar!(P::RegexParser)
    src = P.src
    c, len = P.bytemode ? (UInt32(src[P.pos]), 1) :
             GC.@preserve src decodechar(pointer(src), length(src), P.pos - 1)
    P.pos += len
    return c
end

function parsealt(P::RegexParser, depth::Int)
    branches = RNode[parsebranch(P, depth)]
    while !ateof(P) && peekbyte(P) == UInt8('|')
        P.pos += 1
        push!(branches, parsebranch(P, depth))
    end
    return length(branches) == 1 ? branches[1] : RNode(R_ALT, 0, branches)
end

function parsebranch(P::RegexParser, depth::Int)
    kids = RNode[]
    while !ateof(P)
        b = peekbyte(P)
        (b == UInt8('|') || (b == UInt8(')') && depth > 0)) && break
        piece = parsepiece(P, depth)
        piece.kind == R_EMPTY || push!(kids, piece)
    end
    return length(kids) == 1 ? kids[1] : isempty(kids) ? RNode(R_EMPTY) : RNode(R_CAT, 0, kids)
end

function parsepiece(P::RegexParser, depth::Int)
    b = peekbyte(P)
    local node::RNode
    if b == UInt8('(')
        P.pos += 1
        P.ngroups += 1
        k = P.ngroups
        inner = parsealt(P, depth + 1)
        ateof(P) && throw(RegexError("Unmatched ( or \\("))
        P.pos += 1
        node = RNode(R_GROUP, k, RNode[inner])
    elseif b == UInt8('[')
        P.pos += 1
        node = setnode(P, parsebracket(P))
    elseif b == UInt8('.')
        P.pos += 1
        node = setnode(P, CharSet(UnitRange{UInt32}[]; negate = true, top = P.bytemode ? 0x000000ff : 0x0010ffff))
    elseif b == UInt8('^')
        P.pos += 1
        return RNode(R_ASSERT, A_BOS)       # an anchor cannot be repeated
    elseif b == UInt8('$')
        P.pos += 1
        return RNode(R_ASSERT, A_EOS)
    elseif b == UInt8('\\')
        P.pos += 1
        ateof(P) && throw(RegexError("Trailing backslash"))
        e = peekbyte(P)
        a = P.gnu ? gnuassertion(e) : 0
        if a > 0
            P.pos += 1
            return RNode(R_ASSERT, a)
        elseif P.gnu && (e == UInt8('b') || e == UInt8('B'))
            P.pos += 1
            pair = e == UInt8('b') ? (A_WBEG, A_WEND) : (A_INWORD, A_OUTWORD)
            return RNode(R_ALT, 0, RNode[RNode(R_ASSERT, pair[1]), RNode(R_ASSERT, pair[2])])
        elseif P.gnu && e ∈ b"wWsS"
            P.pos += 1
            cls = e == UInt8('w') || e == UInt8('W') ? CLS_WORD : CLS_SPACE
            node = setnode(P, CharSet(UnitRange{UInt32}[], cls; negate = e == UInt8('W') || e == UInt8('S')))
        else
            node = charnode(P, nextchar!(P))
        end
    else
        node = charnode(P, nextchar!(P))    # also `*`, `+`, `?`, `{` with nothing before them
    end
    while !ateof(P)
        b = peekbyte(P)
        if b == UInt8('*')
            P.pos += 1; node = repeat(node, 0, -1)
        elseif b == UInt8('+')
            P.pos += 1; node = repeat(node, 1, -1)
        elseif b == UInt8('?')
            P.pos += 1; node = repeat(node, 0, 1)
        elseif b == UInt8('{') && P.intervals
            range = parseinterval(P)
            range ≡ nothing && break        # not an interval: an ordinary brace
            node = repeat(node, range...)
        else
            break
        end
    end
    return node
end

gnuassertion(e::UInt8) = e == UInt8('<') ? A_WBEG : e == UInt8('>') ? A_WEND :
                         e == UInt8('`') ? A_BOS : e == UInt8('\'') ? A_EOS : 0

function repeat(node::RNode, lo::Int, hi::Int)
    (node.kind == R_EMPTY || (lo == 0 && hi == 0)) && return RNode(R_EMPTY)
    parts = RNode[node]
    for _ ∈ 2:lo
        push!(parts, copytree(node))
    end
    lo == hi && return length(parts) == 1 ? parts[1] : RNode(R_CAT, 0, parts)
    lo == 0 && empty!(parts)
    opt = lo == 0 ? node : copytree(node)
    opt.kind == R_GROUP && markoptional!(opt, opt.n)
    if hi == -1
        tail = RNode(R_STAR, 0, RNode[opt])
    else
        tail = RNode(R_OPT, 0, RNode[opt])
        for _ ∈ lo+2:hi
            tail = RNode(R_OPT, 0, RNode[RNode(R_CAT, 0, RNode[tail, copytree(opt)])])
        end
    end
    isempty(parts) && return tail
    push!(parts, tail)
    return RNode(R_CAT, 0, parts)
end

function markoptional!(t::RNode, k::Int)
    t.kind == R_GROUP && t.n == k && (t.flag = true)
    foreach(s -> markoptional!(s, k), t.kids)
end

const DUPMAX = 32767

"The bounds of the interval at the current position, or `nothing` when it is not one."
function parseinterval(P::RegexParser)
    save = P.pos
    P.pos += 1
    number() = begin        # -1: absent, -2: not a number
        v = -1
        while true
            ateof(P) && return -2
            b = peekbyte(P)
            (b == UInt8('}') || b == UInt8(',')) && return v
            P.pos += 1
            v = (0x30 ≤ b ≤ 0x39 && v ≠ -2) ? min(DUPMAX + 1, max(v, 0) * 10 + (b - 0x30)) : -2
        end
    end
    lo = number()
    if lo == -1
        (ateof(P) || peekbyte(P) == UInt8('}')) && throw(RegexError("Invalid content of \\{\\}"))
        lo = 0
    end
    hi = lo
    if lo ≠ -2
        if peekbyte(P) == UInt8(',')
            P.pos += 1
            hi = number()
            hi ≠ -2 && !ateof(P) && peekbyte(P) == UInt8(',') && throw(RegexError("Invalid content of \\{\\}"))
        end
    end
    if lo == -2 || hi == -2
        P.pos = save
        return nothing
    end
    hi ≠ -1 && lo > hi && throw(RegexError("Invalid content of \\{\\}"))
    max(lo, hi) > DUPMAX && throw(RegexError("Regular expression too big"))
    P.pos += 1
    return (lo, hi)
end

const UNMATCHEDBRACKET = "Unmatched [, [^, [:, [., or [="

function parsebracket(P::RegexParser)
    ranges = UnitRange{UInt32}[]
    classes = UInt16(0)
    negate = false
    if peekbyte(P) == UInt8('^') && !ateof(P)
        negate = true
        P.pos += 1
    end
    ateof(P) && throw(RegexError("Invalid regular expression"))
    first = true
    while true
        ateof(P) && throw(RegexError(UNMATCHEDBRACKET))
        peekbyte(P) == UInt8(']') && !first && break
        kind, lo = bracketelement(P, first)
        first = false
        if kind == :class
            classes |= UInt16(lo)
            continue
        elseif kind == :equiv
            push!(ranges, lo:lo)
            continue
        end
        ateof(P) && throw(RegexError(UNMATCHEDBRACKET))
        if peekbyte(P) == UInt8('-') && !tripleminus(P)
            P.pos + 1 > length(P.src) && throw(RegexError(UNMATCHEDBRACKET))
            if peekbyte(P, 1) ≠ UInt8(']')
                P.pos += 1
                kind2, hi = bracketelement(P, true)
                (kind2 == :class || kind2 == :equiv) && throw(RegexError("Invalid range end"))
                (lo ≥ BADBYTE || hi ≥ BADBYTE) && throw(RegexError("Invalid collation character"))
                lo > hi && throw(RegexError("Invalid range end"))
                push!(ranges, lo:hi)
                continue
            end
        end
        lo < BADBYTE && push!(ranges, lo:lo)      # a bad byte in a list matches nothing
    end
    P.pos += 1
    if P.icase && classes & (CLS_UPPER | CLS_LOWER) ≠ 0
        classes = (classes & ~(CLS_UPPER | CLS_LOWER)) | CLS_ALPHA
    end
    return CharSet(ranges, classes; negate, icase = P.icase)
end

"Three minus signs in a list stand for one."
tripleminus(P::RegexParser) = peekbyte(P) == UInt8('-') && peekbyte(P, 1) == UInt8('-') && peekbyte(P, 2) == UInt8('-')

function bracketelement(P::RegexParser, acceptminus::Bool)
    b = peekbyte(P)
    if b == UInt8('[') && P.pos < length(P.src) && peekbyte(P, 1) ∈ b".=:"
        kind = peekbyte(P, 1)
        from = P.pos + 2
        i = from
        while true
            i + 1 > length(P.src) && throw(RegexError(UNMATCHEDBRACKET))
            P.src[i] == kind && P.src[i+1] == UInt8(']') && break
            i += 1
        end
        name = String(P.src[from:i-1])
        P.pos = i + 2
        if kind == UInt8(':')
            bit = classbit(name)
            bit == 0 && throw(RegexError("Invalid character class name"))
            return (:class, UInt32(bit))
        end
        charcount(name, P.bytemode) == 1 || throw(RegexError("Invalid collation character"))
        c = GC.@preserve name decodechar(pointer(name), ncodeunits(name), 0)[1]
        P.bytemode && (c = UInt32(codeunit(name, 1)))
        return (kind == UInt8('=') ? :equiv : :char, c)
    elseif b == UInt8('\\') && P.pos < length(P.src)
        P.pos += 1
        return (:char, nextchar!(P))
    elseif b == UInt8('-')
        if tripleminus(P)
            P.pos += 3
        else
            P.pos += 1
            acceptminus || peekbyte(P) == UInt8(']') || throw(RegexError("Invalid range end"))
        end
        return (:char, UInt32('-'))
    end
    return (:char, nextchar!(P))
end

# ----------------------------------------------------------------------------
# the automata

const N_SET, N_SPLIT, N_ASSERT, N_OPEN, N_CLOSE, N_MATCH = 0x01, 0x02, 0x03, 0x04, 0x05, 0x06

# what precedes the current position
const K_BOS, K_WORD, K_OTHER = 0x00, 0x01, 0x02

mutable struct AwkRegex
    const source::String
    const icase::Bool
    const bytemode::Bool
    const warnings::Vector{Tuple{Symbol,String}}
    # nondeterministic automaton
    const op::Vector{UInt8}
    const x::Vector{Int32}
    const y::Vector{Int32}
    const sets::Vector{CharSet}
    start::Int32
    ngroups::Int
    hasword::Bool               # uses an assertion about words
    hasassert::Bool
    # shortcuts
    isliteral::Bool
    literal::Vector{UInt8}
    onlyatstart::Bool           # every match starts at the start of the text
    nullable::Bool              # may match the empty string somewhere
    const canstart::Vector{Bool}     # per byte: can a nonempty match start with it?
    startbyte::Int              # the only byte that can start a match, or -1
    # deterministic automaton
    ready::Bool
    const bytecls::Vector{UInt8}     # class of each byte; 0xff: decode the character
    nclasses::Int
    stride::Int
    const classkey::Dict{Vector{UInt64},Int}
    const classsets::Vector{Vector{UInt64}}
    const classword::Vector{Bool}
    const cachechar::Vector{UInt32}
    const cachecls::Vector{UInt16}
    trans::Vector{Int32}
    const cores::Vector{Vector{Int32}}
    const corekind::Vector{UInt8}
    const coreopen::Vector{Bool}     # state of the unanchored scan
    const stateof::Dict{Vector{Int32},Int32}
    const startstate::Vector{Int32}  # by kind of what precedes, then unanchored
    # work space
    const mark::Vector{Int32}
    const mark2::Vector{Int32}
    stamp::Int32
    const stack::Vector{Int32}
    reached::Int
end

"""
    AwkRegex(source; icase, bytemode, gnu, intervals, literalescapes)

Compile an awk regular expression. Throws a `RegexError` when it is not valid.
"""
function AwkRegex(source::String; icase::Bool = false, bytemode::Bool = false, gnu::Bool = true,
                  intervals::Bool = true, literalescapes::Bool = false)
    warnings = Tuple{Symbol,String}[]
    text = translateregex(source, bytemode, gnu, literalescapes, warnings)
    P = RegexParser(text, 1, icase, bytemode, gnu, intervals, CharSet[], 0)
    tree = parsealt(P, 0)
    re = AwkRegex(source, icase, bytemode, warnings, UInt8[], Int32[], Int32[], P.sets, 0, P.ngroups,
                  false, false, false, UInt8[], false, false, fill(false, 256), -1,
                  false, fill(0xff, 256), 0, 0, Dict{Vector{UInt64},Int}(), Vector{UInt64}[], Bool[],
                  UInt32[], UInt16[], Int32[], Vector{Int32}[], UInt8[], Bool[], Dict{Vector{Int32},Int32}(),
                  Int32[], Int32[], Int32[], 0, Int32[], 0)
    findliteral!(re, tree, P)
    final = newnode!(re, N_MATCH, 0, 0)
    re.start = build!(re, tree, final)
    return re
end

const REGEXMETA = b".*+(){}[]|?^$\\"

"""
Translate the escape sequences that stand for a character. What they stand for is
then parsed like any other character, so that `/a\\052/` means `/a*/`; with
`literalescapes` it is taken literally instead.
"""
function translateregex(source::String, bytemode::Bool, gnu::Bool, literalescapes::Bool, warnings)
    bytes = codeunits(source)
    n = length(bytes)
    checkbracketclass(source, warnings)
    findfirst(==(UInt8('\\')), bytes) ≡ nothing && return Vector{UInt8}(bytes)
    out = sizehint!(UInt8[], n)
    i = 1
    while i ≤ n
        b = bytes[i]
        if b ≠ UInt8('\\')
            push!(out, b)
            i += 1
            continue
        end
        i += 1
        if i > n
            push!(out, UInt8('\\'))
            break
        end
        c = bytes[i]
        if c ∈ b"abfnrtvxu01234567"
            before = length(out)
            i, ok = parseescape!(out, bytes, i, bytemode, warnings)
            if !ok                      # an invalid code point stands for a literal `?`
                resize!(out, before)
                append!(out, b"\\?")
            elseif literalescapes && length(out) == before + 1 && c ∈ b"xu01234567" && out[end] ∈ REGEXMETA
                Base.insert!(out, length(out), UInt8('\\'))
            end
        elseif c == UInt8('8') || c == UInt8('9')
            push!(out, c)
            i += 1
            push!(warnings, (Symbol("re\\", Char(c)), "regexp escape sequence `\\$(Char(c))' treated as plain `$(Char(c))'"))
        elseif c == UInt8('y') && gnu
            append!(out, b"\\b")
            i += 1
        else
            known = gnu ? b"<>`'BywWsS{}()|*+?.^$\\[]/-" : b"{}()|*+?.^$\\[]/-"
            c ∈ known || push!(warnings, (Symbol("re\\", Char(c)), "regexp escape sequence `\\$(Char(c))' is not a known regexp operator"))
            push!(out, UInt8('\\'), c)
            i += 1
        end
    end
    return out
end

"`/[:alpha:]/` is nearly always a slip for `/[[:alpha:]]/`."
function checkbracketclass(source::String, warnings)
    b = codeunits(source)
    n = length(b)
    i = 1
    while i ≤ n
        if b[i] == UInt8('\\')
            i += 2
            continue
        elseif b[i] ≠ UInt8('[')
            i += 1
            continue
        end
        if i < n && b[i+1] == UInt8(':')
            j = findnext(==(UInt8(']')), b, i + 2)
            if j ≢ nothing && b[j-1] == UInt8(':') && j - 1 > i + 1 && classbit(String(b[i+2:j-2])) ≠ 0
                name = String(b[i:j])
                push!(warnings, (Symbol(name), "regexp component `$name' should probably be `[$name]'"))
            end
        end
        # skip the bracket expression
        i += 1
        i ≤ n && b[i] == UInt8('^') && (i += 1)
        i ≤ n && b[i] == UInt8(']') && (i += 1)
        while i ≤ n && b[i] ≠ UInt8(']')
            if b[i] == UInt8('\\')
                i += 1
            elseif b[i] == UInt8('[') && i < n && b[i+1] ∈ b":.="
                k = i + 2
                while k < n && !(b[k] == b[i+1] && b[k+1] == UInt8(']'))
                    k += 1
                end
                k < n && (i = k + 1)
            end
            i += 1
        end
        i += 1
    end
end

function newnode!(re::AwkRegex, op::UInt8, x::Integer, y::Integer)
    push!(re.op, op); push!(re.x, x); push!(re.y, y)
    return Int32(length(re.op))
end

function build!(re::AwkRegex, t::RNode, next::Int32)::Int32
    k = t.kind
    if k == R_EMPTY
        return next
    elseif k == R_SET
        return newnode!(re, N_SET, t.n, next)
    elseif k == R_CAT
        for i ∈ length(t.kids):-1:1
            next = build!(re, t.kids[i], next)
        end
        return next
    elseif k == R_ALT
        # earlier alternatives go first, except that an empty first one yields to the second
        entry = build!(re, t.kids[1], next)
        for i ∈ 2:length(t.kids)
            other = build!(re, t.kids[i], next)
            entry = i == 2 && t.kids[1].kind == R_EMPTY ? newnode!(re, N_SPLIT, other, entry) :
                    newnode!(re, N_SPLIT, entry, other)
        end
        return entry
    elseif k == R_STAR
        s = newnode!(re, N_SPLIT, 0, next)
        re.x[s] = build!(re, t.kids[1], s)
        return s
    elseif k == R_OPT
        return newnode!(re, N_SPLIT, build!(re, t.kids[1], next), next)
    elseif k == R_GROUP
        c = newnode!(re, N_CLOSE, t.flag ? -t.n : t.n, next)
        return newnode!(re, N_OPEN, t.n, build!(re, t.kids[1], c))
    else
        re.hasassert = true
        t.n ≥ A_WBEG && (re.hasword = true)
        return newnode!(re, N_ASSERT, t.n, next)
    end
end

"Recognize an expression without operators, which plain search can handle."
function findliteral!(re::AwkRegex, t::RNode, P::RegexParser)
    kids = t.kind == R_CAT ? t.kids : t.kind == R_SET ? RNode[t] : return
    for k ∈ kids
        k.kind == R_SET || return
        s = P.sets[k.n]
        single = !s.negate && !s.icase && s.classes == 0 && length(s.ranges) == 1 && length(s.ranges[1]) == 1
        (single && first(s.ranges[1]) < BADBYTE) || return
    end
    for k ∈ kids
        c = first(P.sets[k.n].ranges[1])
        P.bytemode ? push!(re.literal, c % UInt8) : pushchar!(re.literal, c)
    end
    re.isliteral = true
    return
end

"Set up the deterministic automaton: classes of the ASCII characters and start states."
function prepare!(re::AwkRegex)
    n = length(re.op)
    resize!(re.mark, n); fill!(re.mark, 0)
    resize!(re.mark2, n); fill!(re.mark2, 0)
    resize!(re.cachechar, 256); fill!(re.cachechar, 0xffffffff)
    resize!(re.cachecls, 256); fill!(re.cachecls, 0)
    re.stride = 32
    for b ∈ 0x00:(re.bytemode ? 0xff : 0x7f)
        k = charclassof!(re, UInt32(b))
        re.bytecls[b+1] = min(k, 0xff)
    end
    resetstates!(re)
    # which bytes can start a match, and can the empty string match?
    later, nulllater = reach(re, K_OTHER)
    sets, null = reach(re, K_BOS)
    re.onlyatstart = isempty(later) && !nulllater
    re.nullable = null || nulllater
    beyond = any(s -> matchesbeyondascii(re.sets[s]), sets)
    for b ∈ 0:255
        re.canstart[b+1] = b < 0x80 || re.bytemode ?
            any(s -> inclass(re, s, charclassof!(re, UInt32(b))), sets) : beyond
    end
    count(re.canstart) == 1 && (re.startbyte = findfirst(re.canstart) - 1)
    re.ready = true
    return
end

matchesbeyondascii(s::CharSet) = s.negate || s.classes ≠ 0 || s.notclasses ≠ 0 || s.icase || any(r -> last(r) ≥ 0x80, s.ranges)

"Sets that can be tested first after the start node, and whether the empty string can match."
function reach(re::AwkRegex, kind::UInt8)
    seen = falses(length(re.op))
    todo = Int32[re.start]
    sets = Int[]
    null = false
    while !isempty(todo)
        i = pop!(todo)
        seen[i] && continue
        seen[i] = true
        op = re.op[i]
        if op == N_SET
            push!(sets, re.x[i])
        elseif op == N_SPLIT
            push!(todo, re.y[i], re.x[i])
        elseif op == N_MATCH
            null = true
        elseif op == N_ASSERT
            (re.x[i] ≠ A_BOS || kind == K_BOS) && push!(todo, re.y[i])
        else
            push!(todo, re.y[i])
        end
    end
    return unique!(sets), null
end

@inline inclass(re::AwkRegex, set::Integer, cls::Int) =
    (@inbounds re.classsets[cls][((set-1)>>>6)+1] >>> ((set - 1) & 63)) & 1 ≠ 0

"The class of a character, created when no character with the same behavior came by."
function charclassof!(re::AwkRegex, c::UInt32)
    nsets = length(re.sets)
    key = zeros(UInt64, (nsets >>> 6) + 1)
    for s ∈ 1:nsets
        member(re.sets[s], c, re.bytemode) && (key[((s-1)>>>6)+1] |= UInt64(1) << ((s - 1) & 63))
    end
    word = re.hasword && c < BADBYTE && (re.bytemode ? c < 0x80 && isword(c) : isword(c))
    word && (key[(nsets>>>6)+1] |= UInt64(1) << 63)
    nsets & 63 == 63 && push!(key, UInt64(word))
    k = get(re.classkey, key, 0)
    k ≠ 0 && return k
    k = re.nclasses += 1
    re.classkey[key] = k
    push!(re.classsets, key)
    push!(re.classword, word)
    if k + 1 > re.stride                    # widen the table, keeping its states
        old = re.stride
        re.stride *= 2
        wide = zeros(Int32, re.stride * length(re.cores))
        for s ∈ 0:length(re.cores)-1
            copyto!(wide, s * re.stride + 1, re.trans, s * old + 1, old)
        end
        re.trans = wide
    end
    return k
end

@noinline function lookupclass!(re::AwkRegex, c::UInt32)
    slot = Int(c & 0xff) + 1
    @inbounds re.cachechar[slot] == c && return Int(re.cachecls[slot])
    k = charclassof!(re, c)
    re.cachechar[slot] = c
    re.cachecls[slot] = k
    return k
end

const MAXSTATES = 4000
const DEADSTATE = Int32(1)

function resetstates!(re::AwkRegex)
    empty!(re.cores); empty!(re.corekind); empty!(re.coreopen); empty!(re.stateof); empty!(re.trans)
    findstate!(re, Int32[], K_OTHER, false)                  # the dead state is number 1
    resize!(re.startstate, 6)
    for open ∈ (false, true), kind ∈ (K_BOS, K_WORD, K_OTHER)
        re.startstate[Int(kind)+1+3*open] = findstate!(re, Int32[re.start], kind, open)
    end
end

function findstate!(re::AwkRegex, core::Vector{Int32}, kind::UInt8, open::Bool)
    re.hasassert || (kind = K_OTHER)
    re.hasword || kind == K_BOS || (kind = K_OTHER)
    key = push!(copy(core), Int32(kind) | Int32(open) << 2)
    s = get(re.stateof, key, Int32(0))
    s ≠ 0 && return s
    push!(re.cores, core); push!(re.corekind, kind); push!(re.coreopen, open)
    s = Int32(length(re.cores))
    re.stateof[key] = s
    append!(re.trans, Iterators.repeated(Int32(0), re.stride))
    return s
end

@inline function holds(a::Int32, before::UInt8, after::UInt8)
    a == A_BOS && return before == K_BOS
    a == A_EOS && return after == K_BOS                      # here K_BOS stands for the end
    w1 = before == K_WORD
    w2 = after == K_WORD
    return a == A_WBEG ? !w1 && w2 : a == A_WEND ? w1 && !w2 : a == A_INWORD ? w1 && w2 : !w1 && !w2
end

"""
Fill in the transition of state `s` on class `cls` ( 0: end of the text ). An entry
is twice the number of the next state, plus one when the text up to here matches.
"""
@noinline function transition!(re::AwkRegex, s::Int32, cls::Int)
    core = re.cores[s]
    before = re.corekind[s]
    open = re.coreopen[s]
    after = cls == 0 ? K_BOS : re.classword[cls] ? K_WORD : K_OTHER
    stamp = re.stamp += Int32(1)
    stack = empty!(re.stack)
    next = Int32[]
    matched = false
    for k ∈ core
        push!(stack, k)
        while !isempty(stack)
            i = pop!(stack)
            re.mark[i] == stamp && continue
            re.mark[i] = stamp
            op = re.op[i]
            if op == N_SET
                if cls ≠ 0 && inclass(re, re.x[i], cls)
                    t = re.y[i]
                    if re.mark2[t] ≠ stamp
                        re.mark2[t] = stamp
                        push!(next, t)
                    end
                end
            elseif op == N_SPLIT
                push!(stack, re.y[i], re.x[i])
            elseif op == N_MATCH
                matched = true
            elseif op == N_ASSERT
                holds(re.x[i], before, after) && push!(stack, re.y[i])
            else
                push!(stack, re.y[i])
            end
        end
    end
    if open && cls ≠ 0 && re.mark2[re.start] ≠ stamp
        push!(next, re.start)
    end
    entry = Int32(matched)
    if cls ≠ 0
        sort!(next)
        if length(re.cores) ≥ MAXSTATES
            resetstates!(re)
            t = isempty(next) ? DEADSTATE : findstate!(re, next, after, open)
            return entry | t << 1                             # `s` no longer exists
        end
        t = isempty(next) ? DEADSTATE : findstate!(re, next, after, open)
        entry |= t << 1
    else
        entry |= DEADSTATE << 1
    end
    re.trans[(s-1)*re.stride+cls+1] = entry
    return entry
end

@inline function classat(re::AwkRegex, p::Ptr{UInt8}, n::Int, i::Int)
    b = unsafe_load(p, i + 1)
    cls = Int(@inbounds re.bytecls[b+1])
    cls ≠ 0xff && return (cls, 1)
    (b < 0x80 || re.bytemode) && return (lookupclass!(re, UInt32(b)), 1)   # more than 254 classes
    c, len = decodechar(p, n, i)
    return (lookupclass!(re, c), len)
end

"What precedes byte offset `i`."
function kindbefore(re::AwkRegex, p::Ptr{UInt8}, n::Int, i::Int)
    i == 0 && return K_BOS
    re.hasword || return K_OTHER
    if re.bytemode || unsafe_load(p, i) < 0x80
        b = unsafe_load(p, i)
        return b < 0x80 && isword(UInt32(b)) ? K_WORD : K_OTHER
    end
    j = i - 1
    while j > 0 && i - j < 6 && iscont(unsafe_load(p, j + 1))
        j -= 1
    end
    c, len = decodechar(p, n, j)
    return j + len == i && c < BADBYTE && isword(c) ? K_WORD : K_OTHER
end

"End of the longest match that starts at `i`, or -1. Leaves in `re.reached` how far it looked."
function longest(re::AwkRegex, p::Ptr{UInt8}, n::Int, i::Int, s::Int32)
    last = -1
    while i < n
        b = unsafe_load(p, i + 1)
        cls = Int(@inbounds re.bytecls[b+1])
        len = 1
        cls == 0xff && ((cls, len) = classat(re, p, n, i))
        e = @inbounds re.trans[(s-1)*re.stride+cls+1]
        e == 0 && (e = transition!(re, s, cls))
        e & 1 ≠ 0 && (last = i)
        s = e >> 1
        if s == DEADSTATE
            re.reached = i
            return last
        end
        i += len
    end
    re.reached = n
    e = @inbounds re.trans[(s-1)*re.stride+1]
    e == 0 && (e = transition!(re, s, 0))
    return e & 1 ≠ 0 ? n : last
end

"Whether the expression matches anywhere from `i` on."
function exists(re::AwkRegex, p::Ptr{UInt8}, n::Int, i::Int)
    s = re.startstate[Int(kindbefore(re, p, n, i))+4]
    s0 = s
    s1 = re.startstate[Int(K_OTHER)+4]
    skip = !re.nullable && !re.hasword
    while i < n
        if skip && (s == s1 || s == s0)     # nothing under way: go to the next possible start
            j = nextstart(re, p, n, i)
            j == n && return false
            if j > i
                i = j
                s = s1
            end
        end
        b = unsafe_load(p, i + 1)
        cls = Int(@inbounds re.bytecls[b+1])
        len = 1
        cls == 0xff && ((cls, len) = classat(re, p, n, i))
        e = @inbounds re.trans[(s-1)*re.stride+cls+1]
        e == 0 && (e = transition!(re, s, cls))
        e & 1 ≠ 0 && return true
        s = e >> 1
        i += len
    end
    e = @inbounds re.trans[(s-1)*re.stride+1]
    e == 0 && (e = transition!(re, s, 0))
    return e & 1 ≠ 0
end

"First offset from `i` on whose byte can start a match, or `n`."
@inline function nextstart(re::AwkRegex, p::Ptr{UInt8}, n::Int, i::Int)
    if re.startbyte ≥ 0
        return findbyte(p, n, i, re.startbyte % UInt8)
    end
    canstart = re.canstart
    while i < n && !(@inbounds canstart[unsafe_load(p, i + 1)+1])
        i += 1
    end
    return i
end

"Offset of the first byte `b` at or after offset `i`, or `n`."
@inline function findbyte(p::Ptr{UInt8}, n::Int, i::Int, b::UInt8)
    pat = 0x0101010101010101 * UInt64(b)
    while i + 8 ≤ n
        x = unsafe_load(Ptr{UInt64}(p + i)) ⊻ pat
        z = (x - 0x0101010101010101) & ~x & 0x8080808080808080
        z ≠ 0 && return i + (trailing_zeros(ltoh(z)) >>> 3)
        i += 8
    end
    while i < n
        unsafe_load(p, i + 1) == b && return i
        i += 1
    end
    return n
end

"Offset of the bytes `lit` at or after `i`, or -1."
findliteral(p::Ptr{UInt8}, n::Int, i::Int, lit::Vector{UInt8}) =
    GC.@preserve lit findliteral(p, n, i, pointer(lit), length(lit))
function findliteral(p::Ptr{UInt8}, n::Int, i::Int, q::Ptr{UInt8}, m::Int)
    m == 0 && return i
    b = unsafe_load(q)
    top = n - m + 1
    while i < top
        i = findbyte(p, top, i, b)
        i ≥ top && return -1
        k = 1
        while k < m && unsafe_load(p, i + k + 1) == unsafe_load(q, k + 1)
            k += 1
        end
        k == m && return i
        i += 1
    end
    return -1
end

"""
    matches(re, s) -> Bool

Whether `re` matches somewhere in the string `s`.
"""
matches(re::AwkRegex, s::String) = GC.@preserve s matches(re, pointer(s), ncodeunits(s))
function matches(re::AwkRegex, p::Ptr{UInt8}, n::Int)
    re.isliteral && return findliteral(p, n, 0, re.literal) ≥ 0
    re.ready || prepare!(re)
    re.onlyatstart && return longest(re, p, n, 0, re.startstate[1]) ≥ 0
    return exists(re, p, n, 0)
end

"""
    search(re, p, n, from) -> (start, stop)

Offsets of the leftmost longest match at or after byte offset `from`, or `(-1, -1)`.
"""
function search(re::AwkRegex, p::Ptr{UInt8}, n::Int, from::Int)
    if re.isliteral
        i = findliteral(p, n, from, re.literal)
        return i < 0 ? (-1, -1) : (i, i + length(re.literal))
    end
    re.ready || prepare!(re)
    if re.onlyatstart
        from == 0 || return (-1, -1)
        e = longest(re, p, n, 0, re.startstate[1])
        return e < 0 ? (-1, -1) : (0, e)
    end
    i = from
    work = 0
    while true
        if !re.nullable
            i = nextstart(re, p, n, i)
            i ≥ n && return (-1, -1)
        end
        e = longest(re, p, n, i, re.startstate[Int(kindbefore(re, p, n, i))+1])
        e ≥ 0 && return (i, e)
        i ≥ n && return (-1, -1)
        work += re.reached - i + 1
        i += charwidth(p, n, i, re.bytemode)
        if work > 4 * (n - from) + 200       # too many false starts
            exists(re, p, n, i) || return (-1, -1)
            return leftmost(re, p, n, i)
        end
    end
end
search(re::AwkRegex, s::String, from::Int = 0) = GC.@preserve s search(re, pointer(s), ncodeunits(s), from)

"""
The same as `search`, in time proportional to the length of the text whatever the
expression: all starts are followed at once, each state keeping its earliest start.
"""
function leftmost(re::AwkRegex, p::Ptr{UInt8}, n::Int, from::Int)
    nodes = Int32[]; starts = Int[]
    nodes2 = Int32[]; starts2 = Int[]
    before = kindbefore(re, p, n, from)
    beststart = -1; bestend = -1
    i = from
    stack = Int32[]
    while true
        cls, len = i < n ? classat(re, p, n, i) : (0, 1)
        after = cls == 0 ? K_BOS : re.classword[cls] ? K_WORD : K_OTHER
        stamp = re.stamp += Int32(1)
        empty!(nodes2); empty!(starts2)
        if beststart < 0
            push!(nodes, re.start); push!(starts, i)
        end
        for k ∈ eachindex(nodes)
            st = starts[k]
            beststart ≥ 0 && st > beststart && break
            push!(empty!(stack), nodes[k])
            while !isempty(stack)
                j = pop!(stack)
                re.mark[j] == stamp && continue
                re.mark[j] = stamp
                op = re.op[j]
                if op == N_SET
                    if cls ≠ 0 && inclass(re, re.x[j], cls)
                        t = re.y[j]
                        if re.mark2[t] ≠ stamp
                            re.mark2[t] = stamp
                            push!(nodes2, t); push!(starts2, st)
                        end
                    end
                elseif op == N_SPLIT
                    push!(stack, re.y[j], re.x[j])
                elseif op == N_MATCH
                    if beststart < 0 || st ≤ beststart
                        beststart = st; bestend = i
                    end
                elseif op == N_ASSERT
                    holds(re.x[j], before, after) && push!(stack, re.y[j])
                else
                    push!(stack, re.y[j])
                end
            end
        end
        nodes, nodes2 = nodes2, nodes
        starts, starts2 = starts2, starts
        (i ≥ n || (isempty(nodes) && beststart ≥ 0)) && return (beststart, bestend)
        i += len
        before = after
    end
end

# ----------------------------------------------------------------------------
# parenthesized parts of a match

"""
    captures(re, s, from, to) -> Vector{Int}

Offsets of the parts of the match of `re` at `from:to` in `s` that the parenthesized
subexpressions matched: start and end for the whole match and for each group, -1 for
a group that took no part.
"""
function captures(re::AwkRegex, s::String, from::Int, to::Int)
    regs = fill(-1, 2 * re.ngroups + 2)
    regs[1] = from; regs[2] = to
    re.ngroups == 0 && return regs
    re.ready || prepare!(re)
    GC.@preserve s begin
        p = pointer(s)
        n = ncodeunits(s)
        viable = viablenodes(re, p, n, from, to)
        ok(node, pos) = (@inbounds viable[((node-1)>>>6)+1, pos-from+1] >>> ((node - 1) & 63)) & 1 ≠ 0
        prev = copy(regs)
        seen = Int32[]
        node = re.start
        pos = from
        while true
            op = re.op[node]
            if op == N_MATCH
                break
            elseif op == N_SET
                node = re.y[node]
                pos += charwidth(p, n, pos, re.bytemode)
                empty!(seen)
                continue
            elseif op == N_OPEN
                k = 2 * re.x[node] + 1
                regs[k] = pos; regs[k+1] = -1
            elseif op == N_CLOSE
                optional = re.x[node] < 0
                k = 2 * abs(re.x[node]) + 1
                if regs[k] < pos
                    regs[k+1] = pos
                    copyto!(prev, regs)
                elseif optional && prev[k] ≠ -1
                    copyto!(regs, prev)     # an empty round of a repeated group does not count
                else
                    regs[k+1] = pos
                end
            end
            node ∈ seen || push!(seen, node)
            if op == N_SPLIT
                a, b = re.x[node], re.y[node]
                node = !ok(a, pos) ? b : (a ∈ seen && ok(b, pos)) ? b : a
            else
                node = re.y[node]
            end
        end
    end
    return regs
end

"For every offset of a match, the nodes from which its end can still be reached."
function viablenodes(re::AwkRegex, p::Ptr{UInt8}, n::Int, from::Int, to::Int)
    nn = length(re.op)
    nw = ((nn - 1) >>> 6) + 1
    v = zeros(UInt64, nw, to - from + 1)
    preds = [Int32[] for _ ∈ 1:nn]          # nodes with an empty step to each node
    setnodes = Int32[]
    for i ∈ 1:nn
        op = re.op[i]
        if op == N_SET
            push!(setnodes, i)
        elseif op ≠ N_MATCH
            push!(preds[re.y[i]], i)
            op == N_SPLIT && re.x[i] ≠ re.y[i] && push!(preds[re.x[i]], i)
        end
    end
    final = Int32(findfirst(==(N_MATCH), re.op))
    # offsets at which a character of the match starts
    offs = Int[from]
    i = from
    while i < to
        i += charwidth(p, n, i, re.bytemode)
        push!(offs, i)
    end
    todo = Int32[]
    has(node, col) = (@inbounds v[((node-1)>>>6)+1, col] >>> ((node - 1) & 63)) & 1 ≠ 0
    add!(node, col) = (@inbounds v[((node-1)>>>6)+1, col] |= UInt64(1) << ((node - 1) & 63))
    for k ∈ length(offs):-1:1
        pos = offs[k]
        col = pos - from + 1
        cls = pos < n ? classat(re, p, n, pos)[1] : 0
        empty!(todo)
        if k == length(offs)
            add!(final, col)
            push!(todo, final)
        else
            nextcol = offs[k+1] - from + 1
            for i ∈ setnodes
                if inclass(re, re.x[i], cls) && has(re.y[i], nextcol)
                    add!(i, col)
                    push!(todo, i)
                end
            end
        end
        before = kindbefore(re, p, n, pos)
        after = cls == 0 ? K_BOS : re.classword[cls] ? K_WORD : K_OTHER
        while !isempty(todo)
            t = pop!(todo)
            for i ∈ preds[t]
                has(i, col) && continue
                re.op[i] == N_ASSERT && !holds(re.x[i], before, after) && continue
                add!(i, col)
                push!(todo, i)
            end
        end
    end
    return v
end

# ----------------------------------------------------------------------------
# escape sequences, shared with string constants

hexvalue(b::UInt8) = 0x30 ≤ b ≤ 0x39 ? Int(b - 0x30) : 0x61 ≤ (b | 0x20) ≤ 0x66 ? Int((b | 0x20) - 0x57) : -1

"""
    parseescape!(out, bytes, i, bytemode, warnings) -> (next, ok)

Append to `out` what the escape sequence stands for whose letter or digit is at
index `i`. `ok` is false for a `\\u` that names no character.
"""
function parseescape!(out::Vector{UInt8}, bytes, i::Int, bytemode::Bool, warnings)
    n = length(bytes)
    c = bytes[i]
    if c == UInt8('x') || c == UInt8('u')
        limit = c == UInt8('x') ? 2 : 8
        v = 0; k = 0
        while k < limit && i + k + 1 ≤ n && (h = hexvalue(bytes[i+k+1])) ≥ 0
            v = 16v + h
            k += 1
        end
        if k == 0
            push!(warnings, (:always, "no hex digits in `\\$(Char(c))' escape sequence"))
            push!(out, c)
            return (i + 1, true)
        end
        if c == UInt8('x')
            push!(out, v % UInt8)
        elseif v > 0x7fffffff || 0xd800 ≤ v ≤ 0xdfff || (bytemode && v ≥ 0x80)
            push!(warnings, (:always, "invalid `\\u' escape sequence"))
            push!(out, UInt8('?'))
            return (i + k + 1, false)
        else
            pushchar!(out, UInt32(v))
        end
        return (i + k + 1, true)
    elseif 0x30 ≤ c ≤ 0x37
        v = 0; k = 0
        while k < 3 && i + k ≤ n && 0x30 ≤ bytes[i+k] ≤ 0x37
            v = 8v + (bytes[i+k] - 0x30)
            k += 1
        end
        push!(out, v % UInt8)
        return (i + k, true)
    end
    b = c == UInt8('a') ? 0x07 : c == UInt8('b') ? 0x08 : c == UInt8('f') ? 0x0c : c == UInt8('n') ? 0x0a :
        c == UInt8('r') ? 0x0d : c == UInt8('t') ? 0x09 : c == UInt8('v') ? 0x0b : c
    push!(out, b)
    return (i + 1, true)
end
