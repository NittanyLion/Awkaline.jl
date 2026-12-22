# The current record, its fields, and `split`.
#
# A record is divided only as far as needed. `I.record` is the text that was read,
# `I.starts` and `I.stops` give the places of the fields in it, and `I.fields` their
# values, absent until somebody asks. `I.rec` is `$0`; after a change to a field it is
# out of date ( `I.recok` is false ) until it is needed.

"Make `s` the current record, as read from the input."
@inline function setrecord!(I::Interp{N}, s::String) where {N}
    I.rec = input(N, s)
    newrecord!(I, s)
end
@inline function newrecord!(I::Interp, s::String)
    I.record = s
    I.recok = true
    I.parsed = 0
    I.scan = 0
    I.nf = -1
    return
end

@noinline function growfields!(I::Interp{N}, k::Int) where {N}
    m = max(64, k, 2 * length(I.starts))
    resize!(I.starts, m)
    resize!(I.stops, m)
    old = length(I.fields)
    resize!(I.fields, m)
    for j ∈ old+1:m
        I.fields[j] = absent(N)
    end
    return
end

@inline isblankbyte(b::UInt8) = b == 0x20 || b == 0x09 || b == 0x0a

"Divide the record until field `upto` is found or it ends."
@noinline function splitrecord!(I::Interp{N}, upto::Int) where {N}
    S = I.splitter
    s = I.record
    n = ncodeunits(s)
    if n == 0
        I.nf = I.parsed
        return
    end
    I.extensions ≢ nothing && splitentry!(I) && return
    mode = S.mode
    if mode == FS_BLANK
        splitblank!(I, s, n, upto)
    elseif mode == FS_CHAR && !S.blanklines
        splitbyte!(I, s, n, upto, S.byte)
    elseif mode == FS_CSV
        values = csvfields(s)
        k = length(values)
        k > length(I.starts) && growfields!(I, k)
        for j ∈ 1:k
            I.fields[j] = input(N, values[j])
        end
        I.parsed = I.nf = k
    else
        k = pieces!(I.starts, I.stops, I, S, s)
        k > length(I.fields) && growfields!(I, k)
        for j ∈ 1:k
            @inbounds I.fields[j] = absent(N)
        end
        I.parsed = I.nf = k
    end
    return
end

function splitblank!(I::Interp{N}, s::String, n::Int, upto::Int) where {N}
    i = I.scan
    k = I.parsed
    starts, stops, fields = I.starts, I.stops, I.fields
    GC.@preserve s begin
        p = pointer(s)
        while k < upto
            while i < n && isblankbyte(unsafe_load(p, i + 1))
                i += 1
            end
            i < n || break
            a = i
            while i < n && !isblankbyte(unsafe_load(p, i + 1))
                i += 1
            end
            k += 1
            k > length(starts) && growfields!(I, k)
            @inbounds starts[k] = a
            @inbounds stops[k] = i
            @inbounds fields[k] = absent(N)
        end
    end
    I.parsed = k
    I.scan = i
    i ≥ n && (I.nf = k)
    return
end

function splitbyte!(I::Interp{N}, s::String, n::Int, upto::Int, c::UInt8) where {N}
    i = I.scan
    k = I.parsed
    starts, stops, fields = I.starts, I.stops, I.fields
    GC.@preserve s begin
        p = pointer(s)
        while k < upto
            j = findbyte(p, n, i, c)
            k += 1
            k > length(starts) && growfields!(I, k)
            @inbounds starts[k] = i
            @inbounds stops[k] = j
            @inbounds fields[k] = absent(N)
            i = j + 1
            if j ≥ n
                I.nf = k
                break
            end
        end
    end
    I.parsed = k
    I.scan = i
    return
end

"""
    pieces!(starts, stops, I, S, s) -> count

Offsets of all the pieces into which `S` divides the string `s`, which is not empty.
What lies between two pieces is the separator.
"""
function pieces!(starts::Vector{Int}, stops::Vector{Int}, I::Interp, S::Splitter, s::String)
    n = ncodeunits(s)
    k = 0
    @inline function piece(a::Int, b::Int)
        k += 1
        if k > length(starts)
            m = max(32, 2k)
            resize!(starts, m)
            resize!(stops, m)
        end
        @inbounds starts[k] = a
        @inbounds stops[k] = b
    end
    mode = S.mode
    GC.@preserve s begin
        p = pointer(s)
        if mode == FS_BLANK
            i = 0
            while true
                while i < n && isblankbyte(unsafe_load(p, i + 1))
                    i += 1
                end
                i < n || break
                a = i
                while i < n && !isblankbyte(unsafe_load(p, i + 1))
                    i += 1
                end
                piece(a, i)
            end
        elseif mode == FS_CHAR
            i = 0
            while true
                j = findbyte(p, n, i, S.byte)
                S.blanklines && (j = findbyte(p, j, i, 0x0a))
                piece(i, j)
                j ≥ n && break
                i = j + 1
            end
        elseif mode == FS_EACH
            i = 0
            while i < n
                w = charwidth(p, n, i, I.opts.bytemode)
                piece(i, i + w)
                i += w
            end
        elseif mode == FS_NONE
            piece(0, n)
        elseif mode == FS_REGEX
            re = getregex(I, S.regex::RegexSlot)
            i = 0                               # where to search
            a = 0                               # start of the field
            while i < n
                so, eo = search(re, p, n, i)
                so < 0 && break
                if so == eo                     # an empty match does not separate
                    so < n || (i = n; piece(a, n); break)
                    i = so + charwidth(p, n, so, I.opts.bytemode)
                    i == n && piece(a, n)
                    continue
                end
                piece(a, so)
                i = a = eo
                i == n && piece(n, n)
            end
            i < n && piece(i, n)
        elseif mode == FS_PATTERN
            re = getregex(I, S.regex::RegexSlot)
            i = 0
            while i < n
                so, eo = search(re, p + i, n - i, 0)
                if k > 0 && so ≥ 0 && eo == 0   # an empty field right after another
                    i += charwidth(p, n, i, I.opts.bytemode)
                    so, eo = i < n ? search(re, p + i, n - i, 0) : search(re, p + n, 0, 0)
                end
                so < 0 && break
                piece(i + so, i + eo)
                i += eo
            end
        elseif mode == FS_WIDTHS
            i = 0
            for (skip, len) ∈ S.widths
                i < n || break
                i = skipchars(p, n, i, skip, I.opts.bytemode)
                j = len < 0 ? n : skipchars(p, n, i, len, I.opts.bytemode)
                piece(i, j)
                i = j
            end
        end
    end
    return k
end

"The fields of a line of comma-separated values."
function csvfields(s::String)
    out = String[]
    b = codeunits(s)
    n = length(b)
    n == 0 && return out
    i = 1
    buf = UInt8[]
    while true
        empty!(buf)
        while i ≤ n && b[i] ≠ UInt8(',')
            if b[i] == UInt8('"')
                i += 1
                while i ≤ n
                    if b[i] == UInt8('"') && i < n && b[i+1] == UInt8('"')
                        push!(buf, UInt8('"'))
                        i += 2
                    elseif b[i] == UInt8('"') && (i == n || b[i+1] == UInt8(','))
                        i += 1
                        break
                    else
                        push!(buf, b[i])
                        i += 1
                    end
                end
            else
                while i ≤ n && b[i] ≠ UInt8(',')
                    push!(buf, b[i])
                    i += 1
                end
            end
        end
        push!(out, String(copy(buf)))
        i > n && return out
        i += 1                                  # the comma
        if i > n
            push!(out, "")
            return out
        end
    end
end

# ----------------------------------------------------------------------------
# access

"The number of fields."
@inline function getnf(I::Interp)
    I.nf < 0 && splitrecord!(I, typemax(Int))
    return I.nf
end

"The value of field `k`."
@inline function fieldvalue(I::Interp{N}, k::Int) where {N}
    if k == 0
        I.recok || rebuild!(I)
        I.rec.tag == T_UNINIT && I.opts.lint && lint(I, "reference to uninitialized field `\$0'")
        return I.rec
    end
    if k > I.parsed
        I.nf < 0 && splitrecord!(I, k)
        k > I.parsed && return missingfield(I, k)
    end
    k < 0 && badfield(I, k)
    v = @inbounds I.fields[k]
    v.tag > T_UNINIT && return v
    return materialize!(I, k)
end
"The value of a field that does not exist: a string, though `typeof` calls it unassigned."
@noinline function missingfield(I::Interp{N}, k::Int) where {N}
    I.opts.lint && lint(I, "reference to uninitialized field `\$$k'")
    return nofield(N)
end
nofield(::Type{N}) where {N} = Value{N}(T_UNINIT, numzero(N), nothing)
@noinline badfield(I::Interp, k::Int) = fatal(I, "attempt to access field $k")

@noinline function materialize!(I::Interp{N}, k::Int) where {N}
    if I.fields[k].tag == T_UNINIT          # made by a change of `NF`
        I.opts.lint && I.fields[k].obj ≡ nothing && missingfield(I, k)
        return I.fields[k]
    end
    v = input(N, slice(I.record, I.starts[k], I.stops[k]))
    I.fields[k] = v
    return v
end

"The number in field `k`, read in place if possible."
@inline function fieldnumber(I::Interp{N}, k::Int) where {N}
    if N ≡ Float64 && k > 0
        k > I.parsed && I.nf < 0 && splitrecord!(I, k)
        if k ≤ I.parsed && @inbounds(I.fields[k].tag) == T_ABSENT
            s = I.record
            a = @inbounds I.starts[k]
            return GC.@preserve s parsenum(pointer(s) + a, @inbounds(I.stops[k]) - a, I.mode)[1]
        end
    end
    return tonum(I, fieldvalue(I, k))
end

"Assign to field `k`."
function setfield!(I::Interp{N}, k::Int, v::Value{N}) where {N}
    v.tag == T_BUF && (v = string_(N, tostring(v.obj::StringBuffer)))
    v.tag == T_NEW && (v = uninit(N))
    if k == 0
        I.rec = v
        newrecord!(I, tostr(I, v))
        return
    end
    k < 0 && badfield(I, k)
    k > I.parsed && I.nf < 0 && splitrecord!(I, k)
    if k > I.parsed
        resizefields!(I, k)
    end
    I.fields[k] = v
    I.recok = false
    return
end

"Make the number of fields `k`; new ones are empty."
function resizefields!(I::Interp{N}, k::Int) where {N}
    k > length(I.fields) && growfields!(I, k)
    for j ∈ I.parsed+1:k
        I.fields[j] = nofield(N)
    end
    I.parsed = I.nf = k
    return
end

function setnf!(I::Interp, k::Int)
    k < 0 && fatal(I, "NF set to negative value")
    old = getnf(I)
    I.opts.lint && k < old && lintonce(I, :nf, "decrementing NF is not portable to many awk versions")
    resizefields!(I, k)
    I.recok = false
    return
end

"Put `\$0` together from the fields."
@noinline function rebuild!(I::Interp{N}) where {N}
    n = getnf(I)
    buf = sizehint!(UInt8[], ncodeunits(I.record) + 16)
    record = I.record
    for k ∈ 1:n
        k > 1 && pushstring!(buf, I.ofs)
        v = I.fields[k]
        if v.tag == T_ABSENT
            GC.@preserve record pushbytes!(buf, pointer(record) + I.starts[k], I.stops[k] - I.starts[k])
        else
            appendtext!(buf, I, v)
        end
    end
    I.rec = string_(N, String(buf))
    I.recok = true
    return
end

# ----------------------------------------------------------------------------
# FS, FPAT and FIELDWIDTHS

"What the value of `FS` or a third argument of `split` means outside paragraph mode."
function separator(I::Interp, text::String, isregex::Bool)
    n = ncodeunits(text)
    if n == 0
        return Splitter(I.opts.traditional ? FS_NONE : FS_EACH)
    elseif n == 1
        b = codeunit(text, 1)
        return b == 0x20 && !isregex ? Splitter(FS_BLANK) : Splitter(FS_CHAR; byte = b)
    end
    return Splitter(FS_REGEX; regex = regexslot(I, text))
end

"Take over a new value of `FS`, or of `RS` as far as it matters for fields."
function choosefs!(I::Interp)
    if I.opts.csv
        I.splitter = Splitter(FS_CSV)
        return
    end
    v = I.special[S_FS].val
    text = tostr(I, v)
    if v.tag == T_REGEX || ncodeunits(text) ≠ 1
        S = v.tag == T_REGEX && !isempty(text) ? Splitter(FS_REGEX; regex = v.obj::RegexSlot) : separator(I, text, false)
    else
        S = separator(I, text, false)
        S.blanklines = I.rsmode == RS_PARAGRAPH && S.mode == FS_CHAR && S.byte ≠ 0x0a
    end
    I.splitter = S
    return
end

function choosefpat!(I::Interp)
    v = I.special[S_FPAT].val
    slot = v.tag == T_REGEX ? v.obj::RegexSlot : regexslot(I, tostr(I, v))
    I.splitter = Splitter(FS_PATTERN; regex = slot)
    return
end

function choosewidths!(I::Interp)
    text = tostr(I, I.special[S_FIELDWIDTHS].val)
    S = Splitter(FS_WIDTHS)
    b = codeunits(text)
    n = length(b)
    i = 1
    bad(k, at) = fatal(I, "invalid FIELDWIDTHS value, for field $k, near `$(String(b[at:n]))'")
    blank(i) = i ≤ n && (b[i] == 0x20 || b[i] == 0x09)
    function digits(i)
        x = 0
        while i ≤ n && isdigitbyte(b[i])
            x = min(10x + Int(b[i] - 0x30), 2^40)
            i += 1
        end
        return (x, i)
    end
    while true
        while blank(i)
            i += 1
        end
        i > n && break
        k = length(S.widths) + 1
        skip = 0
        at = i
        x, j = digits(i)
        if j > i && j ≤ n && b[j] == UInt8(':') && 0 < x ≤ typemax(UInt32)
            skip = x
            at = i = j + 1
            (i ≤ n && b[i] == UInt8('-') || blank(i)) && bad(k, i)
            x, j = digits(i)
        end
        if j == i && i ≤ n && b[i] == UInt8('*')
            i += 1
            while blank(i)
                i += 1
            end
            i ≤ n && fatal(I, "`*' must be the last designator in FIELDWIDTHS")
            push!(S.widths, (skip, -1))
            break
        end
        (j == i || (j ≤ n && !blank(j)) || !(0 < x ≤ typemax(UInt32))) && bad(k, at)
        push!(S.widths, (skip, x))
        i = j
    end
    I.splitter = S
    return
end

# ----------------------------------------------------------------------------
# split and patsplit

"The splitter for the third argument of `split`, or for `FS` when there is none."
function splitseparator(I::Interp{N}, v::Value{N}, given::Bool, constant::Bool) where {N}
    if !given
        I.opts.csv && return Splitter(FS_CSV)
        S = I.splitter
        I.rsmode ≠ RS_PARAGRAPH && S.mode ∈ (FS_BLANK, FS_CHAR, FS_EACH, FS_REGEX, FS_NONE) && return S
        v = I.special[S_FS].val
    end
    if v.tag == T_REGEX
        slot = v.obj::RegexSlot
        ncodeunits(slot.text) > 1 && return Splitter(FS_REGEX; regex = slot)
        isempty(slot.text) && return Splitter(FS_EACH)
        return Splitter(FS_CHAR; byte = codeunit(slot.text, 1))
    end
    S = separator(I, tostr(I, v), constant)
    S.mode == FS_NONE && (S.mode = FS_EACH)
    return S
end

"Fill `A` with the pieces of `s`, and `seps` with what is between them."
function splitinto!(I::Interp{N}, s::String, A::AwkArray{N}, seps::Union{Nothing,AwkArray{N}}, S::Splitter) where {N}
    isempty(s) && return 0
    if S.mode == FS_CSV
        values = csvfields(s)
        for (k, x) ∈ enumerate(values)
            setelement!(A, k, input(N, x))
        end
        return length(values)
    end
    starts, stops = Int[], Int[]
    n = pieces!(starts, stops, I, S, s)
    for k ∈ 1:n
        setelement!(A, k, input(N, slice(s, starts[k], stops[k])))
    end
    seps ≡ nothing && return n
    len = ncodeunits(s)
    outer = S.mode == FS_BLANK
    pattern = S.mode == FS_PATTERN
    first = n == 0 ? len : starts[1]
    (pattern || (outer && first > 0)) && setelement!(seps, 0, input(N, slice(s, 0, first)))
    for k ∈ 1:n-1
        setelement!(seps, k, input(N, slice(s, stops[k], starts[k+1])))
    end
    n > 0 && (pattern || (outer && stops[n] < len)) && setelement!(seps, n, input(N, slice(s, stops[n], len)))
    return n
end

"Set the element with an integer index."
@inline function setelement!(A::AwkArray{N}, k::Int, v::Value{N}) where {N}
    vec, i = A.stringsonly ? locate(A, NOINT, intstring(k), true) : locate(A, k, "", true)
    @inbounds vec[i] = v
    return
end
@inline function setelement!(A::AwkArray{N}, s::String, v::Value{N}) where {N}
    k = A.stringsonly ? NOINT : canonicalint(s)
    vec, i = locate(A, k, s, true)
    @inbounds vec[i] = v
    return
end
getelement(A::AwkArray{N}, s::String) where {N} = (k = A.stringsonly ? NOINT : canonicalint(s);
    (vec, i) = locate(A, k, s, false); i == 0 ? nothing : vec[i])
