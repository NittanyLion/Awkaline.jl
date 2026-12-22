# The state of a running program, conversions between kinds of values, and messages.

"A regular expression at one place in the program, or as a value."
mutable struct RegexSlot
    text::String
    plain::Union{Nothing,AwkRegex}
    folded::Union{Nothing,AwkRegex}         # for `IGNORECASE`
    const checked::Bool                     # it is part of the program, whose parser gave the warnings
end
RegexSlot(text::String, checked::Bool = false) = RegexSlot(text, nothing, nothing, checked)

"A node of the program in the form in which it is executed."
mutable struct Op{N}
    op::Int32
    line::Int32
    i::Int
    count::Int                              # executions, for a profile
    args::Vector{Op{N}}
    val::Value{N}
    obj::Any
    cell::Cell{N}
    a::Op{N}
    b::Op{N}
    c::Op{N}
    Op{N}(op::Integer, line::Integer) where {N} = new{N}(op, line, 0, 0, Op{N}[], uninit(N), nothing)
end

mutable struct Func{N}
    const name::String
    const params::Vector{String}
    const src::Int
    const line::Int
    count::Int
    body::Op{N}
    Func{N}(name, params, src, line) where {N} = new{N}(name, params, src, line, 0)
end

mutable struct RuleOp{N}
    const patterns::Vector{Op{N}}
    const body::Union{Nothing,Op{N}}
    const rule::Rule
    tried::Int                              # how often the pattern was looked at, and
    taken::Int                              # how often the action was carried out
end

"An error that ends the program; its message has been printed."
struct AwkFatal <: Exception
    status::Int
end

"Leaves a user function that was called inside an expression: `next`, `nextfile`, `exit`."
struct Leave <: Exception
    code::Int
end

"Output has nowhere to go any more, as when `head` has read enough."
struct BrokenPipe <: Exception end

# built-in variables that need work when they are read or assigned
const S_NONE = 0x00
for (i, name) ∈ enumerate(SPECIALNAMES)
    @eval const $(Symbol("S_", name)) = $(UInt8(i))
end

# results of executing a statement
const X_NORMAL, X_BREAK, X_CONTINUE, X_NEXT, X_NEXTFILE, X_EXIT, X_RETURN = 0, 1, 2, 3, 4, 5, 6

# ways to divide a record into fields
const FS_BLANK, FS_CHAR, FS_EACH, FS_REGEX, FS_WIDTHS, FS_PATTERN, FS_CSV, FS_NONE, FS_LINES = 1, 2, 3, 4, 5, 6, 7, 8, 9
const RS_CHAR, RS_PARAGRAPH, RS_REGEX, RS_CSV, RS_ALL = 1, 2, 3, 4, 5

"How a string is divided into fields."
mutable struct Splitter
    mode::Int
    byte::UInt8
    regex::Union{Nothing,RegexSlot}
    widths::Vector{Tuple{Int,Int}}          # characters to skip and to take; −1: all
    blanklines::Bool                        # newlines separate fields too
end
Splitter(mode::Int; byte::UInt8 = 0x20, regex = nothing) = Splitter(mode, byte, regex, Tuple{Int,Int}[], false)

mutable struct Interp{N}
    const opts::Options
    const prog::Program
    const name::String                      # of the program, in messages
    const world::Any                        # where the program runs: directory, streams, processes
    # variables and functions
    const globals::Dict{String,Cell{N}}
    const names::Vector{String}             # of the global variables, in the order in which they came
    const special::Vector{Cell{N}}
    const funcs::Dict{String,Func{N}}
    const stack::Vector{Cell{N}}            # parameters and local variables
    base::Int
    top::Int
    const calls::Vector{Op{N}}              # calls being executed, and their functions
    const active::Vector{Func{N}}
    const bases::Vector{Int}
    retval::Value{N}
    const vals::Vector{Value{N}}            # arguments being collected
    begins::Vector{RuleOp{N}}
    mains::Vector{RuleOp{N}}
    ends::Vector{RuleOp{N}}
    beginfiles::Vector{RuleOp{N}}
    endfiles::Vector{RuleOp{N}}
    # position in the program
    line::Int
    src::Int
    rulekind::Symbol
    running::Bool
    exitcode::Int
    exiting::Bool
    incompare::Bool                         # in a function that compares array elements
    # the record
    rec::Value{N}
    record::String
    recok::Bool                             # `rec` agrees with the fields
    fields::Vector{Value{N}}
    starts::Vector{Int}
    stops::Vector{Int}
    parsed::Int                             # number of fields found so far
    scan::Int                               # where to look for the next one
    nf::Int                                 # number of fields, −1 when not known yet
    nr::Int
    fnr::Int
    splitter::Splitter
    # decoded built-in variables
    icase::Bool
    ofs::String
    ors::String
    subsep::String
    convfmt::String
    ofmt::String
    rsmode::Int
    rsbyte::UInt8
    rsregex::Union{Nothing,RegexSlot}
    binmode::Int
    badassign::Bool                         # a wrong name in option `-v`
    # input and output
    out::Any
    streams::Any
    input::Any                              # the reader of the current data file
    argi::Int
    const given::Set{String}                # arguments, for `--sandbox`
    noargs::Bool
    inputdone::Bool
    # other
    const regexes::Dict{String,RegexSlot}
    const formats::Vector{UInt8}
    const spec::Spec
    locale::NumLocale
    mode::NumMode
    random::Any
    seed::N
    arithmetic::Any                         # precision and rounding under `-M`
    const warned::Set{Symbol}
    textok::Bool                            # no need to look for bytes that are no characters
    # position of a character found last, to speed up `substr` on text that is not ASCII
    laststr::String
    lastcount::Int
    lastchar::Int
    lastbyte::Int
    catalogs::Any
    extensions::Any
    clock::Any                              # local time
end

"The state of a program before it is read."
function newinterp(::Type{N}, opts::Options, prog::Program, world, name::String) where {N}
    special = [Cell{N}(untyped(N), UInt8(i), s) for (i, s) ∈ enumerate(SPECIALNAMES)]
    for id ∈ (S_NF, S_NR, S_FNR)
        special[id].val = number(N, 0)
    end
    rules() = RuleOp{N}[]
    locale = NumLocale(opts.uselocale || opts.posix, world.env)
    return Interp{N}(opts, prog, name, world,
        Dict{String,Cell{N}}(), String[], special, Dict{String,Func{N}}(), Cell{N}[], 0, 0, Op{N}[], Func{N}[], Int[],
        uninit(N), Value{N}[], rules(), rules(), rules(), rules(), rules(),
        0, 0, :begin, false, 0, false, false,
        nofield(N), "", true, Value{N}[], Int[], Int[], 0, 0, -1, 0, 0, Splitter(FS_BLANK),
        false, " ", "\n", "\x1c", "%.6g", "%.6g", RS_CHAR, 0x0a, nothing, 0, false,
        nothing, StreamTable(), nothing, 1, Set{String}(), true, false,
        Dict{String,RegexSlot}(), UInt8[], Spec('g'), locale, NumMode(opts.nondecimal, opts.posix, locale.usepoint == UInt8(',')), nothing, mknum(N, 1),
        N ≡ Float64 ? nothing : Arithmetic(), Set{Symbol}(), opts.bytemode, "", 0, 0, 0, nothing, nothing, nothing)
end

# ----------------------------------------------------------------------------
# messages

"Where in the program and in the data we are, for a message."
function location(I::Interp)
    out = ""
    if I.line > 0 && I.src > 0
        name = I.prog.sources[I.src].name
        out = string(isempty(name) ? "cmd. line" : name, ":", I.line, ": ")
    end
    if I.fnr > 0
        file = strvalue(I, readspecial(I, S_FILENAME))
        out = string(out, "(FILENAME=", file, " FNR=", I.fnr, ") ")
    end
    return out
end

function message(I::Interp, kind::String, text::String)
    flushout(I)
    printerr(I.world, string(I.name, ": ", location(I), kind, ": ", text, "\n"))
    return
end

@noinline fatal(I::Interp, text::String) = (message(I, "fatal", text); throw(AwkFatal(2)))
@noinline warn(I::Interp, text::String) = (message(I, "warning", text); nothing)
@noinline function warnonce(I::Interp, key::Symbol, text::String)
    key ∈ I.warned && return
    push!(I.warned, key)
    warn(I, text)
end
"Pass on the warnings that came with a string or regular expression."
function givewarnings(I::Interp, warnings::Vector{Tuple{Symbol,String}})
    for (key, msg) ∈ warnings
        if key ≠ :lint && key ≠ :always
            key ∈ I.warned && continue
            push!(I.warned, key)
        end
        startswith(String(key), "lint") ? lint(I, msg) : warn(I, msg)
    end
end
"Point out, once, that a string has bytes that are not part of a character."
@inline checktext(I::Interp, s::String) = (I.textok || isascii(s) || isvalid(s) || invalidtext(I); nothing)
@noinline function invalidtext(I::Interp)
    I.textok = true
    warn(I, "Invalid multibyte data detected. There may be a mismatch between your data and your locale")
end

function lintonce(I::Interp, key::Symbol, text::String)
    key ∈ I.warned && return
    push!(I.warned, key)
    lint(I, text)
end
"Warnings about dubious constructions, given when `--lint` is in effect."
@noinline function lint(I::Interp, text::String)
    if I.opts.lintfatal
        message(I, "fatal", text)
        throw(AwkFatal(2))
    end
    warn(I, text)
end

# ----------------------------------------------------------------------------
# conversions

islocal(o::Op) = o.op == OP_LVAR

"The name of the array in a cell, with the chain of parameters through which it came."
function arrayname(I::Interp, cell::Cell)
    v = resolve(cell.val)
    A = v.tag == T_ARRAY ? v.obj::AwkArray : nothing
    k = 0
    for j ∈ length(I.active):-1:1
        hi = j == length(I.active) ? I.top : I.bases[j+1]
        for i ∈ I.bases[j]+1:min(I.bases[j] + length(I.active[j].params), length(I.stack))
            I.stack[i] ≡ cell && (k = i - I.bases[j]; @goto found)
        end
    end
    return A ≡ nothing ? cell.name : fullname(A)
    @label found
    depth = something(findlast(b -> any(i -> I.stack[i] ≡ cell, b+1:b+k), I.bases), length(I.active))
    first = I.active[depth].params[k]
    chain = String[]
    while depth ≥ 1
        args = I.calls[depth].args
        k ≤ length(args) || return first
        arg = args[k]
        if arg.op == OP_LVAR && depth > 1
            depth -= 1
            k = arg.i
            push!(chain, "from " * I.active[depth].params[k])
        else
            push!(chain, "from " * (A ≡ nothing ? cell.name : fullname(A)))
            break
        end
    end
    return isempty(chain) ? first : string(first, " (", join(chain, ", "), ")")
end

@noinline arrayasscalar(I::Interp, v::Value) =
    fatal(I, "attempt to use array `$(fullname(v.obj::AwkArray))' in a scalar context")

"A reference to an element that does not exist yet, passed to a function."
struct ElemRef{N}
    array::AwkArray{N}
    k::Int
    s::String
end

"What a parameter stands for."
function resolve(v::Value{N}) where {N}
    v.tag == T_REF || return v
    r = v.obj
    r isa Cell{N} && return resolve(r.val)
    e = r::ElemRef{N}
    vec, i = locate(e.array, e.k, e.s, false)
    return i == 0 ? untyped(N) : vec[i]
end

"The number that a value stands for."
@inline function tonum(I::Interp{N}, v::Value{N}) where {N}
    t = v.tag
    (t == T_NUM || t == T_STRNUM || t == T_INTKEY || t == T_BOOL) && return v.num
    return tonumslow(I, v)
end
@noinline function tonumslow(I::Interp{N}, v::Value{N})::N where {N}
    t = v.tag
    if t == T_STR || t == T_INPUT
        return textnumber(I, v.obj::String)[1]
    elseif t == T_UNINIT || t == T_NEW
        return numzero(N)
    elseif t == T_BUF
        return textnumber(I, tostring(v.obj::StringBuffer))[1]
    elseif t == T_REGEX
        return textnumber(I, (v.obj::RegexSlot).text)[1]
    elseif t == T_REF
        return tonum(I, resolve(v))
    end
    arrayasscalar(I, v)
end

textnumber(I::Interp{Float64}, s::String) = parsenum(s, I.mode)

tostring(b::StringBuffer) = GC.@preserve b unsafe_string(pointer(b.data), length(b.data))

"The text of a number, `fmt` being `CONVFMT` or `OFMT`."
@inline function numtext(I::Interp{Float64}, x::Float64, fmt::String)
    isintegral(x) && return intstring(unsafe_trunc(Int, x))
    return numtextslow(I, x, fmt)
end
@noinline function numtextslow(I::Interp{Float64}, x::Float64, fmt::String)
    if !isfinite(x)
        return nanstring(x)
    elseif trunc(x) == x
        return String(fixeddigits(abs(x), 0) |> b -> x < 0 ? pushfirst!(b, UInt8('-')) : b)
    end
    fmt == "%.6g" && I.locale.usepoint == UInt8('.') && return shortfloat(x)
    return formatnumber(I, x, fmt)
end
posixnan(x) = isnan(x) ? (signbit(x) ? "-nan" : "nan") : x > 0 ? "inf" : "-inf"

"The text of a value, as when it is concatenated."
@inline function tostr(I::Interp{N}, v::Value{N}) where {N}
    t = v.tag
    (t == T_STR || t == T_INPUT || t == T_STRNUM) && return v.obj::String
    return tostrslow(I, v)
end
@noinline function tostrslow(I::Interp{N}, v::Value{N})::String where {N}
    t = v.tag
    if t == T_NUM || t == T_BOOL
        return numtext(I, v.num, I.convfmt)
    elseif t == T_INTKEY
        return intstring(keyint(v))
    elseif t == T_UNINIT || t == T_NEW
        return ""
    elseif t == T_REGEX
        return (v.obj::RegexSlot).text
    elseif t == T_BUF
        return tostring(v.obj::StringBuffer)
    elseif t == T_REF
        return tostr(I, resolve(v))
    end
    arrayasscalar(I, v)
end
strvalue(I::Interp, v::Value) = tostr(I, v)

@inline keyint(v::Value{Float64}) = unsafe_trunc(Int, v.num)
keyint(v::Value{Big}) = Int(v.num)

"Decide whether text from outside is a number."
@inline function settle(I::Interp{N}, v::Value{N}) where {N}
    v.tag == T_INPUT || return v
    return settleinput(I, v)
end
function settleinput(I::Interp{N}, v::Value{N}) where {N}
    x, isnum = textnumber(I, v.obj::String)
    return Value{N}(isnum ? T_STRNUM : T_STR, x, v.obj)
end

@inline isnumber(v::Value) = v.tag == T_NUM || v.tag == T_STRNUM || v.tag == T_BOOL

"Whether a value counts as true."
@inline function truthy(I::Interp{N}, v::Value{N}) where {N}
    v.tag == T_NUM && return !iszero(v.num)
    return truthyslow(I, v)
end
@noinline function truthyslow(I::Interp{N}, v::Value{N})::Bool where {N}
    t = v.tag
    if t == T_INPUT
        v = settleinput(I, v)
        return v.tag == T_STRNUM ? !iszero(v.num) : !isempty(v.obj::String)
    elseif t == T_STR
        return !isempty(v.obj::String)
    elseif t == T_STRNUM || t == T_BOOL
        return !iszero(v.num)
    elseif t == T_INTKEY
        return true
    elseif t == T_UNINIT || t == T_NEW
        return false
    elseif t == T_REGEX
        return !isempty((v.obj::RegexSlot).text)
    elseif t == T_BUF
        return !isempty((v.obj::StringBuffer).data)
    elseif t == T_REF
        return truthy(I, resolve(v))
    end
    arrayasscalar(I, v)
end

# relations between values
const R_LT, R_LE, R_EQ, R_NE, R_GT, R_GE = 1, 2, 3, 4, 5, 6

@inline relation(rel::Int, a, b) = rel == R_LT ? a < b : rel == R_LE ? a ≤ b : rel == R_EQ ? a == b :
                                   rel == R_NE ? a ≠ b : rel == R_GT ? a > b : a ≥ b
@inline related(rel::Int, c::Int) = relation(rel, c, 0)

"Compare two values the way awk does: as numbers when both are, else as strings."
@inline function compare(I::Interp{N}, a::Value{N}, b::Value{N}, rel::Int) where {N}
    a.tag == T_NUM && b.tag == T_NUM && return relation(rel, a.num, b.num)::Bool
    return compareslow(I, a, b, rel)
end
@noinline function compareslow(I::Interp{N}, a::Value{N}, b::Value{N}, rel::Int)::Bool where {N}
    a.tag == T_REF && (a = resolve(a))
    b.tag == T_REF && (b = resolve(b))
    a.tag == T_ARRAY && arrayasscalar(I, a)
    b.tag == T_ARRAY && arrayasscalar(I, b)
    a = settle(I, a)
    b = settle(I, b)
    numeric(v) = isnumber(v) || (v.tag == T_UNINIT && v.obj ≢ nothing) || v.tag == T_NEW
    if numeric(a) && numeric(b)
        return relation(rel, a.num, b.num)
    end
    return related(rel, compstrings(I, tostr(I, a), tostr(I, b)))
end

"Order of two strings, without regard to case when `IGNORECASE` is set."
@inline function compstrings(I::Interp, a::String, b::String)
    I.icase && return compfolded(a, b, I.opts.bytemode)
    return cmp(a, b)
end

function compfolded(a::String, b::String, bytemode::Bool)
    na, nb = ncodeunits(a), ncodeunits(b)
    GC.@preserve a b begin
        p, q = pointer(a), pointer(b)
        i = j = 0
        while i < na && j < nb
            if bytemode
                c, d = UInt32(unsafe_load(p, i + 1)), UInt32(unsafe_load(q, j + 1))
                li = lj = 1
                c < 0x80 && (c = lowercode(c)); d < 0x80 && (d = lowercode(d))
            else
                c, li = decodechar(p, na, i)
                d, lj = decodechar(q, nb, j)
                c = lowercode(c); d = lowercode(d)
            end
            c ≠ d && return c < d ? -1 : 1
            i += li; j += lj
        end
        return cmp(na - i, nb - j)
    end
end

# ----------------------------------------------------------------------------
# regular expressions

newregex(I::Interp, text::String, icase::Bool = false) = (o = I.opts;
    AwkRegex(text; icase, bytemode = o.bytemode, gnu = !o.traditional, intervals = o.intervals,
             literalescapes = o.traditional && !o.posix))

function compileregex(I::Interp, text::String, icase::Bool, checked::Bool = false)
    re = try
        newregex(I, text, icase)
    catch e
        e isa RegexError || rethrow()
        fatal(I, "invalid regexp: $(e.msg): /$text/")
    end
    checked || givewarnings(I, re.warnings)
    I.opts.lint && '\0' ∈ text && !(:nulregex ∈ I.warned) && (push!(I.warned, :nulregex);
        lint(I, "behavior of matching a regexp containing NUL characters is not defined by POSIX"))
    return re
end

@inline function getregex(I::Interp, slot::RegexSlot)
    re = I.icase ? slot.folded : slot.plain
    re ≡ nothing || return re::AwkRegex
    return preparregex(I, slot)
end
@noinline function preparregex(I::Interp, slot::RegexSlot)
    re = compileregex(I, slot.text, I.icase, slot.checked)
    I.icase ? (slot.folded = re) : (slot.plain = re)
    return re
end

"The slot for an expression that is not known until the program runs."
function regexslot(I::Interp, text::String)
    slot = get(I.regexes, text, nothing)
    if slot ≡ nothing
        length(I.regexes) > 1000 && empty!(I.regexes)
        slot = RegexSlot(text)
        re = getregex(I, slot)              # reports errors before it is kept
        isempty(re.warnings) || firsttime(I, text)
        return I.regexes[text] = slot
    end
    re = getregex(I, slot)
    isempty(re.warnings) || !firsttime(I, text) || givewarnings(I, filter(w -> w[1] == :always, re.warnings))
    return slot
end

"Whether the current line uses that expression for the first time."
@noinline function firsttime(I::Interp, text::String)
    key = Symbol("regex ", I.src, ":", I.line, " ", text)
    key ∈ I.warned && return false
    push!(I.warned, key)
    return true
end
