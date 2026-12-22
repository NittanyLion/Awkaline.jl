# Warnings that `--lint` gives while the program runs.
#
# When they may be wanted, the compiler puts `OP_LINT` nodes around conditions, additions
# and fields; these check the values that pass through them. The other checks are made
# where something unusual is dealt with anyway.

const LINT_CONDITION, LINT_ADDITION, LINT_FIELDNUMBER, LINT_FIELD = 1, 2, 3, 4

function lintnode(::Compiler{N}, what::Int, x::Op{N}) where {N}
    o = Op{N}(OP_LINT, x.line)
    o.i = what
    o.a = x
    return o
end
"The node without such a check, for something that is assigned to."
unlinted(o::Op) = o.op == OP_LINT ? unlinted(o.a) : o

isplainstring(I::Interp, v::Value) = (t = settle(I, v).tag; t == T_STR || t == T_INTKEY || t == T_BUF ||
                                                            t == T_UNINIT && v.obj ≡ nothing)
istext(I::Interp, v::Value) = isplainstring(I, v) || v.tag == T_REGEX

"The value of an expression around which there is a check."
function evlint(I::Interp{N}, o::Op{N})::Value{N} where {N}
    x = o.a
    I.opts.lint || return ev(I, x)
    if o.i == LINT_CONDITION
        v = ev(I, x)
        lint(I, "assignment used in conditional context")
        return v
    elseif o.i == LINT_ADDITION
        a = ev(I, x.a)
        b = ev(I, x.b)
        isplainstring(I, a) && isplainstring(I, b) && lint(I, "operator `+' used on two string values")
        return number(N, arith(I, OP_ADD, tonum(I, a), tonum(I, b)))
    elseif o.i == LINT_FIELDNUMBER
        v = ev(I, x)
        if istext(I, v)
            lint(I, "attempt to field reference from non-numeric value")
            isempty(tostr(I, v)) && lint(I, "attempt to field reference from null string")
        end
        return v
    end
    I.rulekind == :end && lintonce(I, :endfields, "accessing fields from an END rule may not be portable")
    return ev(I, x)
end

"A variable without a value is read."
function lintvariable(I::Interp{N}, c::Cell{N}) where {N}
    if !isempty(I.active)
        for (k, name) ∈ enumerate(I.active[end].params)
            I.stack[I.base+k] ≡ c && return lint(I, "reference to uninitialized argument `$name'")
        end
    end
    c.special == S_NONE && lint(I, "reference to uninitialized variable `$(c.name)'")
    return
end

"An element of an array is about to be used, for reading if `reads`."
function lintelement(I::Interp{N}, A::AwkArray{N}, k::Int, s::String, reads::Bool) where {N}
    if A.special == S_SYMTAB || A.special == S_FUNCTAB
        I.opts.lintext && reads && lintonce(I, Symbol(A.name), "$(A.name) is a gawk extension")
        return
    end
    lookup(A, k, s, false)[2] == 0 || return
    name = keytext(k, s)
    reads && lint(I, "reference to uninitialized element `$(fullname(A))[\"$name\"]'")
    isempty(name) && lint(I, "subscript of array `$(fullname(A))' is null string")
    return
end

"A loop over the indices of something that is not known to be an array."
function lintloop(I::Interp{N}, o::Op{N}) where {N}
    if o.op == OP_VAR || o.op == OP_LVAR
        fresh = resolve((o.op == OP_LVAR ? localcell(I, o.i) : o.cell).val).tag == T_NEW
        fresh && lintonce(I, :loop, "behavior of `for' loop on untyped variable is not defined by POSIX")
    end
    return
end

const ORDINALS = ("first", "second", "third", "fourth", "fifth")

# What the arguments of a built-in function should be: `n` a number, `s` a string, `t` a
# string or a field, `f` a format, `x` anything; the others are not looked at.
const ARGUMENTKINDS = Dict("exp" => "n", "int" => "n", "log" => "n", "sqrt" => "n", "sin" => "n", "cos" => "n",
    "srand" => "n", "compl" => "n", "atan2" => "nn", "lshift" => "nn", "rshift" => "nn", "and" => "", "or" => "",
    "xor" => "", "index" => "tt", "substr" => "tnn", "length" => "t", "tolower" => "s", "toupper" => "s",
    "system" => "s", "mktime" => "sx", "strftime" => "snx", "fflush" => "s", "match" => "t--", "sprintf" => "f",
    "dcgettext" => "sss", "dcngettext" => "ssnss", "bindtextdomain" => "ss")

"""
Call a built-in function after a look at its arguments. They are evaluated here; what
is called then is the same function with their values.
"""
function lintbuiltin(I::Interp{N}, o::Op{N})::Value{N} where {N}
    name = BUILTINNAMES[o.i]
    kinds = get(ARGUMENTKINDS, name, nothing)
    kinds ≡ nothing && return callbuiltin(I, o)
    bits = name ∈ ("and", "or", "xor")
    n = length(o.args)
    x = Op{N}(OP_BUILTIN, o.line)
    x.i = o.i
    for (k, a) ∈ enumerate(o.args)
        kind = bits ? 'n' : k ≤ length(kinds) ? kinds[k] : 'x'
        push!(x.args, kind == '-' ? a : name == "length" ? lengthargument(I, a) : constarg(ev(I, a)))
    end
    if name == "length" && n == 1 && x.args[1].op == OP_VAR
        I.opts.lintext && lintonce(I, :lengtharray, "`length(array)' is a gawk extension")
        return callbuiltin(I, x)
    end
    order = bits || n < 2 ? (n:-1:1) : name ∈ ("substr", "strftime", "dcgettext", "dcngettext", "bindtextdomain") ? (n:-1:1) : 1:n
    single = maximum(length, (kinds, "")) == 1
    for k ∈ order
        kind = bits ? 'n' : k ≤ length(kinds) ? kinds[k] : 'x'
        kind ∈ "x-" && continue
        v = settle(I, x.args[k].val)
        t = v.tag
        if kind == 'n'
            istext(I, v) || continue
            lint(I, bits ? (N ≡ Float64 ? "$name: argument $k is non-numeric" : "$name: received non-numeric argument #$k") : single ? "$name: received non-numeric argument" :
                    "$name: received non-numeric $(ORDINALS[k]) argument")
        else
            (t == T_NUM || t == T_BOOL || (t == T_STRNUM && kind == 's')) || continue
            lint(I, kind == 'f' ? "printf/sprintf: received non-string format string argument" :
                    single ? "$name: received non-string argument" : "$name: received non-string $(ORDINALS[k]) argument")
        end
    end
    lintvalues(I, name, x.args)
    return callbuiltin(I, x)
end

"The argument of `length`, which may be an array."
function lengthargument(I::Interp{N}, a::Op{N}) where {N}
    o = unlinted(a)
    if o.op == OP_VAR || o.op == OP_LVAR || o.op == OP_SVAR
        v = resolve((o.op == OP_LVAR ? localcell(I, o.i) : o.cell).val)
        v.tag == T_ARRAY && return constarg(v)
    elseif o.op == OP_INDEX
        v = evargument(I, o)
        return constarg(v.tag == T_REF ? uninit(N) : v)
    end
    return constarg(ev(I, a))
end

"Checks of the values of the arguments."
function lintvalues(I::Interp{N}, name::String, args::Vector{Op{N}}) where {N}
    num(k) = Float64(tonum(I, args[k].val))
    if name == "substr"
        s = tostr(I, args[1].val)
        lintsubstr(I, s, charcount(s, I.opts.bytemode), num(2), length(args) == 3 ? num(3) : nothing)
    elseif name == "strftime" && !isempty(args)
        length(args) ≥ 2 && !(-9.2e18 < num(2) < 9.2e18) && lint(I, "strftime: second argument out of range for time_t")
        isempty(tostr(I, args[1].val)) && lint(I, "strftime: received empty format string")
    elseif name == "mktime"
        words = split(tostr(I, args[1].val))
        if length(words) ≥ 6 && all(w -> tryparse(Int, w) ≢ nothing, words[1:6])
            _, mo, d, h, mi, s = parse.(Int, words[1:6])
            0 ≤ s ≤ 60 && 0 ≤ mi ≤ 59 && 0 ≤ h ≤ 23 && 1 ≤ d ≤ 31 && 1 ≤ mo ≤ 12 ||
                lint(I, "mktime: at least one of the values is out of the default range")
        end
    elseif N ≢ Float64
        return                                  # the bit functions look at the values themselves
    elseif name == "lshift" || name == "rshift"
        x, k = num(1), num(2)
        (x < 0 || k < 0) && return
        what = "$name($(sixdigits(x)), $(sixdigits(k)))"
        (trunc(x) ≠ x || trunc(k) ≠ k) && lint(I, "$what: fractional values will be truncated")
        k ≥ 64 && lint(I, "$what: too large shift value will give strange results")
    elseif name == "compl"
        x = num(1)
        x ≥ 0 && trunc(x) ≠ x && lint(I, "compl($(sixdigits(x))): fractional value will be truncated")
    end
    return
end

function lintsubstr(I::Interp, s::String, n::Int, from::Float64, len::Union{Nothing,Float64})
    text(x) = numtext(I.locale, x)
    full = !I.opts.lintinvalid
    if len ≢ nothing
        if !(len ≥ 1)
            full ? lint(I, "substr: length $(text(len)) is not >= 1") :
                len ≥ 0 || lint(I, "substr: length $(text(len)) is not >= 0")
            return
        end
        trunc(len) ≠ len && lint(I, "substr: non-integer length $(text(len)) will be truncated")
        len > 1.8446744073709552e19 &&
            lint(I, "substr: length $(text(len)) too big for string indexing, truncating to 1.84467e+19")
    end
    start = from
    if !(from ≥ 1)
        lint(I, "substr: start index $(text(from)) is invalid, using 1")
        start = 1.0
    end
    trunc(start) ≠ start && lint(I, "substr: non-integer start index $(text(start)) will be truncated")
    if n == 0
        lint(I, "substr: source string is zero length")
    elseif trunc(start) > n
        lint(I, "substr: start index $(text(start)) is past end of string")
    elseif len ≢ nothing && trunc(len) > n - trunc(start) + 1
        lint(I, "substr: length $(text(len)) at start index $(text(start)) exceeds length of first argument ($n)")
    end
    return
end

# what may be mixed up when a name is used in two ways, in the order in which gawk looks
const MIXTURES = [
    (I_FILE, O_FILE, "`%s' used for input file and for output file"),
    (I_FILE, O_APPEND, "`%s' used for input file and for output file"),
    (I_FILE, I_PIPE, "`%s' used for input file and input pipe"),
    (I_FILE, O_TWOWAY, "`%s' used for input file and two-way pipe"),
    (I_FILE, O_PIPE, "`%s' used for input file and output pipe"),
    (O_FILE, O_APPEND, "unnecessary mixing of `>' and `>>' for file `%s'"),
    (I_PIPE, O_FILE, "`%s' used for input pipe and output file"),
    (I_PIPE, O_APPEND, "`%s' used for input pipe and output file"),
    (O_FILE, O_PIPE, "`%s' used for output file and output pipe"),
    (O_APPEND, O_PIPE, "`%s' used for output file and output pipe"),
    (O_FILE, O_TWOWAY, "`%s' used for output file and two-way pipe"),
    (O_APPEND, O_TWOWAY, "`%s' used for output file and two-way pipe"),
    (I_PIPE, O_PIPE, "`%s' used for input pipe and output pipe"),
    (I_PIPE, O_TWOWAY, "`%s' used for input pipe and two-way pipe"),
    (O_PIPE, O_TWOWAY, "`%s' used for output pipe and two-way pipe")]

"Warn about an odd name for a redirection, or one that is in use for something else."
function lintredirection(I::Interp, name::String, kind::Int)
    (name == "0" || name == "1") &&
        lint(I, "filename `$name' for `$(REDIRECTIONS[kind])' redirection may be result of logical expression")
    for S ∈ sort!([S for S ∈ values((I.streams::StreamTable).open) if S.name == name]; by = S -> -S.order)
        S.kind == kind && break
        for (a, b, text) ∈ MIXTURES
            if (a, b) == (S.kind, kind) || (a, b) == (kind, S.kind)
                lint(I, replace(text, "%s" => name))
                break
            end
        end
        S.kind ∈ (O_FILE, O_APPEND) && kind ∈ (O_FILE, O_APPEND) && break
    end
    return
end

"Whether a format is fit for `CONVFMT` and `OFMT`."
isnumberformat(fmt::String) = occursin(r"^%[ +#'-]*[0-9]*\.?[0-9]*[efgEFG]$"s, fmt) && occursin(r"[.0-9][efgEFG]$", fmt)
