# The order of array elements: `PROCINFO["sorted_in"]`, `asort` and `asorti`.

"Compare strings; with `IGNORECASE` case only decides between strings that are otherwise equal."
function sortstrings(I::Interp, a::String, b::String)
    if I.icase
        c = compfolded(a, b, I.opts.bytemode)
        c ≠ 0 && return c
    end
    return cmp(a, b)
end

"Compare numbers; not-a-number comes after all others."
function sortnumbers(x, y)
    isnan(x) && return isnan(y) ? 0 : 1
    isnan(y) && return -1
    return x == y ? 0 : x < y ? -1 : 1
end

function sorttypes(I::Interp{N}, a::Value{N}, b::Value{N}) where {N}
    a.tag == T_ARRAY && return b.tag == T_ARRAY ? 0 : 1
    b.tag == T_ARRAY && return -1
    fresh(v) = v.tag == T_NEW
    (fresh(a) || fresh(b)) && return fresh(a) && fresh(b) ? 0 : fresh(a) ? -1 : 1
    a = settle(I, a); b = settle(I, b)
    num(v) = isnumber(v) || (v.tag == T_UNINIT && v.obj ≢ nothing)
    num(a) && num(b) && return sortnumbers(a.num, b.num)
    num(a) && return -1
    num(b) && return 1
    return sortstrings(I, tostr(I, a), tostr(I, b))
end

const SORTORDERS = ("@ind_str_asc", "@ind_num_asc", "@val_str_asc", "@val_num_asc", "@ind_str_desc", "@ind_num_desc",
                    "@val_str_desc", "@val_num_desc", "@val_type_asc", "@val_type_desc", "@unsorted")

"The indices and values of an array in the order that `how` asks for."
function sortedpairs(I::Interp{N}, A::AwkArray{N}, how::String) where {N}
    B = A.special ∈ (S_SYMTAB, S_FUNCTAB) ? nametable(I, A) : A
    keys = indices(B)
    pairs = Tuple{Value{N},Value{N}}[]
    isempty(keys) && how ∈ SORTORDERS && return pairs
    for k ∈ keys
        vec, i = lookup(B, valuekey(I, k)..., false)
        push!(pairs, (k, vec[i]))
    end
    how == "@unsorted" && return pairs
    if how ∈ SORTORDERS
        desc = endswith(how, "_desc")
        text(v) = tostr(I, v)
        scalars(a, b) = a.tag ≠ T_ARRAY && b.tag ≠ T_ARRAY && a.tag ≠ T_NEW && b.tag ≠ T_NEW
        index(a, b) = sortstrings(I, text(a[1]), text(b[1]))
        order = if startswith(how, "@ind_str")
            index
        elseif startswith(how, "@ind_num")
            (a, b) -> (c = sortnumbers(tonum(I, a[1]), tonum(I, b[1])); c ≠ 0 ? c : index(a, b))
        elseif startswith(how, "@val_str")
            (a, b) -> begin
                c = scalars(a[2], b[2]) ? sortstrings(I, text(a[2]), text(b[2])) : sorttypes(I, a[2], b[2])
                c ≠ 0 ? c : index(a, b)
            end
        elseif startswith(how, "@val_num")
            (a, b) -> begin
                scalars(a[2], b[2]) || (c = sorttypes(I, a[2], b[2]); return c ≠ 0 ? c : index(a, b))
                c = sortnumbers(tonum(I, a[2]), tonum(I, b[2]))
                c == 0 && (c = sortstrings(I, text(a[2]), text(b[2])))
                c ≠ 0 ? c : index(a, b)
            end
        elseif A.special == S_FUNCTAB           # by kind: built-in, of the program, from a library
            kind(a) = (name = text(a[1]); haskey(BUILTINID, name) ? 1 : haskey(I.funcs, name) ? 2 : 3)
            (a, b) -> (c = kind(a) - kind(b); c ≠ 0 ? c : index(a, b))
        else
            (a, b) -> (c = sorttypes(I, a[2], b[2]); c ≠ 0 ? c : index(a, b))
        end
        return sort!(pairs; lt = desc ? (a, b) -> order(a, b) > 0 : (a, b) -> order(a, b) < 0, alg = MergeSort)
    end
    return sortbyfunction!(I, pairs, how)
end

"Sort with a function of the program that compares two elements."
function sortbyfunction!(I::Interp{N}, pairs, how::String) where {N}
    name = startswith(how, "awk::") ? String(chopprefix(how, "awk::")) : how
    for (k, b) ∈ enumerate(codeunits(name))
        (k == 1 ? isnamestart(b) : isnamebyte(b) || b == UInt8(':')) ||
            fatal(I, "`$how' is invalid as a function name")
    end
    isempty(name) && fatal(I, "`$how' is invalid as a function name")
    f = get(I.funcs, name, nothing)
    f ≡ nothing && fatal(I, "sort comparison function `$how' is not defined")
    o = Op{N}(OP_CALL, I.line)
    function before(a, b)
        o.args = [constarg(a[1]), constarg(a[2]), constarg(b[1]), constarg(b[2])]
        save = I.incompare
        I.incompare = true
        code = call!(I, f, o, o.args)
        I.incompare = save
        code == X_NORMAL || fatal(I, "`next' cannot be called in the current context")
        return tonum(I, I.retval)
    end
    return quicksort!(pairs, (a, b) -> (x = before(a, b); x < 0 ? -1 : x > 0 ? 1 : 0))
end

"A node whose value is known already."
function constarg(v::Value{N}) where {N}
    o = Op{N}(v.tag == T_ARRAY ? OP_INDEX : OP_CONST, 0)
    if v.tag == T_ARRAY
        o = Op{N}(OP_VAR, 0)
        o.cell = Cell{N}("")
    elseif v.tag == T_NEW
        v = uninit(N)
    end
    v.tag == T_ARRAY && (o.cell.val = v)
    o.val = v
    o.i = NOINT
    return o
end

"A stable sort by merging, like the one behind `qsort` of the C library."
function quicksort!(x::Vector, order)
    n = length(x)
    n < 2 && return x
    mid = n ÷ 2
    a = quicksort!(x[1:mid], order)
    b = quicksort!(x[mid+1:n], order)
    i = j = 1
    for k ∈ 1:n
        if j > length(b) || (i ≤ length(a) && order(a[i], b[j]) ≤ 0)
            x[k] = a[i]
            i += 1
        else
            x[k] = b[j]
            j += 1
        end
    end
    return x
end

"The indices of an array in the order in which a loop visits them."
function loopindices(I::Interp{N}, A::AwkArray{N}) where {N}
    if !I.opts.posix
        P = I.special[S_PROCINFO].val
        if P.tag == T_ARRAY
            v = getelement(P.obj::AwkArray{N}, "sorted_in")
            if v ≢ nothing
                how = tostr(I, v)
                isempty(how) || return Value{N}[p[1] for p ∈ sortedpairs(I, A, how)]
            end
        end
    end
    return indices(A.special ∈ (S_SYMTAB, S_FUNCTAB) ? nametable(I, A) : A)
end

function copyarray(I::Interp{N}, A::AwkArray{N}, B::AwkArray{N}) where {N}
    for k ∈ indices(A)
        key, s = valuekey(I, k)
        vec, i = lookup(A, key, s, false)
        v = vec[i]
        if v.tag == T_ARRAY
            C = AwkArray{N}(keytext(key, s))
            C.parent = B
            v = Value{N}(T_ARRAY, numzero(N), copyarray(I, v.obj::AwkArray{N}, C))
        end
        vec, i = lookup(B, key, s, true)
        vec[i] = v
    end
    return B
end

"`asort` and `asorti`."
function sortarray!(I::Interp{N}, o::Op{N}, byindex::Bool) where {N}
    name = byindex ? "asorti" : "asort"
    args = o.args
    A = arrayargument!(I, args[1], "$name: first argument is not an array")
    B = length(args) ≥ 2 ? arrayargument!(I, args[2], "$name: second argument is not an array") : nothing
    how = length(args) == 3 ? evs(I, args[3]) : ""
    isempty(how) && (how = byindex ? "@ind_str_asc" : "@val_type_asc")
    if B ≢ nothing
        length(args) == 2 && A ≡ B &&
            lintonce(I, :asort, "asort/asorti: using the same array as source and destination without a third argument is silly.")
        checktable(I, B, name, "second")
        issubarray(B, A) && fatal(I, "$name: cannot use a subarray of first argument for second argument")
        issubarray(A, B) && fatal(I, "$name: cannot use a subarray of second argument for first argument")
    elseif A.special ∈ (S_SYMTAB, S_FUNCTAB)
        fatal(I, "$name: first argument cannot be $(A.name) without a second argument")
    end
    pairs = sortedpairs(I, A, how)
    D = B ≡ nothing ? A : B
    values = Value{N}[]
    for (k, v) ∈ pairs
        if byindex
            push!(values, string_(N, tostr(I, k)))
        elseif v.tag == T_ARRAY
            C = AwkArray{N}(intstring(length(values) + 1))
            C.parent = D
            push!(values, Value{N}(T_ARRAY, numzero(N), copyarray(I, v.obj::AwkArray{N}, C)))
        else
            push!(values, v.tag == T_NEW ? uninit(N) : v)
        end
    end
    empty!(D)
    for (i, v) ∈ enumerate(values)
        setelement!(D, i, v)
    end
    return number(N, length(values))
end

"Whether `A` is inside `B`."
function issubarray(A::AwkArray, B::AwkArray)
    p = A.parent
    while p ≢ nothing
        p ≡ B && return true
        p = p.parent
    end
    return false
end

function checktable(I::Interp, A::AwkArray, name::String, which::String)
    A.special ∈ (S_SYMTAB, S_FUNCTAB) && fatal(I, "$name: cannot use $(A.name) as $which argument")
end
