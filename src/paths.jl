# What is at a path.
#
# The functions of `Base` throw when a folder on the way may not be searched, or when links go around in
# circles. Here there is nothing at such a path, as for a shell, and `absence` tells why.

function stat(path::AbstractString)
    try
        return Base.stat(path)
    catch e
        e isa Base.IOError || rethrow()
        return Base.stat("")
    end
end
stat(x) = Base.stat(x)

function lstat(path::AbstractString)
    try
        return Base.lstat(path)
    catch e
        e isa Base.IOError || rethrow()
        return Base.lstat("")
    end
end

for name ∈ (:ispath, :isfile, :isdir)
    @eval $name(path::AbstractString) = Base.$name(stat(path))
    @eval $name(x) = Base.$name(x)
end
islink(path::AbstractString) = Base.islink(lstat(path))
islink(x) = Base.islink(x)

"Why there is nothing at `path`, as the system says it."
function absence(path::AbstractString)
    try
        Base.stat(path)
    catch e
        e isa Base.IOError || rethrow()
        return Libc.strerror(-Int(e.code))
    end
    above = dirname(rstrip(path, '/'))
    while !isempty(above) && !ispath(above) && dirname(above) ≠ above
        above = dirname(above)
    end
    return Libc.strerror(!isempty(above) && ispath(above) && !isdir(above) ? Libc.ENOTDIR : Libc.ENOENT)
end
