# What gawk's options `-d` and `-g` write: a list of the variables, and the strings that
# are to be translated.

"""
Text as a constant between delimiters. Bytes that cannot be shown become escape
sequences; with `lines` the result is broken into pieces of 70 characters.
"""
function quotetext(s::AbstractString, delimiter::Char; lines::Bool = false)
    out = UInt8[]
    count = 0
    function put(b::UInt8)
        push!(out, b)
        if lines && (count += 1) ≥ 70
            push!(out, UInt8(delimiter), 0x0a, UInt8(delimiter))
            count = 0
        end
    end
    put(UInt8(delimiter))
    for b ∈ codeunits(s)
        j = findfirst(==(b), b"\a\b\f\n\r\t\v")
        if j ≢ nothing
            put(UInt8('\\'))
            put(b"abfnrtv"[j])
        elseif delimiter == '"' && (b == UInt8('"') || b == UInt8('\\'))
            put(UInt8('\\'))
            put(b)
        elseif 0x20 ≤ b < 0x7f
            put(b)
        else
            foreach(put, codeunits("\\" * string(b; base = 8, pad = 3)))
        end
    end
    put(UInt8(delimiter))
    return String(out)
end

"Open the file for a listing; when that fails, standard error serves."
function listingfile(I::Interp, name::String, what::String)
    dst = openoutput(I.world, name, false)
    dst isa Int || return (dst, dst ≢ I.world.stdout && dst ≢ I.world.stderr)
    printerr(I.world, "$(I.name): warning: could not open `$name' for writing: $(errortext(dst))\n")
    printerr(I.world, "$(I.name): warning: sending $what to standard error\n")
    return (I.world.stderr, false)
end

"Option `-d`: the global variables and their values."
function dumpvariables(I::Interp{N}, name::String) where {N}
    flushout(I)
    dst, owned = listingfile(I, name, "variable list")
    out = IOBuffer()
    for variable ∈ sort!([I.names; "FUNCTAB"; "SYMTAB"]; by = codeunits)
        I.opts.traditional && variable == "PROCINFO" && continue
        c = variable == "FUNCTAB" ? I.special[S_FUNCTAB] : variable == "SYMTAB" ? I.special[S_SYMTAB] : I.globals[variable]
        v = c.val.tag == T_ARRAY || c.special == S_NONE ? c.val : readspecial(I, c.special)
        write(out, variable, ": ")
        if v.tag == T_ARRAY
            write(out, "array, $(arraylength(I, v.obj::AwkArray{N})) elements")
        elseif v.tag == T_REGEX
            write(out, "@/", (v.obj::RegexSlot).text, "/")
        elseif v.tag ∈ (T_NUM, T_BOOL, T_STRNUM)
            write(out, longnumber(v.num))
        elseif v.tag == T_NEW
            write(out, "untyped variable")
        elseif v.tag == T_UNINIT && c.special == S_NONE
            write(out, "uninitialized scalar")
        else
            write(out, quotetext(tostr(I, v), '"'))
        end
        write(out, "\n")
    end
    write(dst, take!(out))
    flush(dst)
    owned && close(dst)
    return
end

"A number with 17 digits."
longnumber(x::BigInt) = string(x)
function longnumber(x::Union{Float64,BigFloat})
    isfinite(x) || return posixnan(x)
    out = UInt8[]
    writefloat!(out, x, Spec('g', 17), NumLocale(false))
    return String(out)
end

"Option `-g`: a template for the translation of the strings of the program."
function genpot(I::Interp)
    out = IOBuffer()
    for (file, line, one, many) ∈ I.prog.strings
        isempty(file) || println(out, "#: ", replace(file, r"^(\./)+" => ""), ":", line)
        println(out, "msgid ", quotetext(one, '"'; lines = true))
        many ≡ nothing || println(out, "msgid_plural ", quotetext(many, '"'; lines = true))
        println(out, many ≡ nothing ? "msgstr \"\"\n" : "msgstr[0] \"\"\nmsgstr[1] \"\"\n")
    end
    write(I.world.stdout, take!(out))
    flush(I.world.stdout)
    return 0
end
