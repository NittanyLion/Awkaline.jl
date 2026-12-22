# Associative arrays.
#
# The order in which `for (i in a)` visits the elements is not specified by awk, but
# programs are often written against the output of a particular one. The arrays here
# therefore reproduce the order of gawk: they keep the information that determines it
# and work it out when an array is traversed.
#
# An array has up to three parts: integer indices from 0 on that are not too sparse
# ( `DenseTable` ), other integers ( `IntTable` ), and strings ( `StringTable` ).

const TABLESIZES = Int[13, 127, 1021, 8191, 16381, 32749, 65497, 131101, 262147, 524309, 1048583,
                       2097169, 4194319, 8388617, 16777259, 33554467, 67108879, 134217757, 268435459,
                       536870923, 1073741827]
const CHAINMAX = 10

# ----------------------------------------------------------------------------
# strings

"""
Elements with a string index, in order of insertion. `index` is an open-addressing
hash table of positions, absent while there are few elements. `gens[i]` tells how
often gawk's table would have grown before element `i` went in.
"""
mutable struct StringTable{N}
    const keys::Vector{String}
    const vals::Vector{Value{N}}
    const hashes::Vector{UInt32}
    const gens::Vector{UInt8}
    index::Vector{Int32}
    live::Int
    gen::Int
    order::Vector{Int32}        # positions in gawk's order, when known
    ordered::Bool
end
StringTable{N}() where {N} = StringTable{N}(String[], Value{N}[], UInt32[], UInt8[], Int32[], 0, 0, Int32[], false)

@inline keyhash(s::String) = hash(s) % UInt32

function Base.empty!(T::StringTable)
    empty!(T.keys); empty!(T.vals); empty!(T.hashes); empty!(T.gens); T.index = Int32[]
    T.live = 0; T.gen = 0; T.order = Int32[]; T.ordered = false
    return T
end

"Position of the element with index `s`, or 0."
function find(T::StringTable, s::String)
    n = length(T.keys)
    h = keyhash(s)
    idx = T.index
    if isempty(idx)
        for i ∈ 1:n
            @inbounds if T.hashes[i] == h && T.vals[i].tag ≠ T_ABSENT && T.keys[i] == s
                return i
            end
        end
        return 0
    end
    mask = length(idx) - 1
    k = Int(h) & mask
    while true
        i = @inbounds idx[k+1]
        i == 0 && return 0
        if i > 0
            @inbounds if T.hashes[i] == h && T.keys[i] == s && T.vals[i].tag ≠ T_ABSENT
                return Int(i)
            end
        end
        k = (k + 1) & mask
    end
end

function linkslot!(T::StringTable, i::Int)
    idx = T.index
    mask = length(idx) - 1
    k = Int(@inbounds T.hashes[i]) & mask
    while @inbounds idx[k+1] > 0
        k = (k + 1) & mask
    end
    @inbounds idx[k+1] = i
    return
end

"Drop the deleted elements and rebuild the hash table."
function rehash!(T::StringTable)
    n = length(T.keys)
    if T.live < n
        j = 0
        for i ∈ 1:n
            T.vals[i].tag == T_ABSENT && continue
            j += 1
            if j < i
                T.keys[j] = T.keys[i]; T.vals[j] = T.vals[i]; T.hashes[j] = T.hashes[i]; T.gens[j] = T.gens[i]
            end
        end
        resize!(T.keys, j); resize!(T.vals, j); resize!(T.hashes, j); resize!(T.gens, j)
        T.ordered = false
        n = j
    end
    size = 32
    while size < 3 * (n + 1)
        size *= 2
    end
    T.index = zeros(Int32, size)
    for i ∈ 1:n
        linkslot!(T, i)
    end
    return
end

"Add an element that is not there yet; returns its position."
function insert!(T::StringTable{N}, s::String) where {N}
    n = length(T.keys)
    if isempty(T.index) ? n ≥ 8 : 3 * (n + 1) > 2 * length(T.index)
        rehash!(T)
        n = length(T.keys)
    end
    T.live += 1
    if T.gen == 0 || (T.gen < length(TABLESIZES) && T.live ÷ TABLESIZES[T.gen] > CHAINMAX)
        T.gen += 1
    end
    push!(T.keys, s); push!(T.vals, untyped(N)); push!(T.hashes, keyhash(s)); push!(T.gens, T.gen % UInt8)
    T.ordered = false
    isempty(T.index) || linkslot!(T, n + 1)
    return n + 1
end

function remove!(T::StringTable{N}, i::Int) where {N}
    if !isempty(T.index)
        mask = length(T.index) - 1
        k = Int(T.hashes[i]) & mask
        while T.index[k+1] ≠ i
            k = (k + 1) & mask
        end
        T.index[k+1] = -1
    end
    T.vals[i] = absent(N)
    T.keys[i] = ""
    T.live -= 1
    T.ordered = false
    return
end

"gawk's hash function for strings; it treats bytes as signed."
function gawkhash(s::String)
    h = UInt32(0)
    GC.@preserve s begin
        p = pointer(s)
        for i ∈ 1:ncodeunits(s)
            h = h * 0x0001003f + (reinterpret(Int8, unsafe_load(p, i)) % UInt32)
        end
    end
    return h
end

"""
Positions of the elements in gawk's order. gawk chains the elements of each bucket,
the newest first; when the table grows it takes them in order from the old buckets
to the front of the new ones. Deleting an element does not affect the others.
"""
function order!(T::StringTable)
    T.ordered && return T.order
    n = length(T.keys)
    hash = UInt32[gawkhash(T.keys[i]) for i ∈ 1:n]
    next = zeros(Int32, n)
    gen = 1
    size = TABLESIZES[1]
    heads = zeros(Int32, size)
    function grow()
        gen += 1
        newsize = TABLESIZES[gen]
        newheads = zeros(Int32, newsize)
        for b ∈ 1:size
            e = @inbounds heads[b]
            while e ≠ 0
                f = @inbounds next[e]
                c = Int(@inbounds(hash[e]) % newsize) + 1
                @inbounds next[e] = newheads[c]
                @inbounds newheads[c] = e
                e = f
            end
        end
        heads = newheads
        size = newsize
    end
    for i ∈ 1:n
        T.vals[i].tag == T_ABSENT && continue
        while gen < T.gens[i]
            grow()
        end
        c = Int(hash[i] % size) + 1
        next[i] = heads[c]
        heads[c] = i
    end
    while gen < T.gen
        grow()
    end
    out = sizehint!(Int32[], T.live)
    for b ∈ 1:size
        e = heads[b]
        while e ≠ 0
            push!(out, e)
            e = next[e]
        end
    end
    T.order = out
    T.ordered = true
    return out
end

# ----------------------------------------------------------------------------
# integers in general

"""
Integer indices in chains of pairs, laid out as in gawk because deleting an element
moves another one. The values of node `i` are at `2i-1` and `2i` in `vals`.
"""
mutable struct IntTable{N}
    heads::Vector{Int32}
    const nums::Vector{Int32}
    const vals::Vector{Value{N}}
    const next::Vector{Int32}
    const fill::Vector{UInt8}
    const free::Vector{Int32}
    count::Int
    gen::Int
end
IntTable{N}() where {N} = IntTable{N}(Int32[], Int32[], Value{N}[], Int32[], UInt8[], Int32[], 0, 0)

function Base.empty!(T::IntTable)
    T.heads = Int32[]
    empty!(T.nums); empty!(T.vals); empty!(T.next); empty!(T.fill); empty!(T.free)
    T.count = 0; T.gen = 0
    return T
end

function inthash(k::Int, size::Int)
    h = k % UInt32
    h ⊻= h << 3
    h += h >> 5
    h ⊻= h << 4
    h += h >> 17
    h ⊻= h << 25
    h += h >> 6
    return Int(h % UInt32(size)) + 1
end

"Position in `vals` of the element with index `k`, or 0."
function find(T::IntTable, k::Int)
    isempty(T.heads) && return 0
    b = @inbounds T.heads[inthash(k, length(T.heads))]
    while b ≠ 0
        @inbounds begin
            T.nums[2b-1] == k && return 2 * Int(b) - 1
            T.fill[b] == 2 && T.nums[2b] == k && return 2 * Int(b)
            b = T.next[b]
        end
    end
    return 0
end

function newnode!(T::IntTable{N}) where {N}
    isempty(T.free) || return pop!(T.free)
    push!(T.nums, 0, 0); push!(T.vals, absent(N), absent(N)); push!(T.next, 0); push!(T.fill, 0)
    return Int32(length(T.next))
end

function place!(T::IntTable, heads::Vector{Int32}, k::Int, v)
    h = inthash(k, length(heads))
    b = heads[h]
    if b == 0 || T.fill[b] == 2
        c = newnode!(T)
        T.fill[c] = 0
        T.next[c] = b
        heads[h] = c
        b = c
    end
    i = 2 * Int(b) - 1 + T.fill[b]
    T.fill[b] += 1
    T.nums[i] = k
    T.vals[i] = v
    return i
end

function grow!(T::IntTable{N}) where {N}
    T.gen += 1
    heads = zeros(Int32, TABLESIZES[T.gen])
    pairs = Tuple{Int,Value{N}}[]
    for h ∈ T.heads
        b = h
        while b ≠ 0
            for j ∈ 0:T.fill[b]-1
                push!(pairs, (Int(T.nums[2b-1+j]), T.vals[2b-1+j]))
            end
            b = T.next[b]
        end
    end
    empty!(T.nums); empty!(T.vals); empty!(T.next); empty!(T.fill); empty!(T.free)
    for (k, v) ∈ pairs
        place!(T, heads, k, v)
    end
    T.heads = heads
    return
end

function insert!(T::IntTable{N}, k::Int) where {N}
    isempty(T.heads) && grow!(T)
    T.count += 1
    T.gen < length(TABLESIZES) && T.count ÷ TABLESIZES[T.gen] > CHAINMAX && grow!(T)
    return place!(T, T.heads, k, untyped(N))
end

"Remove the element at position `i`; the head of the chain fills the gap."
function remove!(T::IntTable{N}, i::Int) where {N}
    b = Int32((i + 1) ÷ 2)
    h = inthash(Int(T.nums[i]), length(T.heads))
    if isodd(i) && T.fill[b] == 2
        T.nums[i] = T.nums[i+1]
        T.vals[i] = T.vals[i+1]
    end
    T.vals[2b-1+(T.fill[b]-1)] = absent(N)
    T.fill[b] -= 1
    head = T.heads[h]
    if T.fill[b] == 0
        if head == b
            T.heads[h] = T.next[b]
        else
            a = head
            while T.next[a] ≠ b
                a = T.next[a]
            end
            T.next[a] = T.next[b]
        end
        push!(T.free, b)
    elseif b ≠ head
        j = 2 * head - 2 + T.fill[head]
        T.nums[2b] = T.nums[j]
        T.vals[2b] = T.vals[j]
        T.vals[j] = absent(N)
        T.fill[b] = 2
        T.fill[head] -= 1
        if T.fill[head] == 0
            T.heads[h] = T.next[head]
            push!(T.free, head)
        end
    end
    T.count -= 1
    return
end

# ----------------------------------------------------------------------------
# integers from 0 on

# Indices below 1024 form one block, those from 2^m up to 2^(m+1) one each. A block
# is divided into leaves; these tables give for each block the logarithm of the size
# of its leaves, the number of its first leaf, and gawk's estimate of the leaf size.
function leafshift(m::Int)
    while (m = (m + 1) ÷ 2) > 10
    end
    return m
end
function leafguess(m::Int)
    while m ≥ 10
        m = (m + 1) ÷ 2
    end
    return 1 << m
end
const BLOCKEXP = Int[max(10, h - 1) for h ∈ 10:31]          # block h covers 2^(h-1) .. 2^h - 1
const LEAFSHIFT = Int[leafshift(m) for m ∈ BLOCKEXP]
const LEAFGUESS = Int[leafguess(m) for m ∈ BLOCKEXP]
const LEAFBASE = let base = 0, out = Int[]
    for (m, s) ∈ zip(BLOCKEXP, LEAFSHIFT)
        push!(out, base)
        base += 1 << (m - s)
    end
    out
end
const SMALLLEAVES = LEAFBASE[13]                             # leaves with a number below this are in a vector
const WASTE = 2048                                           # slots that may stay unused

mutable struct DenseTable{N}
    leaves::Vector{Vector{Value{N}}}
    counts::Vector{Int32}
    const far::Dict{Int,Int}                                 # leaf number → position, for large indices
    count::Int
    capacity::Int
    const none::Vector{Value{N}}
end
DenseTable{N}() where {N} = (none = Value{N}[]; DenseTable{N}(Vector{Value{N}}[], Int32[], Dict{Int,Int}(), 0, 0, none))

function Base.empty!(T::DenseTable{N}) where {N}
    T.leaves = Vector{Value{N}}[]
    T.counts = Int32[]
    empty!(T.far)
    T.count = 0; T.capacity = 0
    return T
end

@inline blockof(k::Int) = k < 1024 ? 1 : 55 - leading_zeros(k)  # 1024 → 2, 2048 → 3, ...
@inline function leafof(k::Int)
    b = blockof(k)
    s = @inbounds LEAFSHIFT[b]
    from = b == 1 ? 0 : 1 << (b + 8)
    return (@inbounds(LEAFBASE[b]) + ((k - from) >> s), k & ((1 << s) - 1), s, b)
end

@inline function leafposition(T::DenseTable, leaf::Int)
    leaf < SMALLLEAVES && return leaf < length(T.leaves) ? leaf + 1 : 0
    return get(T.far, leaf, 0)
end

"The leaf and position in it of the element with index `k ≥ 0`; position 0 when absent."
@inline function find(T::DenseTable{N}, k::Int) where {N}
    leaf, off, _, _ = leafof(k)
    p = leafposition(T, leaf)
    p == 0 && return (T.none, 0)
    v = @inbounds T.leaves[p]
    isempty(v) && return (T.none, 0)
    return @inbounds v[off+1].tag == T_ABSENT ? (T.none, 0) : (v, off + 1)
end

"Whether gawk would keep index `k` here rather than among the general integers."
hasroom(T::DenseTable, k::Int) = T.capacity + LEAFGUESS[blockof(k)] - T.count ≤ WASTE

function insert!(T::DenseTable{N}, k::Int) where {N}
    leaf, off, s, _ = leafof(k)
    p = leafposition(T, leaf)
    if p == 0
        if leaf < SMALLLEAVES
            while length(T.leaves) ≤ leaf
                push!(T.leaves, T.none)
                push!(T.counts, 0)
            end
            p = leaf + 1
        else
            while length(T.leaves) < SMALLLEAVES
                push!(T.leaves, T.none)
                push!(T.counts, 0)
            end
            push!(T.leaves, T.none)
            push!(T.counts, 0)
            p = length(T.leaves)
            T.far[leaf] = p
        end
    end
    v = T.leaves[p]
    if isempty(v)
        v = T.leaves[p] = fill(absent(N), 1 << s)
        T.capacity += 1 << s
    end
    v[off+1] = untyped(N)
    T.counts[p] += 1
    T.count += 1
    return (v, off + 1)
end

function remove!(T::DenseTable{N}, k::Int) where {N}
    leaf, off, s, _ = leafof(k)
    p = leafposition(T, leaf)
    v = T.leaves[p]
    v[off+1] = absent(N)
    T.count -= 1
    if (T.counts[p] -= 1) == 0
        T.leaves[p] = T.none
        T.capacity -= 1 << s
    end
    return
end

"Call `f(k)` for every index in ascending order."
function eachindex_(f, T::DenseTable)
    for p ∈ 1:min(length(T.leaves), SMALLLEAVES)
        leafindices(f, T, p, p - 1)
    end
    for leaf ∈ sort!(collect(keys(T.far)))
        leafindices(f, T, T.far[leaf], leaf)
    end
end
function leafindices(f, T::DenseTable, p::Int, leaf::Int)
    v = T.leaves[p]
    isempty(v) && return
    b = searchsortedlast(LEAFBASE, leaf)
    from = (b == 1 ? 0 : 1 << (b + 8)) + ((leaf - LEAFBASE[b]) << LEAFSHIFT[b])
    for i ∈ eachindex(v)
        v[i].tag ≠ T_ABSENT && f(from + i - 1)
    end
end

# ----------------------------------------------------------------------------
# arrays

const K_NONE, K_STRING, K_INT, K_DENSE = 0x00, 0x01, 0x02, 0x03

mutable struct AwkArray{N}
    kind::UInt8                 # which part was created first
    extra::UInt8                # with K_DENSE: where the other elements go
    stringsonly::Bool           # `ENVIRON`, `PROCINFO` and all arrays under `-M`
    special::UInt8              # `SYMTAB`, `FUNCTAB`, ... or 0
    name::String                # name, or index in the array that it is an element of
    parent::Union{Nothing,AwkArray{N}}
    str::StringTable{N}
    int::IntTable{N}
    dense::DenseTable{N}
    AwkArray{N}(name::String = ""; stringsonly::Bool = N ≢ Float64) where {N} =
        new{N}(K_NONE, K_NONE, stringsonly, 0x00, name, nothing)
end

"The name of an array as it appears in messages."
fullname(A::AwkArray) = A.parent ≡ nothing ? A.name : string(fullname(A.parent), "[\"", A.name, "\"]")

Base.length(A::AwkArray) = A.kind == K_NONE ? 0 : A.kind == K_STRING ? A.str.live :
    (A.kind == K_DENSE ? A.dense.count : 0) + extralength(A)
extralength(A::AwkArray) = (e = A.kind == K_DENSE ? A.extra : A.kind;
    e == K_NONE ? 0 : e == K_STRING ? A.str.live : A.int.count + (isdefined(A, :str) ? A.str.live : 0))
Base.isempty(A::AwkArray) = length(A) == 0

function Base.empty!(A::AwkArray)
    A.kind = K_NONE; A.extra = K_NONE
    isdefined(A, :str) && empty!(A.str)
    isdefined(A, :int) && empty!(A.int)
    isdefined(A, :dense) && empty!(A.dense)
    return A
end

needstr!(A::AwkArray{N}) where {N} = isdefined(A, :str) ? A.str : (A.str = StringTable{N}())
needint!(A::AwkArray{N}) where {N} = isdefined(A, :int) ? A.int : (A.int = IntTable{N}())
needdense!(A::AwkArray{N}) where {N} = isdefined(A, :dense) ? A.dense : (A.dense = DenseTable{N}())

"The integer that the text is the usual decimal form of, or `typemin(Int)`."
@inline function canonicalint(p::Ptr{UInt8}, n::Int)
    (n == 0 || n > 11) && return typemin(Int)
    b = unsafe_load(p, 1)
    neg = b == UInt8('-')
    i = neg ? 1 : 0
    i == n && return typemin(Int)
    b = unsafe_load(p, i + 1)
    b == UInt8('0') && return n == 1 ? 0 : typemin(Int)
    k = 0
    while i < n
        b = unsafe_load(p, i + 1)
        isdigitbyte(b) || return typemin(Int)
        k = 10k + Int(b - 0x30)
        i += 1
    end
    neg && (k = -k)
    return typemin(Int32) ≤ k ≤ typemax(Int32) ? k : typemin(Int)
end
canonicalint(s::String) = GC.@preserve s canonicalint(pointer(s), ncodeunits(s))

const NOINT = typemin(Int)

"""
    locate(A, k, s, create) -> (vector, position)

Where the value of the element with index `k` is, or, when `k` is `NOINT`, the one with
index `s`. Position 0 means that there is none; `create` adds it.
"""
@inline function locate(A::AwkArray{N}, k::Int, s::String, create::Bool) where {N}
    kind = A.kind
    if k ≠ NOINT
        if kind == K_DENSE && k ≥ 0
            v, i = find(A.dense, k)
            i ≠ 0 && return (v, i)
        end
        return locateint(A, k, create)
    end
    if kind ≠ K_NONE && isdefined(A, :str)
        T = A.str
        i = find(T, s)
        i ≠ 0 && return (T.vals, i)
    end
    create || return (Value{N}[], 0)
    return createstr!(A, s)
end

@noinline function locateint(A::AwkArray{N}, k::Int, create::Bool) where {N}
    kind = A.kind
    none = Value{N}[]
    if kind == K_NONE
        create || return (none, 0)
        if k ≥ 0
            A.kind = K_DENSE
            return insert!(needdense!(A), k)
        end
        A.kind = K_INT
        T = needint!(A)
        return (T.vals, insert!(T, k))
    end
    where_ = kind == K_DENSE ? A.extra : kind
    if where_ == K_INT
        i = find(A.int, k)
        i ≠ 0 && return (A.int.vals, i)
    elseif where_ == K_STRING
        s = intstring(k)
        i = find(A.str, s)
        i ≠ 0 && return (A.str.vals, i)
    end
    create || return (none, 0)
    if kind == K_DENSE && k ≥ 0 && hasroom(A.dense, k)
        return insert!(A.dense, k)
    end
    if where_ == K_NONE
        A.extra = where_ = K_INT
    end
    if where_ == K_INT
        T = needint!(A)
        return (T.vals, insert!(T, k))
    end
    T = needstr!(A)
    return (T.vals, insert!(T, intstring(k)))
end

function createstr!(A::AwkArray, s::String)
    if A.kind == K_NONE
        A.kind = K_STRING
    elseif A.kind == K_DENSE && A.extra == K_NONE
        A.extra = K_STRING
    end
    T = needstr!(A)
    i = insert!(T, s)
    return (T.vals, i)
end

"Delete an element; returns whether it was there."
function remove!(A::AwkArray, k::Int, s::String)
    A.kind == K_NONE && return false
    if k ≠ NOINT && A.kind == K_DENSE && k ≥ 0 && find(A.dense, k)[2] ≠ 0
        remove!(A.dense, k)
        if A.dense.count == 0
            A.kind = A.extra
            A.extra = K_NONE
            empty!(A.dense)
            A.kind == K_NONE && empty!(A)
        end
        return true
    end
    where_ = A.kind == K_DENSE ? A.extra : A.kind
    where_ == K_NONE && return false
    if k ≠ NOINT && where_ == K_INT
        i = find(A.int, k)
        i == 0 && return false
        remove!(A.int, i)
    else
        k ≠ NOINT && (s = intstring(k))
        isdefined(A, :str) || return false
        i = find(A.str, s)
        i == 0 && return false
        remove!(A.str, i)
        A.str.live == 0 && empty!(A.str)
    end
    # a part that has become empty makes way for the next
    strings = isdefined(A, :str) ? A.str.live : 0
    if where_ == K_INT && A.int.count == 0
        empty!(A.int)
        where_ = strings > 0 ? K_STRING : K_NONE
    elseif where_ == K_STRING && strings == 0
        where_ = K_NONE
    end
    A.kind == K_DENSE ? (A.extra = where_) : (A.kind = where_)
    return true
end

"The indices in the order in which gawk visits them."
function indices(A::AwkArray{N}) where {N}
    out = sizehint!(Value{N}[], length(A))
    A.kind == K_NONE && return out
    where_ = A.kind == K_DENSE ? A.extra : A.kind
    if where_ ≠ K_NONE
        if isdefined(A, :str) && A.str.live > 0
            for i ∈ order!(A.str)
                push!(out, string_(N, A.str.keys[i]))
            end
        end
        if where_ == K_INT
            T = A.int
            for h ∈ T.heads
                b = h
                while b ≠ 0
                    for j ∈ 0:T.fill[b]-1
                        push!(out, intkey(N, Int(T.nums[2b-1+j])))
                    end
                    b = T.next[b]
                end
            end
        end
    end
    A.kind == K_DENSE && eachindex_(k -> push!(out, intkey(N, k)), A.dense)
    return out
end
