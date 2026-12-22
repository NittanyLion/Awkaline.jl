module Awkaline

include("utf8.jl")
include("regex.jl")
include("numbers.jl")
include("values.jl")
include("arrays.jl")
include("syntax.jl")
include("lexer.jl")
include("parser.jl")
include("runtime.jl")
include("printf.jl")
include("fields.jl")
include("inet.jl")
include("io.jl")
include("compile.jl")
include("interp.jl")
include("special.jl")
include("sort.jl")
include("random.jl")
include("zones.jl")
include("times.jl")
include("gettext.jl")
include("builtins.jl")
include("bignum.jl")
include("lint.jl")
include("cli.jl")
include("shell.jl")
include("commands.jl")
include("extensions.jl")
include("listing.jl")
include("pretty.jl")
include("hooks.jl")
include("macro.jl")
include("precompile.jl")

export @awk, awk

function __init__()
    installparser()
    preparescript()
    return
end

end
