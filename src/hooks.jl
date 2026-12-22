# Making `@awk '{ print $1 }' file` readable for Julia.
#
# A command line as one types it in a shell is not Julia syntax, and a macro sees its
# arguments only after they have been parsed. So when this package is loaded it puts
# itself in front of Julia's parser: the text after `@awk` is made into a string literal,
# up to the place where a shell would say that the command ends, and what the parser gets
# to see is `@awk(raw"...")`. All other text is passed on as it is.
#
# This file uses parts of Julia that are not in its manual: `Core._setparser!`, the
# tokenizer in `Base.JuliaSyntax`, and the hooks for scripts below.

const JS = Base.JuliaSyntax

const PARSER = Ref{Any}(nothing)            # what parsed Julia code before
const LOWERER = Ref{Any}(nothing)

"A piece of text that was replaced: where it begins in the new text, its new and its old length."
struct Rewrite
    start::Int
    new::Int
    old::Int
end

"""
    rewriteawk(text, from) -> (text, replacements)

Put the command lines after `@awk` into string literals, from byte `from` on.
"""
function rewriteawk(text::String, from::Int = 1)
    done = Rewrite[]
    head = from
    while (i = findawk(text, head, from)) > 0
        stop, complete = commandend(text, i)
        inside = codeunit(text, i - 1) == UInt8('(')
        start = inside ? i : assignmentstart(text, findprev('@', text, i))
        front = inside ? "" : start == i ? "(" : string("@awk(env = raw\"", Base.escape_raw_string(SubString(text, start, prevind(text, findprev('@', text, i)))), "\", ")
        literal = string(front, "raw\"", Base.escape_raw_string(SubString(text, i, stop)), !complete ? "" : inside ? "\"" : "\")")
        push!(done, Rewrite(start, ncodeunits(literal), stop - start + 1))
        text = string(SubString(text, 1, prevind(text, start)), literal, SubString(text, nextind(text, stop)))
        head = start + ncodeunits(literal)
    end
    return text, done
end

"Assignments such as `LC_ALL=C`; the value may have parentheses in a Julia expression."
const ASSIGNMENTS = r"(?:\b[A-Za-z_][A-Za-z_0-9]*=(?!=)(?:[^\s;|&<>()'\"\\]|\\.|\"(?:[^\"\\]|\\.)*\"|'[^']*'|(?<=\$)(\((?:[^()]|(?1))*\)))+[ \t]+)+$"
"What stands in front of them, so that they are not part of something else, such as `for i=1:3`."
const STATEMENTSTART = r"(?:^|[;(=?:>&|]|\b(?:begin|else|try|finally|return|quote)|@[\w.]+)[ \t]*$"

"""
Where the assignments begin that stand in front of the `@awk` at byte `at` as in a shell, or
the end of its name when there are none.
"""
function assignmentstart(text::String, at::Int)
    line = something(findprev('\n', text, at), 0) + 1
    m = Base.match(ASSIGNMENTS, SubString(text, line, prevind(text, at)))
    if m ≡ nothing || !occursin(STATEMENTSTART, SubString(text, line, prevind(text, line + m.offset - 1)))
        return last(findnext("awk", text, at)) + 1
    end
    return line + m.offset - 1
end

"The byte where the first command line after an `@awk` from `head` on begins, or 0."
function findawk(text::String, head::Int, from::Int)
    b = codeunits(text)
    occursin("awk", SubString(text, head)) || return 0
    before = 1:0
    for t ∈ JS.tokenize(SubString(text, from))
        r = Int(first(t.range))+from-1:Int(last(t.range))+from-1
        isempty(r) && continue
        if first(r) ≥ head && length(r) == 3 && view(b, r) == b"awk" && length(before) == 1 && last(before) == first(r) - 1 &&
           (b[first(before)] == UInt8('@') || endswith(SubString(text, 1, last(before)), "@Awkaline."))
            i = last(r) + 1
            startsline(b, i) && return i
            # `@awk(...)` as well, when that is not a call that Julia can read
            i < length(b) && b[i] == UInt8('(') && isfailure(PARSER[](text, "none", 1, i - 1, :atom)[1]) && return i + 1
        end
        before = r
    end
    return 0
end

"Whether what follows `@awk` is a command line, and not something that Julia understands."
function startsline(b, i::Int)
    n = length(b)
    i ≤ n && (b[i] == 0x20 || b[i] == 0x09) || return false
    while i ≤ n && (b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0d)
        i += 1
    end
    (i > n || b[i] ∈ b"\n),;#") && return false
    rest = String(b[i:min(n, i + 4)])
    (startswith(rest, "raw\"") || startswith(rest, "as @")) && return false
    if b[i] == UInt8('`')                   # a command literal, unless more follows it
        j = i + 1
        while j ≤ n && b[j] ≠ UInt8('`')
            j += b[j] == UInt8('\\') ? 2 : 1
        end
        j += 1
        while j ≤ n && (b[j] == 0x20 || b[j] == 0x09 || b[j] == 0x0d)
            j += 1
        end
        return j ≤ n && b[j] ∉ b"\n),;#"
    end
    return true
end

"""
The last byte of the command line that begins at byte `i`, and whether the line is
complete: a quotation may still be open, or the line may end with `|`.
"""
function commandend(text::String, i::Int)
    n = ncodeunits(text)
    P = ShellParser(string("awk", SubString(text, i)); julia = true)
    try
        parseline(P)
    catch e
        e isa ShellSyntax || rethrow()
        e.incomplete && return (lastindex(text), false)
        j = findnext(==(0x0a), P.src, clamp(P.pos, 1, length(P.src)))       # the macro reports the error
        P.pos = j ≡ nothing ? length(P.src) + 1 : j
    end
    stop = min(n, i + P.pos - 5)
    while stop > i && codeunit(text, stop) ∈ b" \t\r" && codeunit(text, stop - 1) ≠ UInt8('\\')
        stop -= 1
    end
    return (thisind(text, stop), true)
end

"The place in the old text of a number of bytes in the new one."
function oldoffset(offset::Int, done::Vector{Rewrite})
    shift = 0
    for r ∈ done
        offset < r.start && break
        offset < r.start + r.new - 1 && return r.start - 1 - shift + r.old
        shift += r.new - r.old
    end
    return offset - shift
end

function parsehook(code, filename, lineno, offset, options)
    parser = PARSER[]
    text = code isa Core.SimpleVector ? unsafe_string(code[1]::Ptr{UInt8}, code[2]::Int) : String(code)::String
    occursin("awk", text) || return parser(code, filename, lineno, offset, options)
    new, done = rewriteawk(text, offset + 1)
    isempty(done) && return parser(code, filename, lineno, offset, options)
    ex, stop = parser(new, filename, lineno, offset, options)
    return Core.svec(ex, oldoffset(Int(stop), done))
end

function installparser()
    PARSER[] ≡ nothing || return
    PARSER[] = Core._parse
    # called from code that was compiled before this package was loaded
    Core._setparser!(JS.fix_world_age(parsehook, typemax(UInt)))
    return
end

# ----------------------------------------------------------------------------
# scripts
#
# Julia parses the whole of a script before it runs `using Awkaline`, and stops at the
# first line that it cannot read. It runs the statements before that line and then throws
# the error. So the rest of the script has to be read again, now with this package at
# work. From Julia 1.13 on the error passes through a hook, the one for lowering, and the
# script continues from there. Before 1.13 it continues from the callback that Julia runs
# when it has loaded a package.

"The statements of a parsed file with their places."
function statements(ex)
    out = Tuple{LineNumberNode,Any}[]
    loc = LineNumberNode(1)
    function collect!(ex)
        for x ∈ ex.args
            if x isa LineNumberNode
                loc = x
            elseif x isa Expr && x.head ≡ :toplevel
                collect!(x)
            else
                push!(out, (loc, x))
            end
        end
    end
    collect!(ex)
    return out
end
isfailure(ex) = ex isa Expr && ex.head ∈ (:error, :incomplete)

"""
The statements of a file and the number of the first one that Julia cannot read by
itself, if it becomes readable with this package; else nothing.
"""
function unread(text::String, filename::String)
    occursin("awk", text) || return nothing
    plain = statements(PARSER[](text, filename, 1, 0, :all)[1])
    isempty(plain) || isfailure(plain[end][2]) || return nothing
    ours = statements(PARSER[](rewriteawk(text)[1], filename, 1, 0, :all)[1])
    k = length(plain)
    return k ≤ length(ours) && !isfailure(ours[k][2]) ? (ours, k) : nothing
end

function lowerhook(code, mod, rest...)
    if code isa Expr && code.head ≡ :call && length(code.args) == 2 && code.args[1] ≡ throw && code.args[2] isa Meta.ParseError
        code = Expr(:call, continuescript, mod, code.args[2])
    end
    return LOWERER[](code, mod, rest...)
end

"Go on with the script after the statement that Julia could not read."
function continuescript(mod::Module, failure::Meta.ParseError)
    source = failure.detail.source
    filename = String(source.filename)
    found = isscript(filename) ? unread(String(source.code), filename) : nothing
    found ≡ nothing && throw(failure)
    Core._setlowerer!(LOWERER[])
    finishscript(mod, filename, found[1][found[2]:end])
end

"Go on with the script when the package that the statement at hand names has been loaded."
function continueafter(package)
    isempty(Base.package_locks) || return       # part of another package
    filter!(f -> f ≢ continueafter, Base.package_callbacks)
    path = task_local_storage(:SOURCE_PATH)::String
    found = unread(read(path, String), path)
    found ≡ nothing && return
    # the statement has to be `using` or `import` itself, not something that contains it
    frames = [f.func for f ∈ stacktrace()]
    outer = findfirst(==(:include_string), frames)
    inner = outer ≡ nothing ? nothing : findprev(==(:require), frames, outer)
    direct = inner ≢ nothing && all(==(:eval), frames[inner+1:outer-1])
    here = findfirst(((_, ex),) -> ex isa Expr && ex.head ∈ (:using, :import) && Symbol(package.name) ∈ packages(ex), found[1])
    direct && here ≢ nothing ? finishscript(Main, path, found[1][here:end]) : explain(path)
    return
end
"The packages that `using` or `import` names."
function packages(ex::Expr)
    ex.head ≡ :. && return Any[ex.args[1]]
    ex.head ≡ :(:) || ex.head ≡ :as ? packages(ex.args[1]) : reduce(vcat, (packages(x) for x ∈ ex.args if x isa Expr); init = Any[])
end

"Run the rest of a script and end Julia as if the script had been read at once."
function finishscript(mod::Module, filename::String, rest)
    status = 0
    try
        loc = rest[1][1]
        try
            for (place, ex) ∈ rest
                loc = place
                Core.eval(mod, Expr(:toplevel, loc, ex))
            end
        catch e
            rethrow(LoadError(filename, loc.line, e))
        end
        if isdefined(Base, :should_use_main_entrypoint) && Base.invokelatest(Base.should_use_main_entrypoint)
            result = Base.invokelatest(Base.invokelatest(getglobal, Main, :main), ARGS)
            status = result ≡ nothing ? 0 : Int(Cint(result))
        end
    catch
        status = 1
        Base.invokelatest(Base.display_error, plaintrace(current_exceptions()))
    end
    exit(status)
end

"Exceptions without the frames that are only there because the script continued in here."
function plaintrace(stack)
    return Base.ExceptionStack(NamedTuple[(exception = e.exception, backtrace = plaintrace(stacktrace(e.backtrace))) for e ∈ stack])
end
function plaintrace(frames::Vector{Base.StackTraces.StackFrame})
    a = findfirst(f -> f.func ≡ :finishscript, frames)
    a ≡ nothing && return frames
    b = findnext(f -> f.func ≡ :include_string, frames, a)
    b ≡ nothing && return frames
    frames[b-1].func ≡ :eval && (b -= 1)        # Julia looks for this when it shortens the list
    while a > 1 && frames[a-1].func ∈ (:eval, Symbol("top-level scope")) && !isscript(string(frames[a-1].file))
        a -= 1
    end
    return [frames[1:a-1]; frames[b:end]]
end

isscript(path::AbstractString) =
    path == PROGRAM_FILE || (isfile(path) && isfile(PROGRAM_FILE) && samefile(path, PROGRAM_FILE)) || (PROGRAM_FILE == "-" && path == "stdin")

"Say why a file with `@awk` lines is about to fail."
function explain(path::AbstractString)
    printstyled(stderr, "Warning: "; color = :yellow, bold = true)
    println(stderr, "Julia has read ", path, " before Awkaline was loaded, and stops at the first line with @awk ",
            "that is not Julia syntax. Load Awkaline before that file is included.")
end

precompiling() = isdefined(Base, :generating_output) ? Base.generating_output() :
    (o = Base.JLOptions(); o.outputji ≠ C_NULL || o.outputo ≠ C_NULL)

"Get ready for a file with `@awk` lines of its own that loads this package."
function preparescript()
    path = get(task_local_storage(), :SOURCE_PATH, nothing)
    script = !isinteractive() && !isempty(PROGRAM_FILE) && !precompiling()
    resumes = isdefined(Core, :_setlowerer!) && isdefined(Core, :_lower)
    if script && resumes && (PROGRAM_FILE == "-" || (isfile(PROGRAM_FILE) && unread(read(PROGRAM_FILE, String), PROGRAM_FILE) ≢ nothing))
        LOWERER[] = Core._lower
        Core._setlowerer!(JS.fix_world_age(lowerhook, typemax(UInt)))
        path isa AbstractString && isscript(path) && return
    end
    path isa AbstractString && isfile(path) && unread(read(path, String), String(path)) ≢ nothing || return
    script && !resumes && isscript(path) ? push!(Base.package_callbacks, continueafter) : explain(path)
    return
end
