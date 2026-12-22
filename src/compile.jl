# From the syntax tree to the nodes that are executed.

const OPNAMES = [
    # these yield numbers
    :ADD, :SUB, :MUL, :DIV, :MOD, :POW, :NEG, :POS, :INCR, :POSTINC, :OPASSIGN, :GETLINE, :GETFILE, :GETPIPE,
    :GETCOPROC, :LASTNUM,
    # truth values
    :NOT, :AND, :OR, :IN, :MATCH, :MATCHREC, :REL, :LASTTRUTH,
    # strings
    :CONCAT, :JOIN, :INTL, :LASTSTRING,
    # any values
    :CONST, :VAR, :SVAR, :LVAR, :FIELDC, :FIELD, :INDEX, :ASSIGN, :APPEND, :COND, :CALL, :INDIRECT, :BUILTIN,
    :REGEXARG, :LINT,
    # statements
    :EXPR, :PRINT, :PRINTF, :BLOCK, :IF, :WHILE, :DO, :FOR, :FORIN, :SWITCH, :CASE, :BREAK, :CONTINUE, :NEXT,
    :NEXTFILE, :EXIT, :RETURN, :DELETE, :DELETEALL, :DELETELOOP]
for (i, name) ∈ enumerate(OPNAMES)
    @eval const $(Symbol("OP_", name)) = Int32($i)
end

const BUILTINNAMES = sort!(collect(keys(BUILTINS)))
for (i, name) ∈ enumerate(BUILTINNAMES)
    @eval const $(Symbol("B_", name)) = $i
end
const BUILTINID = Dict(name => i for (i, name) ∈ enumerate(BUILTINNAMES))

# built-in functions without side effects
const PUREBUILTINS = Set(["and", "atan2", "compl", "cos", "exp", "gensub", "index", "int", "length", "log", "lshift",
    "or", "rshift", "sin", "sprintf", "sqrt", "strftime", "strtonum", "substr", "systime", "tolower", "toupper",
    "typeof", "xor", "isarray", "mkbool", "mktime"])

struct Compiler{N}
    I::Interp{N}
    slots::Dict{String,RegexSlot}
    lint::Bool                              # whether checks for `--lint` may be needed
    counted::Union{Nothing,IdDict{Ast,Op{N}}}           # the statements, for a profile
end

op(C::Compiler{N}, code, e::Ast) where {N} = Op{N}(code, e.line)

"The cell of a global variable, made when it is first mentioned."
function globalcell!(I::Interp{N}, name::String) where {N}
    c = get(I.globals, name, nothing)
    c ≡ nothing || return c
    push!(I.names, name)
    return I.globals[name] = Cell{N}(name)
end

"The value of a numeric constant in the program."
function constnumber(::Interp{Float64}, text::String, traditional::Bool)
    GC.@preserve text begin
        p = pointer(text); n = ncodeunits(text)
        neg = n > 0 && codeunit(text, 1) == UInt8('-')
        i = neg || (n > 0 && codeunit(text, 1) == UInt8('+')) ? 1 : 0
        x = traditional || numberbase(p, i, n) == 10 ? decimalvalue(p, i, n) : nondecimal(p, i, n)[1]
        return neg ? -x : x
    end
end

function constant(C::Compiler{N}, e::Ast, v::Value{N}) where {N}
    o = op(C, OP_CONST, e)
    o.val = v
    o.i = NOINT
    if v.tag == T_STR
        o.obj = v.obj::String
        o.i = canonicalint(o.obj)
    elseif v.tag == T_NUM && isinteger(v.num) && abs(v.num) < 2^31
        k = Int(v.num)
        o.obj = intstring(k)
        k ≤ typemax(Int32) && (o.i = k)
    end
    return o
end

slotfor(C::Compiler, text::String) = get!(() -> RegexSlot(text, true), C.slots, text)

const BINARYOPS = Dict(:add => OP_ADD, :sub => OP_SUB, :mul => OP_MUL, :div => OP_DIV, :mod => OP_MOD, :pow => OP_POW)
const RELATIONS = Dict(:lt => R_LT, :le => R_LE, :eq => R_EQ, :ne => R_NE, :gt => R_GT, :ge => R_GE)
const ASSIGNOPS = Dict("+" => OP_ADD, "-" => OP_SUB, "*" => OP_MUL, "/" => OP_DIV, "%" => OP_MOD, "^" => OP_POW)

function compile(C::Compiler{N}, e::Ast)::Op{N} where {N}
    k = e.kind
    kids = e.kids
    if k == :paren
        return compile(C, kids[1])
    elseif k == :num
        return constant(C, e, number(N, constnumber(C.I, e.text, C.I.opts.traditional)))
    elseif k == :str
        return constant(C, e, string_(N, e.text))
    elseif k == :intl
        o = op(C, OP_INTL, e)
        o.obj = e.text
        return o
    elseif k == :var
        cell = globalcell!(C.I, e.text)
        o = op(C, cell.special == S_NONE ? OP_VAR : OP_SVAR, e)
        o.cell = cell
        o.i = cell.special
        return o
    elseif k == :local
        o = op(C, OP_LVAR, e)
        o.i = e.n
        o.obj = e.text
        return o
    elseif k == :index
        o = op(C, OP_INDEX, e)
        o.a = compile(C, kids[1])
        if length(kids) == 2
            o.b = compile(C, kids[2])
        else
            o.b = op(C, OP_JOIN, e)
            o.b.args = [compile(C, x) for x ∈ kids[2:end]]
        end
        return o
    elseif k == :field
        x = compile(C, kids[1])
        if x.op == OP_CONST && x.i ≠ NOINT && x.i ≥ 0 && x.val.tag == T_NUM
            o = op(C, OP_FIELDC, e)
            o.i = x.i
        else
            o = op(C, OP_FIELD, e)
            o.a = C.lint ? lintnode(C, LINT_FIELDNUMBER, x) : x
        end
        return C.lint ? lintnode(C, LINT_FIELD, o) : o
    elseif k == :fieldinc
        o = op(C, OP_POSTINC, e)
        o.a = target(C, kids[1])
        o.i = e.n == 1 ? 1 : -1
        return o
    elseif k == :preinc || k == :predec || k == :postinc || k == :postdec
        o = op(C, k == :preinc || k == :predec ? OP_INCR : OP_POSTINC, e)
        o.a = target(C, kids[1])
        o.i = k == :preinc || k == :postinc ? 1 : -1
        return o
    elseif k == :assign
        return assignment(C, e)
    elseif k == :opassign
        o = op(C, OP_OPASSIGN, e)
        o.a = target(C, kids[1])
        o.b = compile(C, kids[2])
        o.i = ASSIGNOPS[e.text]
        return o
    elseif haskey(BINARYOPS, k)
        o = op(C, BINARYOPS[k], e)
        o.a = compile(C, kids[1])
        o.b = compile(C, kids[2])
        x = fold(C, e, o)
        return C.lint && x.op == OP_ADD ? lintnode(C, LINT_ADDITION, x) : x
    elseif haskey(RELATIONS, k)
        o = op(C, OP_REL, e)
        o.a = compile(C, kids[1])
        o.b = compile(C, kids[2])
        o.i = RELATIONS[k]
        return o
    elseif k == :neg || k == :pos
        o = op(C, k == :neg ? OP_NEG : OP_POS, e)
        o.a = compile(C, kids[1])
        return fold(C, e, o)
    elseif k == :not
        o = op(C, OP_NOT, e)
        o.a = condition(C, kids[1])
        return o
    elseif k == :and || k == :or
        o = op(C, k == :and ? OP_AND : OP_OR, e)
        o.a = condition(C, kids[1])
        o.b = condition(C, kids[2])
        return o
    elseif k == :cond
        o = op(C, OP_COND, e)
        o.a = condition(C, kids[1])
        o.b = compile(C, kids[2])
        o.c = compile(C, kids[3])
        return o
    elseif k == :in
        o = op(C, OP_IN, e)
        o.a = compile(C, kids[1])
        if length(kids) == 2
            o.b = compile(C, kids[2])
        else
            o.b = op(C, OP_JOIN, e)
            o.b.args = [compile(C, x) for x ∈ kids[2:end]]
        end
        return o
    elseif k == :regex || k == :notmatchrec
        o = op(C, OP_MATCHREC, e)
        o.obj = slotfor(C, k == :regex ? e.text : kids[1].text)
        k == :regex && return o
        n = op(C, OP_NOT, e)
        n.a = o
        return n
    elseif k == :tregex
        o = op(C, OP_CONST, e)
        o.val = Value{N}(T_REGEX, numzero(N), slotfor(C, e.text))
        o.i = NOINT
        return o
    elseif k == :match || k == :nomatch
        o = op(C, OP_MATCH, e)
        o.a = compile(C, kids[1])
        o.b = regexargument(C, kids[2])
        k == :match && return o
        n = op(C, OP_NOT, e)
        n.a = o
        return n
    elseif k == :concat
        o = op(C, OP_CONCAT, e)
        for x ∈ kids
            y = compile(C, x)
            y.op == OP_CONCAT && x.kind ≠ :paren ? append!(o.args, y.args) : push!(o.args, y)
        end
        return o
    elseif k == :getline
        o = op(C, OP_GETLINE, e)
        isempty(kids) || (o.a = target(C, kids[1]))
        o.i = length(kids)
        return o
    elseif k == :getfile || k == :getpipe || k == :getcoproc
        o = op(C, k == :getfile ? OP_GETFILE : k == :getpipe ? OP_GETPIPE : OP_GETCOPROC, e)
        o.b = compile(C, kids[1])
        o.i = length(kids) - 1
        length(kids) == 2 && (o.a = target(C, kids[2]))
        return o
    elseif k == :call
        o = op(C, OP_CALL, e)
        for x ∈ kids
            push!(o.args, compile(C, x))
        end
        o.obj = get(C.I.funcs, e.text, e.text)          # the name when there is no such function
        return o
    elseif k == :indirect
        o = op(C, OP_INDIRECT, e)
        v = Ast(e.n > 0 ? :local : :var, NOKIDS, e.text, e.n, e.line, e.src)
        o.a = compile(C, v)
        o.args = [compile(C, x) for x ∈ kids]
        o.b = op(C, OP_BLOCK, e)
        o.b.args = [regexargument(C, x) for x ∈ kids]   # in case it is a built-in function
        o.obj = e.text
        return o
    elseif k == :builtin
        return builtinnode(C, e)
    elseif k == :group || k == :comment || k == :noop
        return op(C, OP_BLOCK, e)
    elseif k == :noted
        return compile(C, kids[1])
    end
    o = statementnode(C, e)
    C.counted ≡ nothing || (C.counted[e] = o)
    return o
end

function warn_at(C::Compiler, e::Ast, text::String)
    C.I.line = e.line
    C.I.src = e.src
    warn(C.I, text)
end

"Something that is assigned to."
target(C::Compiler, x::Ast) = C.lint ? unlinted(compile(C, x)) : compile(C, x)

"An expression that is used as a condition."
function condition(C::Compiler, x::Ast)
    o = compile(C, x)
    return C.lint && x.kind == :assign && x.kids[1].kind ≠ :field ? lintnode(C, LINT_CONDITION, o) : o
end

"""
An element that is printed becomes a scalar even if it has no value; other uses leave
open whether it will be an array.
"""
function settling(o::Op)
    x = unlinted(o)
    x.op == OP_INDEX && (x.i = 1)
    return o
end

"An argument that is a regular expression or gives one."
function regexargument(C::Compiler{N}, x::Ast) where {N}
    y = bare(x)
    y.kind == :regex || return compile(C, x)
    o = op(C, OP_REGEXARG, y)
    o.obj = slotfor(C, y.text)
    return o
end

"Work out operations on constants."
function fold(C::Compiler{N}, e::Ast, o::Op{N}) where {N}
    isconst(x) = x.op == OP_CONST && x.val.tag == T_NUM
    isconst(o.a) || return o
    if N ≢ Float64
        # only the sign belongs to the constant, all else depends on `PREC` when it is run
        return o.op == OP_NEG && e.kids[1].kind ≢ :paren ? constant(C, e, number(N, negate(C.I, o.a.val.num))) : o
    end
    if o.op == OP_NEG
        return constant(C, e, number(N, -o.a.val.num))
    elseif o.op == OP_POS
        return constant(C, e, number(N, o.a.val.num))
    end
    isconst(o.b) || return o
    (o.op == OP_DIV || o.op == OP_MOD) && iszero(o.b.val.num) && return o
    return constant(C, e, number(N, arith(C.I, o.op, o.a.val.num, o.b.val.num)))
end

const PUREOPS = Set([OP_ADD, OP_SUB, OP_MUL, OP_DIV, OP_MOD, OP_POW, OP_NEG, OP_POS, OP_NOT, OP_AND, OP_OR, OP_IN,
    OP_MATCH, OP_MATCHREC, OP_REL, OP_CONCAT, OP_JOIN, OP_INTL, OP_CONST, OP_VAR, OP_SVAR, OP_LVAR, OP_FIELDC,
    OP_FIELD, OP_INDEX, OP_COND, OP_REGEXARG])

children(o::Op{N}) where {N} = (out = Op{N}[]; for f ∈ (:a, :b, :c)
        isdefined(o, f) && push!(out, getfield(o, f)::Op{N})
    end; append!(out, o.args))

"Whether evaluating the expression changes nothing and prints nothing."
function ispure(o::Op)
    o.op ∈ PUREOPS || (o.op == OP_BUILTIN && BUILTINNAMES[o.i] ∈ PUREBUILTINS) || return false
    return all(ispure, children(o))
end
samevariable(a::Op, b::Op) = a.op == b.op && (a.op == OP_VAR ? a.cell ≡ b.cell : a.op == OP_LVAR && a.i == b.i)
mentions(o::Op, v::Op) = samevariable(o, v) || any(x -> mentions(x, v), children(o))

function assignment(C::Compiler{N}, e::Ast) where {N}
    lhs = target(C, e.kids[1])
    rhs = compile(C, e.kids[2])
    if (lhs.op == OP_VAR || lhs.op == OP_LVAR) && rhs.op == OP_CONCAT && samevariable(rhs.args[1], lhs) &&
       all(x -> ispure(x) && !mentions(x, lhs), rhs.args[2:end])
        o = op(C, OP_APPEND, e)                         # s = s x
        o.a = lhs
        o.args = rhs.args[2:end]
        o.b = rhs
        return o
    end
    o = op(C, OP_ASSIGN, e)
    o.a = lhs
    o.b = rhs
    return o
end

# which argument of a built-in function is a regular expression
const REGEXPOSITION = Dict("sub" => 1, "gsub" => 1, "gensub" => 1, "match" => 2, "split" => 3, "patsplit" => 3)

function builtinnode(C::Compiler{N}, e::Ast) where {N}
    name = e.text
    o = op(C, OP_BUILTIN, e)
    o.i = BUILTINID[name]
    r = get(REGEXPOSITION, name, 0)
    if name == "length" && length(e.kids) == 1 && bare(e.kids[1]).kind == :regex
        o.args = [compile(C, e.kids[1])]
        return o
    end
    o.args = [(name == "sub" || name == "gsub") && j == 3 ? target(C, x) : j == r ? regexargument(C, x) : name ∈ ("typeof", "isarray", "index") ? regexargument(C, x) : compile(C, x)
              for (j, x) ∈ enumerate(e.kids)]
    name == "sprintf" && foreach(settling, o.args)
    name ∈ ("index", "atan2") && settling(o.args[1])
    return o
end

function statementnode(C::Compiler{N}, e::Ast) where {N}
    k = e.kind
    kids = e.kids
    if k == :block
        o = op(C, OP_BLOCK, e)
        o.args = [compile(C, x) for x ∈ kids]
        return o
    elseif k == :expr
        o = op(C, OP_EXPR, e)
        o.a = compile(C, kids[1])
        return o
    elseif k == :print || k == :printf
        o = op(C, k == :print ? OP_PRINT : OP_PRINTF, e)
        o.i = e.n
        args = [settling(compile(C, x)) for x ∈ kids]
        if e.n ≠ 0
            o.a = popfirst!(args)
        end
        o.args = args
        o.obj = all(ispure, args)
        return o
    elseif k == :if
        o = op(C, OP_IF, e)
        o.a = condition(C, kids[1])
        o.b = compile(C, kids[2])
        o.i = length(kids)
        length(kids) == 3 && (o.c = compile(C, kids[3]))
        return o
    elseif k == :while
        o = op(C, OP_WHILE, e)
        o.a = condition(C, kids[1])
        o.b = compile(C, kids[2])
        return o
    elseif k == :do
        o = op(C, OP_DO, e)
        o.b = compile(C, kids[1])
        o.a = condition(C, kids[2])
        return o
    elseif k == :for
        o = op(C, OP_FOR, e)
        o.args = [x.kind == :none ? op(C, OP_BLOCK, e) : compile(C, x) for x ∈ (kids[1], kids[3])]
        kids[2].kind == :none || (o.a = condition(C, kids[2]))
        o.i = kids[2].kind == :none ? 0 : 1
        o.b = compile(C, kids[4])
        return o
    elseif k == :forin
        o = op(C, OP_FORIN, e)
        o.a = target(C, kids[1])
        o.b = compile(C, kids[2])
        o.c = compile(C, kids[3])
        isdeleteloop(kids) && !C.lint && C.counted ≡ nothing && (o.i = 1)
        return o
    elseif k == :switch
        o = op(C, OP_SWITCH, e)
        o.a = compile(C, kids[1])
        o.i = 0
        for x ∈ kids[2:end]
            x.kind == :comment && continue
            c = op(C, OP_CASE, x)
            c.b = compile(C, x.kids[end])
            if x.kind == :case
                c.a = regexargument(C, x.kids[1])
            else
                o.i = length(o.args) + 1
            end
            C.counted ≡ nothing || (C.counted[x] = c)
            push!(o.args, c)
        end
        return o
    elseif k == :break || k == :continue || k == :next || k == :nextfile
        return op(C, k == :break ? OP_BREAK : k == :continue ? OP_CONTINUE : k == :next ? OP_NEXT : OP_NEXTFILE, e)
    elseif k == :exit || k == :return
        o = op(C, k == :exit ? OP_EXIT : OP_RETURN, e)
        isempty(kids) || (o.a = compile(C, kids[1]))
        o.i = length(kids)
        return o
    elseif k == :delete || k == :deleteall
        o = op(C, k == :delete ? OP_DELETE : OP_DELETEALL, e)
        o.a = compile(C, kids[1])
        return o
    end
    error("unknown node $k")
end

"`for (i in a) delete a[i]`, which empties the array at once."
function isdeleteloop(kids::Vector{Ast})
    v, a, body = kids
    a.kind ∈ (:var, :local) && v.kind ∈ (:var, :local) || return false
    if body.kind == :block && length(body.kids) == 1
        body = body.kids[1]
    end
    body.kind == :delete || return false
    x = body.kids[1]
    return length(x.kids) == 2 && x.kids[1].kind == a.kind && x.kids[1].text == a.text &&
           x.kids[2].kind == v.kind && x.kids[2].text == v.text
end

"""
Compile all functions and rules of the program. For a profile, the result tells which node a
statement has become.
"""
function compileprogram!(I::Interp{N}) where {N}
    prog = I.prog
    for name ∈ prog.funcorder
        f = prog.funcs[name]
        I.funcs[name] = Func{N}(name, f.params, f.src, f.line)
    end
    for name ∈ prog.globals
        globalcell!(I, name)
    end
    lints = I.opts.lint || I.opts.lintold || "LINT" ∈ prog.globals || "SYMTAB" ∈ prog.globals
    counted = I.opts.profile ? IdDict{Ast,Op{N}}() : nothing
    C = Compiler{N}(I, Dict{String,RegexSlot}(), lints, counted)
    for name ∈ prog.funcorder
        I.src = prog.funcs[name].src
        I.funcs[name].body = compile(C, prog.funcs[name].body)
    end
    for r ∈ prog.rules
        ro = RuleOp{N}([compile(C, p) for p ∈ r.patterns], r.body ≡ nothing ? nothing : compile(C, r.body), r, 0, 0)
        if length(ro.patterns) == 2
            range = op(C, OP_BLOCK, r.patterns[1])      # its `i` tells whether the range has begun
            push!(ro.patterns, range)
        end
        list = r.kind == :begin ? I.begins : r.kind == :end ? I.ends : r.kind == :beginfile ? I.beginfiles :
               r.kind == :endfile ? I.endfiles : I.mains
        push!(list, ro)
    end
    I.line = 0
    I.src = 0
    return counted
end
