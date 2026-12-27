# `@awk` with a command line as one types it in a shell.

"What some code prints."
function printed(f)
    mktemp() do path, io
        redirect_stdout(f, io)
        flush(io)
        return read(path, String)
    end
end

include("lines.jl")
include("toollines.jl")

# a second file with `@awk` where Julia can read the line by itself
@test printed(() -> @eval @awk raw"'BEGIN { print 1 }'") == "1\n"
@test printed(() -> @eval @awk `'BEGIN { print 2 }'`) == "2\n"
@test printed(() -> @eval @awk("BEGIN { print ARGV[1] }", "a b")) == "a b\n"
@test_throws UndefVarError @eval @awk raw"'BEGIN { }' $nosuchvariable"
@test_throws "unexpected" @eval @awk raw"'BEGIN { }' | | sort"

# the same for the other commands
@test printed(() -> @eval @sed raw"'s/a/b/' <<< banana") == "bbnana\n"
@test printed(() -> @eval @grep `-c an <<< banana`) == "1\n"
@test printed(() -> @eval Awkaline.@tr raw"a-z A-Z <<< abc") == "ABC\n"
@test printed(() -> @eval Awkaline.@seq("2", "3")) == "2\n3\n"
@test printed(() -> @eval @sed("-n", "\$=", [joinpath(DATA, "f1"), joinpath(DATA, "f2")])) == "9\n"
@test_throws UndefVarError @eval @grep raw"-c x $nosuchvariable"
@test_throws "@sed: " @eval @sed raw"'p' | | sort"
