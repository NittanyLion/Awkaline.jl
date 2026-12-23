# Commands of the small shell that make, move, change and remove files.
#
# An option that a command does not know is an error, here and in the other files with
# commands. Some options are there to protect files, so none is passed over in silence.

# ----------------------------------------------------------------------------
# helpers

"The bits that new files do not get: those of `umask` in this shell, or those of the Julia process."
mask(sh::Shell) = sh.umask ≥ 0 ? sh.umask : processmask()

function processmask()
    try
        for line ∈ eachline("/proc/self/status")
            startswith(line, "Umask:") && return parse(Int, strip(line[7:end]); base = 8)
        end
    catch e
        e isa InterruptException && rethrow()
    end
    dir = tempname()                        # there is no such file: see what a new folder gets
    mkdir(dir; mode = 0o777)
    bits = filemode(dir)
    rm(dir)
    return Int(0o777 & ~bits)
end

"Whether two results of `stat` are about the same file."
sameentry(s, t) = ispath(s) && s.inode == t.inode && s.device == t.device

"Whether the user may read ( 4 ), write ( 2 ) or execute ( 1 ) a file, as far as its mode tells."
function permits(s, bit::Int)
    ispath(s) || return false
    ids = processids()
    all_ = bit | bit << 3 | bit << 6
    haskey(ids, "Uid") && haskey(ids, "Gid") || return filemode(s) & all_ ≠ 0
    ids["Uid"][1] == 0 && return bit ≠ 1 || isdir(s) || filemode(s) & 0o111 ≠ 0
    return filemode(s) >> (s.uid == ids["Uid"][1] ? 6 : s.gid ∈ [ids["Gid"][1]; get(ids, "Groups", Int[])] ? 3 : 0) & bit ≠ 0
end
maywrite(s) = permits(s, 2)

function kindtext(s)
    isfile(s) && return filesize(s) == 0 ? "regular empty file" : "regular file"
    return isdir(s) ? "directory" : islink(s) ? "symbolic link" : isfifo(s) ? "fifo" : issocket(s) ? "socket" :
           isblockdev(s) ? "block special file" : "character special file"
end

"Ask on standard error; `true` when the next line of the input begins with a `y`."
function confirmed(C::Invocation, question::String)
    flushwriter!(C.out)
    write(C.err, "$(C.name): $question ")
    flush(C.err)
    R = Reader("-", C.in, false)
    answer = nextline!(C, R)
    giveback!(R)
    return answer ≢ nothing && startswith(answer, r"[yY]")
end

istrouble(e) = e isa SystemError || e isa Base.IOError
failuretext(e) = errortext(errornumber(e))

"The name of an entry of a folder, as messages show it."
within(dir::AbstractString, name::AbstractString) = endswith(dir, '/') ? string(dir, name) : string(dir, '/', name)
lastpart(name::String) = (s = rstrip(name, '/'); isempty(s) && !isempty(name) ? "/" : String(basename(s)))

"Set the times of a file. What Julia does not tell, the time of the last access, is set as well."
function settimes(path::String, accessed::Float64, modified::Float64)
    F = Base.Filesystem
    # Windows sets the times only of a file that is open for writing; elsewhere reading is tried first,
    # which a folder allows as well
    first, second = Sys.iswindows() ? (F.JL_O_WRONLY, F.JL_O_RDONLY) : (F.JL_O_RDONLY, F.JL_O_WRONLY)
    f = try
        F.open(path, first)
    catch e
        istrouble(e) || rethrow()
        F.open(path, second)                # a file that may be written but not read, or the other way around
    end
    try
        F.futime(f, accessed, modified)
    finally
        close(f)
    end
    return
end

# ----------------------------------------------------------------------------
# removing

@command "rm" attempt(C) do
    opts, names = takeoptions(C, "rRfiIdv", "", Dict("recursive" => 'r', "force" => 'f', "dir" => 'd', "verbose" => 'v'))
    how = lastgiven(opts, "fiI")
    recursive = has(opts, 'r') || has(opts, 'R')
    isempty(names) && (how == 'f' ? (return 0) : throw(CommandError("missing operand")))
    n = length(names)
    if how == 'I' && (recursive || n > 3)
        confirmed(C, "remove $n argument$(n == 1 ? "" : "s")$(recursive ? " recursively" : "")?") || return 0
    end
    rules = (; how, recursive, folders = has(opts, 'd'), verbose = has(opts, 'v'))
    return Int(:failed ∈ [removeentry(C, name, rules) for name ∈ names])
end

"Remove a file, or a folder with all that is in it: `:done`, `:kept` if the user said no, or `:failed`."
function removeentry(C::Invocation, name::String, rules)
    fail(why) = (complain(C, "cannot remove '$name': $why"); :failed)
    path = fullpath(C, name)
    try
        s = lstat(path)
        ispath(s) || return rules.how == 'f' ? :done : fail(errortext(Int(Libc.ENOENT)))
        folder = isdir(s)
        if folder
            rules.recursive || rules.folders || return fail("Is a directory")
            if lastpart(name) ∈ (".", "..")
                complain(C, "refusing to remove '.' or '..' directory: skipping '$name'")
                return :failed
            elseif sameentry(s, lstat("/"))
                complain(C, "it is dangerous to operate recursively on '$name'")
                return :failed
            elseif endswith(name, '/') && islink(String(rstrip(path, '/')))
                return fail("Not a directory")
            end
        end
        protected = rules.how ≠ 'f' && !islink(s) && !maywrite(s)
        ask = rules.how == 'i' || (protected && isterminal(C.in))
        what = (protected ? "write-protected " : "") * kindtext(s)
        if folder
            inside = readdir(path)
            if !isempty(inside)
                rules.recursive || return fail("Directory not empty")
                ask && !confirmed(C, "descend into $what '$name'?") && return :kept
                results = [removeentry(C, within(name, x), rules) for x ∈ inside]
                :failed ∈ results && return :failed
                :kept ∈ results && return :kept
            end
        end
        ask && !confirmed(C, "remove $what '$name'?") && return :kept
        rm(path)
        rules.verbose && putline(C, folder ? "removed directory '$name'" : "removed '$name'")
        return :done
    catch e
        istrouble(e) || rethrow()
        return fail(failuretext(e))
    end
end

@command "rmdir" attempt(C) do
    opts, names = takeoptions(C, "pv", "", Dict("parents" => 'p', "verbose" => 'v', "ignore-fail-on-non-empty" => '\1'))
    isempty(names) && throw(CommandError("missing operand"))
    status = 0
    for name ∈ names
        chain = [name]
        while has(opts, 'p') && (up = dirname(rstrip(chain[end], '/')); up ∉ ("", "/", "."))
            push!(chain, String(up))
        end
        for (k, dir) ∈ enumerate(chain)
            has(opts, 'v') && putline(C, "rmdir: removing directory, '$dir'")
            path = fullpath(C, dir)
            s = lstat(path)
            why = !ispath(s) ? absence(path) : !isdir(s) ? "Not a directory" : !isempty(readdir(path)) ? "Directory not empty" : ""
            if isempty(why)
                try
                    rm(path)
                    continue
                catch e
                    istrouble(e) || rethrow()
                    why = failuretext(e)
                end
            end
            if why ≠ "Directory not empty" || !has(opts, '\1')
                complain(C, "failed to remove $(k > 1 ? "directory " : "")'$dir': $why")
                status = 1
            end
            break
        end
    end
    status
end

# ----------------------------------------------------------------------------
# making

"""
The mode that `text` makes of the mode `m`: octal digits, or changes such as `u+rw,go=r`. The
bits in `spared` are left alone when the text does not say whose bits it means.
"""
function changedmode(text::AbstractString, m::Integer, folder::Bool, spared::Integer)
    m = Int(m) & 0o7777
    invalid() = throw(ArgumentError("mode"))
    if occursin(r"^[0-7]{1,5}$", text)
        n = parse(Int, text; base = 8)
        n > 0o7777 && invalid()
        return folder && length(text) < 5 ? n | (m & 0o6000) : n     # as GNU `chmod` does with folders
    end
    for piece ∈ split(text, ',')
        x = Base.match(r"^([ugoa]*)((?:[-+=](?:[ugo]|[rwxXst]*))+)$", piece)
        x ≡ nothing && invalid()
        who = isempty(x[1]) || 'a' ∈ x[1] ? "ugo" : x[1]
        for y ∈ eachmatch(r"([-+=])([ugo]|[rwxXst]*)", x[2])
            word = y[2]
            three = word == "u" ? m >> 6 & 7 : word == "g" ? m >> 3 & 7 : word == "o" ? m & 7 :
                    4 * ('r' ∈ word) + 2 * ('w' ∈ word) + ('x' ∈ word || ('X' ∈ word && (folder || m & 0o111 ≠ 0)))
            bits = field = 0
            for (c, shift, special) ∈ (('u', 6, 0o4000), ('g', 3, 0o2000), ('o', 0, 0))
                c ∈ who || continue
                bits |= three << shift | ('s' ∈ word ? special : 0)
                field |= 7 << shift | (folder && 's' ∉ word ? 0 : special)
            end
            'o' ∈ who && (field |= 0o1000; 't' ∈ word && (bits |= 0o1000))
            isempty(x[1]) && (bits &= ~Int(spared))
            m = y[1] == "+" ? m | bits : y[1] == "-" ? m & ~bits : m & ~field | bits
        end
    end
    return m
end

"The same for a command, where a text that is no mode is an error."
function modeof(C::Invocation, text::String, m::Integer, folder::Bool)
    try
        return changedmode(text, m, folder, mask(C.sh))
    catch e
        e isa ArgumentError || rethrow()
        throw(CommandError("invalid mode: ‘$(text)’"))
    end
end

"Make a folder that gets the mode `mode`, or the usual one."
function makefolder(sh::Shell, path::String, mode::Int = -1)
    mkdir(path; mode = 0o777)
    if mode ≥ 0 || sh.umask ≥ 0
        chmod(path, mode ≥ 0 ? mode : (0o777 & ~mask(sh)) | (filemode(path) & 0o2000))
    end
    return
end

@command "mkdir" attempt(C) do
    opts, names = takeoptions(C, "pv", "m", Dict("parents" => 'p', "mode" => 'm', "verbose" => 'v'))
    isempty(names) && throw(CommandError("missing operand"))
    mode = has(opts, 'm') ? modeof(C, value(opts, 'm'), 0o777, true) : -1
    status = 0
    for name ∈ names
        parts = [name]
        if has(opts, 'p')
            isdir(fullpath(C, name)) && continue
            while (up = dirname(rstrip(parts[1], '/')); up ∉ ("", "/") && !isdir(fullpath(C, String(up))))
                pushfirst!(parts, String(up))
            end
        end
        for part ∈ parts
            try
                makefolder(C.sh, fullpath(C, part), part ≡ parts[end] ? mode : -1)
            catch e
                istrouble(e) || rethrow()
                # with `-p`, something else is where a folder should be
                why = has(opts, 'p') && part ≢ parts[end] && ispath(fullpath(C, part)) ? errortext(Int(Libc.ENOTDIR)) : failuretext(e)
                complain(C, "cannot create directory ‘$(part)’: $why")
                status = 1
                break
            end
            has(opts, 'v') && putline(C, "mkdir: created directory '$part'")
        end
    end
    status
end

"Letters and digits for the name of a file; this leaves Julia's own random numbers alone."
randomletters(k::Int) = String([['a':'z'; 'A':'Z'; '0':'9'][Libc.rand(UInt32)%62+1] for _ ∈ 1:k])

@command "mktemp" attempt(C) do
    opts, names = takeoptions(C, "dqut", "p", Dict("directory" => 'd', "quiet" => 'q', "dry-run" => 'u', "tmpdir" => 'p', "suffix" => '\1');
                              optionallong = "p", valuedlong = "\1")
    length(names) > 1 && throw(CommandError("too many templates"))
    env = environment(C.sh)
    template = isempty(names) ? "tmp.XXXXXXXXXX" : names[1]
    suffix = value(opts, '\1')
    if !has(opts, '\1') && (j = findlast('X', template)) ≢ nothing
        template, suffix = template[1:j], template[nextind(template, j):end]
    end
    k = length(Base.match(r"X*$", template).match)
    k < 3 && throw(CommandError("too few X's in template ‘$(template * suffix)’"))
    if isempty(names) || has(opts, 'p') || has(opts, 't')
        dir = value(opts, 'p')
        has(opts, 't') && haskey(env, "TMPDIR") && (dir = env["TMPDIR"])
        isempty(dir) && (dir = get(env, "TMPDIR", "/tmp"))
        startswith(template, '/') && throw(CommandError("invalid template, ‘$(template)’; with --tmpdir, it may not be absolute"))
        template = within(dir, template)
    end
    F = Base.Filesystem
    for attempt ∈ 1:1000
        name = string(template[1:end-k], randomletters(k), suffix)
        path = fullpath(C, name)
        try
            if has(opts, 'u')
                ispath(lstat(path)) && continue
            elseif has(opts, 'd')
                mkdir(path; mode = 0o700)
            else
                close(F.open(path, F.JL_O_RDWR | F.JL_O_CREAT | F.JL_O_EXCL, 0o600))
            end
        catch e
            istrouble(e) || rethrow()
            errornumber(e) == Libc.EEXIST && attempt < 1000 && continue
            has(opts, 'q') || complain(C, "failed to create $(has(opts, 'd') ? "directory" : "file") via template ‘$(template * suffix)’: $(failuretext(e))")
            return 1
        end
        putline(C, name)
        return 0
    end
    1
end

"A time as whole seconds and nanoseconds, and back."
parted(t::Float64) = (floor(Int, t), clamp(round(Int, (t - floor(t)) * 1e9), 0, 999_999_999))
joined((seconds, nanos)::Tuple{Int,Int}) = seconds + nanos / 1e9

"The time in `[[CC]YY]MMDDhhmm[.ss]`, for `touch -t`."
function stamptime(K::Clock, text::String)
    m = Base.match(r"^(\d\d)??(\d\d)?(\d\d)(\d\d)(\d\d)(\d\d)(?:\.(\d\d))?$", text)
    m ≡ nothing && return nothing
    month, day, hour, minute = parse.(Int, (m[3], m[4], m[5], m[6]))
    second = m[7] ≡ nothing ? 0 : parse(Int, m[7])
    1 ≤ month ≤ 12 && 1 ≤ day ≤ 31 && hour < 24 && minute < 60 && second < 61 || return nothing
    year = if m[2] ≡ nothing
        localtime(K, floor(Int, time())).year + 1900
    else
        yy = parse(Int, m[2])
        m[1] ≡ nothing ? yy + (yy < 69 ? 2000 : 1900) : 100 * parse(Int, m[1]) + yy
    end
    return Float64(maketime(K, "$year $month $day $hour $minute $second", false))
end

@command "touch" attempt(C) do
    opts, names = takeoptions(C, "camf", "rdt", Dict("no-create" => 'c', "reference" => 'r', "date" => 'd'))
    isempty(names) && throw(CommandError("missing file operand"))
    K = Clock(environment(C.sh))
    now = time()
    t = now
    if has(opts, 't')
        t = something(stamptime(K, value(opts, 't')), NaN)
        isnan(t) && throw(CommandError("invalid date format ‘$(value(opts, 't'))’"))
    elseif has(opts, 'r')
        s = stat(fullpath(C, value(opts, 'r')))
        ispath(s) || throw(CommandError("failed to get attributes of '$(value(opts, 'r'))': $(absence(fullpath(C, value(opts, 'r'))))"))
        t = mtime(s)
    end
    if has(opts, 'd')
        t = try
            joined(parsedate(K, value(opts, 'd'), parted(t); dir = get(environment(C.sh), "TZDIR", "")))
        catch e
            e isa CommandError || rethrow()
            throw(CommandError("invalid date format ‘$(value(opts, 'd'))’"))
        end
    end
    status = 0
    for name ∈ names
        path = fullpath(C, name)
        try
            s = stat(path)
            if !ispath(s)
                has(opts, 'c') && continue
                close(openfile(C, name, true))
                s = stat(path)
            end
            only_a = has(opts, 'a') && !has(opts, 'm')
            settimes(path, has(opts, 'm') && !has(opts, 'a') ? now : t, only_a ? mtime(s) : t)
        catch e
            istrouble(e) || rethrow()
            complain(C, "cannot touch '$name': $(failuretext(e))")
            status = 1
        end
    end
    status
end

"Open a file for writing, with an error if that fails."
function openfile(C::Invocation, name::String, append::Bool)
    io = openoutput(inner(C), name, append)
    io isa Int && throw(SystemError(name, io))
    return io
end

rwx(m::Integer) = String([(m >> (8 - k)) & 1 == 1 ? "rwx"[k%3+1] : '-' for k ∈ 0:8])
modedigits(m::Integer) = string(m & 0o7777; base = 8, pad = 4)

@command "chmod" attempt(C) do
    options, rest = Set{Char}(), String[]
    model = nothing
    for (i, a) ∈ enumerate(C.args)
        if a == "--"
            append!(rest, C.args[i+1:end])
            break
        elseif Base.match(r"^-[Rvcf]+$", a) ≢ nothing
            union!(options, a[2:end])
        elseif startswith(a, "--reference=")
            model = a[13:end]
        elseif startswith(a, "--")
            letter = get(Dict("--recursive" => 'R', "--verbose" => 'v', "--changes" => 'c', "--silent" => 'f', "--quiet" => 'f'), a, nothing)
            letter ≡ nothing && throw(CommandError("unrecognized option '$a'"))
            push!(options, letter)
        elseif startswith(a, '-') && Base.match(r"^-[rwxXstugo,+=-]+$", a) ≡ nothing
            throw(CommandError("invalid option -- '$(a[2])'"))
        else
            push!(rest, a)
        end
    end
    isempty(rest) && throw(CommandError("missing operand"))
    if model ≡ nothing
        text = popfirst!(rest)
        modeof(C, text, 0, false)
        isempty(rest) && throw(CommandError("missing operand after ‘$(text)’"))
    else
        s = stat(fullpath(C, model))
        ispath(s) || throw(CommandError("failed to get attributes of '$model': $(absence(fullpath(C, model)))"))
        text = "0" * modedigits(filemode(s))
    end
    status = 0
    function change(name, named)
        path = fullpath(C, name)
        try
            l = lstat(path)
            now = stat(path)
            if islink(l) && !named
                return
            elseif !ispath(now)
                'f' ∈ options || complain(C, islink(l) ? "cannot operate on dangling symlink '$name'" : "cannot access '$name': $(absence(path))")
                status = 1
                return
            end
            old = Int(filemode(now)) & 0o7777
            new = modeof(C, text, old, isdir(now))
            chmod(path, new)
            show(m) = "$(modedigits(m)) ($(rwx(m)))"
            if new ≠ old && ('v' ∈ options || 'c' ∈ options)
                putline(C, "mode of '$name' changed from $(show(old)) to $(show(new))")
            elseif new == old && 'v' ∈ options
                putline(C, "mode of '$name' retained as $(show(new))")
            end
            'R' ∈ options && isdir(now) && foreach(n -> change(within(name, n), false), readdir(path))
        catch e
            istrouble(e) || rethrow()
            'f' ∈ options || complain(C, "changing permissions of '$name': $(failuretext(e))")
            status = 1
        end
    end
    foreach(n -> change(n, true), rest)
    status
end

# ----------------------------------------------------------------------------
# copying, moving and links

"What `cp` and `mv` keep in mind while they work."
struct Transfer
    C::Invocation
    how::Char                               # the last of `-f`, `-i` and `-n`
    newer::Bool                             # only over older files
    verbose::Bool
    recursive::Bool
    follow::Symbol                          # links to follow: `:all`, `:named` in the command, or `:none`
    keep::Set{Symbol}                       # what to keep of `:mode`, `:times`, `:owner` and `:links`; `:hard`: links instead of copies
    bits::Int                               # the bits that new files do not get
    made::Set{Tuple{UInt,UInt}}             # the files that this command has made
    twins::Dict{Tuple{UInt,UInt},String}    # where files with more than one name went
end
identity_(s) = (UInt(s.device), UInt(s.inode))

"The files to copy or move, each with the name that it gets."
function transfers(C::Invocation, opts, names::Vector{String})
    isempty(names) && throw(CommandError("missing file operand"))
    folder(name) = isdir(fullpath(C, name))
    trouble(name) = errortext(Int(ispath(fullpath(C, name)) ? Libc.ENOTDIR : Libc.ENOENT))
    if has(opts, 't')
        dir = value(opts, 't')
        folder(dir) || throw(CommandError("target directory '$dir': $(trouble(dir))"))
        return [(n, within(dir, lastpart(n))) for n ∈ names]
    end
    length(names) == 1 && throw(CommandError("missing destination file operand after '$(names[1])'"))
    target = pop!(names)
    if has(opts, 'T')
        length(names) > 1 && throw(CommandError("extra operand '$target'"))
        return [(names[1], target)]
    end
    folder(target) && return [(n, within(target, lastpart(n))) for n ∈ names]
    length(names) > 1 && throw(CommandError("target '$target': $(trouble(target))"))
    return [(names[1], target)]
end

"Whether a file that is there may be replaced: `:yes`, `:skip`, or `:no` if the user says so."
function mayreplace(T::Transfer, to::String, s, t)
    T.how == 'n' && return :skip
    T.newer && mtime(s) ≤ mtime(t) && return :skip
    protected = !islink(t) && !maywrite(t)
    ask = T.how == 'i' || (T.C.name == "mv" && T.how ≠ 'f' && protected && isterminal(T.C.in))
    ask || return :yes
    question = !protected ? "overwrite '$to'?" : T.C.name == "mv" || T.how == 'f' ?
               "replace '$to', overriding mode $(modedigits(filemode(t))) ($(rwx(filemode(t))))?" :
               "unwritable '$to' (mode $(modedigits(filemode(t))), $(rwx(filemode(t)))); try anyway?"
    return confirmed(T.C, question) ? :yes : :no
end

"Whether `to` would be inside the folder `from`."
function isinside(from::String, to::String)
    up = dirname(rstrip(abspath(to), '/'))
    isdir(up) || return false
    return startswith(realpath(up) * "/", rstrip(realpath(from), '/') * "/")
end

"Copy one file or folder; returns whether that went well."
function copyentry(T::Transfer, from::String, to::String, above::Vector{Tuple{UInt,UInt}})::Bool
    C = T.C
    fail(why) = (complain(C, why); false)
    a, b = fullpath(C, from), fullpath(C, to)
    s = T.follow == :all || (T.follow == :named && isempty(above)) ? stat(a) : lstat(a)
    ispath(s) || return fail("cannot stat '$from': $(absence(a))")
    isdir(s) && !T.recursive && return fail("-r not specified; omitting directory '$from'")
    l = lstat(b)
    t = islink(s) ? l : stat(b)
    exists = ispath(t)
    if exists
        sameentry(s, t) && return fail("'$from' and '$to' are the same file")
        isdir(t) && !isdir(s) && return fail("cannot overwrite directory '$to' with non-directory '$from'")
        !isdir(t) && isdir(s) && return fail("cannot overwrite non-directory '$to' with directory '$from'")
        if !isdir(t)
            identity_(l) ∈ T.made && return fail("will not overwrite just-created '$to' with '$from'")
            answer = mayreplace(T, to, s, t)
            answer == :yes || return answer == :skip
        end
    elseif islink(l)
        return fail("not writing through dangling symlink '$to'")
    end
    try
        if isdir(s)
            identity_(s) ∈ above && return fail("cannot copy cyclic symbolic link '$from'")
            isempty(above) && isinside(a, b) && return fail("cannot copy a directory, '$from', into itself, '$to'")
            if !exists
                mkdir(b; mode = 0o777)
                T.verbose && putline(C, "'$from' -> '$to'")
            end
            fine = true
            for n ∈ readdir(a)
                fine &= copyentry(T, within(from, n), within(to, n), [above; identity_(s)])
            end
            finishentry(T, b, s, exists)
            return fine
        end
        endswith(to, '/') && return fail("cannot create regular file '$to': Not a directory")
        if :hard ∈ T.keep
            exists && T.how ≠ 'f' && return fail("cannot create hard link '$to' to '$from': File exists")
            exists && rm(b)
            hardlink(a, b)
        elseif :links ∈ T.keep && s.nlink > 1 && haskey(T.twins, identity_(s))
            exists && rm(b)
            hardlink(T.twins[identity_(s)], b)
        elseif islink(s)
            exists && rm(b)
            symlink(readlink(a), b)
        elseif isfile(s) || !T.recursive
            why = copydata(T, from, a, b, s, exists)
            isempty(why) || return fail(why == "!" ? "cannot open '$from' for reading: Permission denied" : "cannot create regular file '$to': $why")
            finishentry(T, b, s, exists)
        else
            return fail("cannot copy '$from', a $(kindtext(s))")
        end
        :links ∈ T.keep && s.nlink > 1 && (T.twins[identity_(s)] = b)
        push!(T.made, identity_(lstat(b)))
        T.verbose && putline(C, "'$from' -> '$to'")
        return true
    catch e
        istrouble(e) || rethrow()
        return fail("cannot create $(isdir(s) ? "directory" : islink(s) ? "symbolic link" : "regular file") '$to': $(failuretext(e))")
    end
end

"Copy what is in a file. Returns an empty string, `!` if the file cannot be read, or the trouble with the target."
function copydata(T::Transfer, from::String, a::String, b::String, s, exists::Bool)
    F = Base.Filesystem
    src = openinput(inner(T.C), from == "-" ? "./-" : from)
    src isa Int && return src == Libc.EACCES ? "!" : errortext(src)
    try
        mode = isfile(s) ? Int(filemode(s)) & 0o777 : 0o666
        create() = F.open(b, F.JL_O_WRONLY | F.JL_O_CREAT | F.JL_O_EXCL, :mode ∈ T.keep ? mode & 0o700 : mode)
        dst = if exists
            try
                F.open(b, F.JL_O_WRONLY | F.JL_O_TRUNC)
            catch e
                istrouble(e) && T.how == 'f' || rethrow()
                rm(b)
                create()
            end
        else
            create()
        end
        try
            buffer = Vector{UInt8}(undef, 1 << 16)
            while (n = readbytes!(src, buffer)) > 0
                write(dst, view(buffer, 1:n))
            end
        finally
            close(dst)
        end
    finally
        src ≡ T.C.in || closestream(src)
    end
    return ""
end

"Give a copy the mode, the times and the owner that it is to have."
function finishentry(T::Transfer, b::String, s, exists::Bool)
    if :owner ∈ T.keep
        t = stat(b)
        (t.uid, t.gid) == (s.uid, s.gid) || try
            chown(b, Int(s.uid), Int(s.gid))
        catch e
            istrouble(e) || rethrow()       # only the superuser can give files away
        end
    end
    if :mode ∈ T.keep
        chmod(b, Int(filemode(s)) & 0o7777)
    elseif !exists && (isdir(s) || T.C.sh.umask ≥ 0)
        mode = isfile(s) || isdir(s) ? Int(filemode(s)) & 0o777 : 0o666
        chmod(b, (mode & ~T.bits) | (Int(filemode(b)) & 0o2000))
    end
    :times ∈ T.keep && settimes(b, mtime(s), mtime(s))
    return
end

const COPYOPTIONS = Dict("force" => 'f', "interactive" => 'i', "no-clobber" => 'n', "verbose" => 'v', "update" => 'u',
                         "target-directory" => 't', "no-target-directory" => 'T')

"The last of `-f`, `-i` and `-n`, and whether only older files are replaced."
function replacing(opts)
    how, newer = lastgiven(opts, "fin"), false
    for x ∈ get(opts, 'u', String[])
        isempty(x) || oneof(x, "--update", "all", "none", "older")
        newer = x ∈ ("", "older")
        x == "none" && (how = 'n')
    end
    return how, newer
end

@command "cp" attempt(C) do
    opts, names = takeoptions(C, "rRafinvuTdpPLHl", "t", merge(COPYOPTIONS, Dict("recursive" => 'r', "archive" => 'a', "dereference" => 'L', "link" => 'l',
        "no-dereference" => 'P', "preserve" => 'p')); optionallong = "up")
    how, newer = replacing(opts)
    recursive = has(opts, 'r') || has(opts, 'R') || has(opts, 'a')
    last = lastgiven(opts, "LPHda")
    follow = last == 'L' ? :all : last == 'H' ? :named : last == '\0' && !recursive ? :all : :none
    keep = Set{Symbol}()
    has(opts, 'a') && union!(keep, (:mode, :times, :owner, :links))
    has(opts, 'd') && push!(keep, :links)
    has(opts, 'l') && push!(keep, :hard)
    for x ∈ get(opts, 'p', String[]), w ∈ split(isempty(x) ? "mode,ownership,timestamps" : x, ',')
        w ∈ ("mode", "all") && push!(keep, :mode)
        w ∈ ("timestamps", "all") && push!(keep, :times)
        w ∈ ("ownership", "all") && push!(keep, :owner)
        w ∈ ("links", "all") && push!(keep, :links)
        w ∈ ("mode", "all", "timestamps", "ownership", "links") || throw(CommandError("invalid argument ‘$(w)’ for ‘--preserve’"))
    end
    pairs = transfers(C, opts, names)
    T = Transfer(C, how, newer, has(opts, 'v'), recursive, follow, keep, mask(C.sh), Set{Tuple{UInt,UInt}}(), Dict{Tuple{UInt,UInt},String}())
    return Int(false ∈ [copyentry(T, from, to, Tuple{UInt,UInt}[]) for (from, to) ∈ pairs])
end

@command "mv" attempt(C) do
    opts, names = takeoptions(C, "finvuT", "t", COPYOPTIONS; optionallong = "u")
    how, newer = replacing(opts)
    pairs = transfers(C, opts, names)
    T = Transfer(C, how, newer, has(opts, 'v'), true, :none, Set((:mode, :times, :owner, :links)), mask(C.sh), Set{Tuple{UInt,UInt}}(),
                 Dict{Tuple{UInt,UInt},String}())
    return Int(false ∈ [moveentry(T, from, to) for (from, to) ∈ pairs])
end

"Move one file or folder; returns whether that went well."
function moveentry(T::Transfer, from::String, to::String)::Bool
    C = T.C
    fail(why) = (complain(C, why); false)
    a, b = fullpath(C, from), fullpath(C, to)
    s, t = lstat(a), lstat(b)
    ispath(s) || return fail("cannot stat '$from': $(absence(a))")
    try
        if ispath(t)
            sameentry(s, t) && return fail("'$from' and '$to' are the same file")
            isdir(t) && !isdir(s) && return fail("cannot overwrite directory '$to' with non-directory '$from'")
            !isdir(t) && isdir(s) && return fail("cannot overwrite non-directory '$to' with directory '$from'")
            identity_(t) ∈ T.made && return fail("will not overwrite just-created '$to' with '$from'")
            answer = mayreplace(T, to, s, t)
            answer == :yes || return answer == :skip
            isdir(t) && !isempty(readdir(b)) && return fail("cannot overwrite '$to': Directory not empty")
        elseif endswith(to, '/') && !isdir(s)
            return fail("cannot move '$from' to '$to': Not a directory")
        end
        isdir(s) && isinside(a, b) && return fail("cannot move '$from' to a subdirectory of itself, '$to'")
        rename_(T, from, to, a, b, ispath(t)) || return false
        push!(T.made, identity_(lstat(b)))
        T.verbose && putline(C, "renamed '$from' -> '$to'")
        return true
    catch e
        istrouble(e) || rethrow()
        return fail("cannot move '$from' to '$to': $(failuretext(e))")
    end
end

"Give a file its new name, or copy and remove it when that is on another file system."
function rename_(T::Transfer, from::String, to::String, a::String, b::String, exists::Bool)
    try
        Base.Filesystem.rename(String(rstrip(a, '/')), String(rstrip(b, '/')))
        return true
    catch e
        # before Julia 1.12 it is `rename` itself that tries to copy, but not over something
        (e isa Base.IOError && e.code == Base.UV_EXDEV) || e isa ArgumentError || rethrow()
    end
    exists && rm(b)                         # a file, or an empty folder
    copyentry(Transfer(T.C, 'f', false, false, true, :none, T.keep, T.bits, Set{Tuple{UInt,UInt}}(), T.twins), from, to, Tuple{UInt,UInt}[]) || return false
    rm(a; recursive = true)
    return true
end

@command "ln" attempt(C) do
    opts, names = takeoptions(C, "sfinvTr", "t", Dict("symbolic" => 's', "force" => 'f', "interactive" => 'i', "no-dereference" => 'n', "verbose" => 'v',
        "no-target-directory" => 'T', "relative" => 'r', "target-directory" => 't'))
    isempty(names) && throw(CommandError("missing file operand"))
    how = lastgiven(opts, "fi")
    symbolic = has(opts, 's')
    folder(name) = isdir(fullpath(C, name)) && !(has(opts, 'n') && islink(fullpath(C, name)))
    pairs = if has(opts, 't')
        folder(value(opts, 't')) || throw(CommandError("target directory '$(value(opts, 't'))': $(ispath(fullpath(C, value(opts, 't'))) ? "Not a directory" : absence(fullpath(C, value(opts, 't'))))"))
        [(n, within(value(opts, 't'), lastpart(n))) for n ∈ names]
    elseif length(names) == 1
        [(names[1], within(".", lastpart(names[1])))]
    else
        target = pop!(names)
        has(opts, 'T') && length(names) > 1 && throw(CommandError("extra operand '$target'"))
        if !has(opts, 'T') && folder(target)
            [(n, within(target, lastpart(n))) for n ∈ names]
        else
            length(names) > 1 && throw(CommandError("target '$target': $(errortext(Int(ispath(fullpath(C, target)) ? Libc.ENOTDIR : Libc.ENOENT)))"))
            [(names[1], target)]
        end
    end
    status = 0
    trouble(text) = (complain(C, text); status = 1)
    for (from, to) ∈ pairs
        a, b = fullpath(C, from), fullpath(C, to)
        s, t = lstat(a), lstat(b)
        what = symbolic ? "symbolic link" : "hard link"
        try
            if !symbolic && !ispath(s)
                trouble("failed to access '$from': $(absence(a))")
                continue
            elseif !symbolic && isdir(s)
                trouble("$from: hard link not allowed for directory")
                continue
            elseif ispath(t)
                same = sameentry(s, t) && lastpart(from) == lastpart(to) && samefile(dirname(abspath(a)), dirname(abspath(b)))
                if same && how ≠ '\0'
                    trouble("'$from' and '$to' are the same file")
                    continue
                elseif how == '\0'
                    trouble("failed to create $what '$to': File exists")
                    continue
                elseif isdir(t)
                    trouble("$to: cannot overwrite directory")
                    continue
                elseif how == 'i' && !confirmed(C, "replace '$to'?")
                    status = 1
                    continue
                end
                rm(b)
            end
            text = !has(opts, 'r') ? from : relpath(canonical(a, :any), canonical(String(dirname(abspath(b))), :any))
            symbolic ? symlink(text, b) : hardlink(a, b)
            has(opts, 'v') && putline(C, symbolic ? "'$to' -> '$text'" : "'$to' => '$from'")
        catch e
            istrouble(e) || rethrow()
            trouble("failed to create $what '$to': $(failuretext(e))")
        end
    end
    status
end

"""
A path without links, `.` and `..`, or `nothing` when parts are missing that have to be there:
all of them for `:all`, all but the last for `:most`, and none for `:any`.
"""
function canonical(path::String, need::Symbol)
    parts = split(abspath(path), '/'; keepempty = false)
    endswith(path, '/') && need == :most && push!(parts, ".")
    out = "/"
    hops = 0
    while !isempty(parts)
        part = popfirst!(parts)
        part == "." && continue
        if part == ".."
            out = dirname(out)
            continue
        end
        next = joinpath(out, part)
        s = lstat(next)
        if islink(s)
            (hops += 1) > 40 && return nothing
            target = readlink(next)
            isabspath(target) && (out = "/")
            prepend!(parts, split(target, '/'; keepempty = false))
            continue
        elseif !ispath(s)
            need == :all && return nothing
            need == :most && any(≠("."), parts) && return nothing
        elseif !isdir(s) && !isempty(parts) && need ≠ :any
            return nothing
        end
        out = next
    end
    return out
end

@command ("realpath", "readlink") attempt(C) do
    real = C.name == "realpath"
    opts, names = real ? takeoptions(C, "emqsz", "", Dict("canonicalize-existing" => 'e', "canonicalize-missing" => 'm', "quiet" => 'q', "strip" => 's',
                                                         "no-symlinks" => 's', "zero" => 'z', "relative-to" => '\1'); valuedlong = "\1") :
                  takeoptions(C, "femnqsvz", "", Dict("canonicalize" => 'f', "canonicalize-existing" => 'e', "canonicalize-missing" => 'm', "no-newline" => 'n',
                                                     "quiet" => 'q', "silent" => 's', "verbose" => 'v', "zero" => 'z'))
    isempty(names) && throw(CommandError("missing operand"))
    how = lastgiven(opts, "fem")
    need = how == 'e' ? :all : how == 'm' ? :any : :most
    from = has(opts, '\1') ? canonical(fullpath(C, value(opts, '\1')), need) : ""
    from ≡ nothing && throw(CommandError("$(value(opts, '\1')): $(absence(fullpath(C, value(opts, '\1'))))"))
    status = 0
    for name ∈ names
        path = fullpath(C, name)
        text = if real || how ≠ '\0'
            isempty(name) ? nothing : real && has(opts, 's') ? rstrip(normpath(abspath(path)), '/') : canonical(path, need)
        else
            islink(path) ? readlink(path) : nothing
        end
        if text ≡ nothing
            status = 1
            if real ? !has(opts, 'q') : has(opts, 'v')
                complain(C, "$name: $(!real && how == '\0' && ispath(path) ? "Invalid argument" : absence(path))")
            end
            continue
        end
        has(opts, '\1') && (text = relpath(String(text), from))
        put(C, isempty(text) ? "/" : text, has(opts, 'z') ? "\0" : has(opts, 'n') && !real && length(names) == 1 ? "" : "\n")
    end
    status
end

@command "basename" attempt(C) do
    opts, names = takeoptions(C, "az", "s", Dict("multiple" => 'a', "suffix" => 's', "zero" => 'z'); first = true)
    isempty(names) && throw(CommandError("missing operand"))
    suffix = value(opts, 's')
    if !has(opts, 'a') && !has(opts, 's')
        atmost(names, 2)
        length(names) == 2 && (suffix = pop!(names))
    end
    for name ∈ names
        s = lastpart(name)
        put(C, s ≠ suffix && endswith(s, suffix) ? String(chopsuffix(s, suffix)) : s, has(opts, 'z') ? "\0" : "\n")
    end
    0
end
@command "dirname" attempt(C) do
    opts, names = takeoptions(C, "z", "", Dict("zero" => 'z'))
    isempty(names) && throw(CommandError("missing operand"))
    for name ∈ names
        s = rstrip(name, '/')
        j = findlast('/', s)
        up = isempty(s) && !isempty(name) ? "/" : j ≡ nothing ? "." : (d = rstrip(s[1:prevind(s, j)], '/'); isempty(d) ? "/" : String(d))
        put(C, up, has(opts, 'z') ? "\0" : "\n")
    end
    0
end

# ----------------------------------------------------------------------------
# listing

"A size as `ls -h` shows it: at most three digits, rounded up."
function humansize(n::Integer)
    n < 1024 && return string(n)
    k = 0
    x = big(n) // 1
    while x ≥ 1024 && k < 6
        x //= 1024
        k += 1
    end
    tenths = ceil(Int, 10x)
    tenths < 100 && return string(tenths ÷ 10, '.', tenths % 10, "KMGTPE"[k])
    whole = ceil(Int, x)
    return whole ≥ 1024 && k < 6 ? "1.0" * "KMGTPE"[k+1] : string(whole, "KMGTPE"[k])
end

"A name between double quotes, or with just the escape sequences for `-b`."
function cquoted(s::String, quotes::Bool)
    out = IOBuffer()
    for c ∈ s
        k = findfirst(c, "\a\b\f\n\r\t\v")
        if k ≢ nothing
            print(out, '\\', "abfnrtv"[k])
        elseif c == '\\' || (quotes && c == '"') || (!quotes && c == ' ')
            print(out, '\\', c)
        elseif !isvalid(c) || iscntrl(c)
            foreach(b -> print(out, '\\', string(b; base = 8, pad = 3)), codeunits(string(c)))
        else
            print(out, c)
        end
    end
    text = String(take!(out))
    return quotes ? "\"$text\"" : text
end

const LISTOPTIONS = Dict("all" => 'a', "almost-all" => 'A', "directory" => 'd', "reverse" => 'r', "recursive" => 'R', "human-readable" => 'h',
    "classify" => 'F', "dereference" => 'L', "dereference-command-line" => 'H', "ignore" => 'I', "ignore-backups" => 'B', "inode" => 'i',
    "numeric-uid-gid" => 'n', "no-group" => 'G', "size" => 's', "quote-name" => 'Q', "escape" => 'b', "literal" => 'N', "hide-control-chars" => 'q',
    "width" => 'w', "tabsize" => 'T', "kibibytes" => 'k', "hide" => '\1', "color" => '\2', "time-style" => '\3', "full-time" => '\4',
    "group-directories-first" => '\5', "sort" => '\6', "file-type" => '\a')

@command ("ls", "dir") attempt(C) do
    opts, args = takeoptions(C, "1aAbBcCdfFgGhHiklLmnNopqQrRsStUvxX", "IwT", LISTOPTIONS; valuedlong = "\1\3\6", optionallong = "\2F")
    if has(opts, '\2')
        when = isempty(value(opts, '\2')) ? "always" : oneof(value(opts, '\2'), "--color", "always", "yes", "force", "never", "no", "none", "auto", "tty", "if-tty"; status = 1)
        when ∈ ("always", "yes", "force") && throw(CommandError("--color=$when: not supported"))
    end
    terminal = isterminal(C.out.dst)
    env = environment(C.sh)
    bytes = byteorder(env)
    now = time()
    K = Clock(env)

    # the last of the options for the layout and for the order counts, but `-1` does not end `-l`
    layout = terminal || C.name == "dir" ? 'C' : '1'
    for x ∈ get(opts, '\0', String[])
        c = x[1]
        c ∈ "lgno\4" ? (layout = 'l') : c ∈ "Cxm" ? (layout = c) : c == '1' && layout ≠ 'l' && (layout = '1')
    end
    long = layout == 'l'
    has(opts, '\6') && (opts['\6'] = [oneof(value(opts, '\6'), "--sort", "none", "size", "time", "version", "extension", "name", "width"; status = 1)])
    sorts = Dict("none" => 'U', "size" => 'S', "time" => 't', "version" => 'v', "extension" => 'X', "name" => '1', "width" => '2')
    order = '1'
    for x ∈ get(opts, '\0', String[])
        c = x[1]
        c ∈ "UStvX" ? (order = c) : c == 'f' ? (order = 'U') : c == '\6' && (order = sorts[value(opts, c)])
    end
    when = has(opts, 'c') ? ctime : mtime
    has(opts, 'c') && !long && order == '1' && (order = 't')
    style = has(opts, '\4') ? "full-iso" : value(opts, '\3', get(env, "TIME_STYLE", "locale"))
    formats = startswith(style, '+') ? [split(style[2:end], '\n'); split(style[2:end], '\n')][[1, end]] : style == "full-iso" ? fill("%Y-%m-%d %H:%M:%S.%N %z", 2) :
              style == "long-iso" ? fill("%Y-%m-%d %H:%M", 2) : style == "iso" ? ["%Y-%m-%d ", "%m-%d %H:%M"] : style == "locale" ? ["%b %e  %Y", "%b %e %H:%M"] :
              throw(CommandError("invalid argument ‘$(style)’ for ‘time style’"))
    function timetext(t)
        text = String(formats[now - 15778476 < t ≤ now ? 2 : 1])
        whole = floor(Int, t)
        return formattime(K, replace(text, "%N" => lpad(string(floor(Int, (t - whole) * 1e9)), 9, '0')), whole, false)
    end
    wide = has(opts, 'w') ? wholenumber(value(opts, 'w'), "line width"; least = 0) : terminal ? displaysize(C.out.dst)[2] : something(tryparse(Int, get(env, "COLUMNS", "")), 80)
    tab = has(opts, 'T') ? wholenumber(value(opts, 'T'), "tab size"; least = 0) : 8
    marking = has(opts, 'F') && value(opts, 'F') ∉ ("never", "none", "no") ? 'F' : has(opts, '\a') ? 't' : has(opts, 'p') ? 'p' : ' '
    writing = lastgiven(opts, "NbQ")
    info(path, named = false) = has(opts, 'L') || (named && has(opts, 'H')) ? stat(fullpath(C, path)) : lstat(fullpath(C, path))
    function nametext(n)
        writing == 'Q' && return cquoted(n, true)
        writing == 'b' && return cquoted(n, false)
        writing == '\0' && terminal && occursin(r"[\s'\"\\$&;|<>()*?!#~`\[\]{}]|^$", n) && return singlequoted(n)
        return has(opts, 'q') || (terminal && writing ≠ 'N') ? map(c -> !isvalid(c) || iscntrl(c) ? '?' : c, n) : n
    end
    function mark(s)
        marking == ' ' && return ""
        isdir(s) && return "/"
        marking == 'p' && return ""
        return islink(s) ? "@" : isfifo(s) ? "|" : issocket(s) ? "=" : marking == 'F' && isfile(s) && filemode(s) & 0o111 ≠ 0 ? "*" : ""
    end
    number(n) = has(opts, 'h') ? humansize(n) : string(n)
    blocks(s) = has(opts, 'h') ? humansize(512 * Int(s.blocks)) : string(cld(Int(s.blocks), 2))
    widest(x) = maximum(textwidth, x; init = 0)

    "Names with what `stat` tells about them, in order."
    function arrange!(items)
        names(x) = bytes ? x[1] : collationkey(x[1])
        order == 'U' || sort!(items; by = names)
        order == 't' && sort!(items; by = x -> -when(x[2]), alg = MergeSort)
        order == 'S' && sort!(items; by = x -> -filesize(x[2]), alg = MergeSort)
        order == 'v' && sort!(items; by = x -> versionkey(x[1]), alg = MergeSort)
        order == '2' && sort!(items; by = x -> textwidth(x[1]), alg = MergeSort)
        order == 'X' && sort!(items; by = x -> (j = findlast('.', x[1]); j ≡ nothing ? "" : x[1][j:end]), alg = MergeSort)
        has(opts, 'r') && order ≠ 'U' && reverse!(items)
        return items
    end
    function show(items, dir)
        has(opts, '\5') && sort!(items; by = x -> !isdir(isempty(dir) ? fullpath(C, x[1]) : fullpath(C, within(dir, x[1]))), alg = MergeSort)
        stats = last.(items)
        texts = nametext.(first.(items))
        inodes = has(opts, 'i') ? [string(Int(s.inode)) for s ∈ stats] : String[]
        sizes = has(opts, 's') ? blocks.(stats) : String[]
        a, b = widest(inodes), widest(sizes)
        lined = layout ∈ ('m', '1') && false
        front(k) = (isempty(inodes) ? "" : lpad(inodes[k], lined ? 0 : a) * " ") * (isempty(sizes) ? "" : lpad(sizes[k], lined ? 0 : b) * " ")
        if long
            links = [string(Int(s.nlink)) for s ∈ stats]
            users = has(opts, 'g') ? String[] : [has(opts, 'n') ? string(Int(s.uid)) : username(s.uid) for s ∈ stats]
            groups = has(opts, 'o') || has(opts, 'G') ? String[] : [has(opts, 'n') ? string(Int(s.gid)) : groupname(s.gid) for s ∈ stats]
            function sizetext(s)
                ischardev(s) || isblockdev(s) || return number(filesize(s))
                r = UInt64(s.rdev)
                return "$((r >> 8) & 0xfff | (r >> 32) & ~UInt64(0xfff)), $(r & 0xff | (r >> 12) & ~UInt64(0xff))"
            end
            lengths = sizetext.(stats)
            times = [timetext(when(s)) for s ∈ stats]
            c, u, g, z, t = widest(links), widest(users), widest(groups), widest(lengths), widest(times)
            pad = has(opts, 'n') ? lpad : rpad
            for (k, s) ∈ enumerate(stats)
                path = isempty(dir) ? items[k][1] : within(dir, items[k][1])
                tail = mark(s)
                if islink(s)
                    target = try readlink(fullpath(C, path)) catch; "" end
                    tail = " -> " * nametext(target) * mark(stat(fullpath(C, path)))
                end
                put(C, front(k), modetext(s), " ", lpad(links[k], c), " ", isempty(users) ? "" : pad(users[k], u) * " ", isempty(groups) ? "" : pad(groups[k], g) * " ",
                    lpad(lengths[k], z), " ", rpad(times[k], t), " ", texts[k], tail, "\n")
            end
            return
        end
        texts = [front(k) * texts[k] * mark(stats[k]) for k ∈ eachindex(texts)]
        isempty(texts) && return
        if layout == 'm'
            col = 0
            for (k, x) ∈ enumerate(texts)
                w = textwidth(x)
                if k > 1
                    fits = wide == 0 || col + w + 2 < wide
                    put(C, fits ? ", " : ",\n")
                    col = fits ? col + 2 : 0
                end
                put(C, x)
                col += w
            end
            put(C, "\n")
        elseif layout == '1'
            foreach(x -> putline(C, x), texts)
        else
            columns_(C, texts, wide, tab, layout == 'C')
        end
    end

    isempty(args) && (args = ["."])
    status = 0
    files, dirs = Tuple{String,Any}[], Tuple{String,Any}[]
    # links to folders are followed, unless the list is about the links
    through = !(long || has(opts, 'd') || marking == 'F')
    for a ∈ args
        s = info(a, true)
        islink(s) && through && isdir(fullpath(C, a)) && (s = stat(fullpath(C, a)))
        if !ispath(s)
            complain(C, "cannot access '$a': $(absence(fullpath(C, a)))")
            status = 2
        else
            push!(isdir(s) && !has(opts, 'd') ? dirs : files, (a, s))
        end
    end
    show(arrange!(files), "")
    opening = isempty(files)
    function list(dir, named)
        names = try
            readdir(fullpath(C, dir); sort = order ≠ 'U')
        catch e
            istrouble(e) || rethrow()
            complain(C, "cannot open directory '$dir': $(failuretext(e))")
            status = max(status, named ? 2 : 1)
            return
        end
        all_ = lastgiven(opts, "aAf") ∈ ('a', 'f')
        all_ && append!(names, [".", ".."])
        all_ || has(opts, 'A') || filter!(n -> !startswith(n, '.') && !any(g -> globmatches(g, n), get(opts, '\1', String[])), names)
        has(opts, 'B') && filter!(n -> !endswith(n, '~'), names)
        filter!(n -> !any(g -> globmatches(g, n), get(opts, 'I', String[])), names)
        items = Tuple{String,Any}[]
        for n ∈ names
            s = info(within(dir, n))
            if !ispath(s)
                complain(C, "cannot access '$(within(dir, n))': $(absence(fullpath(C, within(dir, n))))")
                status = max(status, 1)
                s = lstat(fullpath(C, within(dir, n)))
            end
            push!(items, (n, s))
        end
        arrange!(items)
        (length(args) > 1 || has(opts, 'R')) && putline(C, opening ? "" : "\n", dir, ":")
        opening = false
        if long || has(opts, 's')
            total = sum(x -> Int(x[2].blocks), items; init = 0)
            putline(C, "total ", has(opts, 'h') ? humansize(512 * total) : string(cld(total, 2)))
        end
        show(items, dir)
        has(opts, 'R') && for (n, s) ∈ items
            n ∉ (".", "..") && isdir(s) && list(within(dir, n), false)
        end
    end
    foreach(d -> list(d[1], true), arrange!(dirs))
    status
end

"Names in as many columns as fit in `wide`, down the columns or across; between them tabs where possible."
function columns_(C::Invocation, texts::Vector{String}, wide::Int, tab::Int, down::Bool)
    n = length(texts)
    widths = textwidth.(texts)
    wide == 0 && (wide = typemax(Int) ÷ 2)
    most = clamp(cld(wide, 3), 1, n)
    place(k, c) = down ? (k - 1) ÷ cld(n, c) + 1 : (k - 1) % c + 1
    count_, cols = 1, [maximum(widths)]
    for c ∈ most:-1:2
        w = fill(3, c)
        for k ∈ 1:n
            j = place(k, c)
            w[j] = max(w[j], widths[k] + (j == c ? 0 : 2))
        end
        sum(w) < wide && (count_ = c; cols = w; break)
    end
    rows = cld(n, count_)
    for r ∈ 1:rows
        at = from = 0
        for c ∈ 1:count_
            k = down ? (c - 1) * rows + r : (r - 1) * count_ + c
            k > n && break
            while from < at                     # from the end of the last name to this column
                if tab > 0 && at ÷ tab > (from + 1) ÷ tab
                    put(C, "\t")
                    from += tab - from % tab
                else
                    put(C, " ")
                    from += 1
                end
            end
            put(C, texts[k])
            from = at + widths[k]
            at += cols[c]
        end
        put(C, "\n")
    end
end

function modetext(s)
    m = filemode(s)
    text = collect(rwx(m))
    for (bit, k, c) ∈ ((0o4000, 3, 's'), (0o2000, 6, 's'), (0o1000, 9, 't'))
        m & bit ≠ 0 && (text[k] = text[k] == 'x' ? c : uppercase(c))
    end
    letter = kindletter(s)
    return string(letter == 'f' ? '-' : letter, text...)
end
