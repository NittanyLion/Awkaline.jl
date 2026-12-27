"""
Awk in Julia: the macro [`@awk`](@ref) and the function [`awk`](@ref). [`@sed`](@ref) and
[`@grep`](@ref) with the functions [`sed`](@ref) and [`grep`](@ref) do the same for sed and
grep, and so does `Awkaline.@diff` and the like for the other commands of its small shell.

    using Awkaline
    Awkaline.install()
    @awk '{ print \$1 }' file

!!! warning "Call `Awkaline.install()` first"
    A command line as one types it in a shell, such as `@awk '{ print \$1 }' file`, is not
    Julia syntax. Loading the package does not change how Julia reads code, so such a line is
    a `ParseError` until [`Awkaline.install`](@ref) has been called, or unless the environment
    variable `AWKALINE_SYNTAX` was `1` when the package was loaded.

`@awk raw"'{ print \$1 }' file"`, ``@awk `'{ print \$1 }' file` `` and the function `awk` are
plain Julia and need neither.
"""
module Awkaline

include("paths.jl")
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
include("files.jl")
include("compare.jl")
include("searching.jl")
include("systemcommands.jl")
include("shellcommands.jl")
include("extensions.jl")
include("listing.jl")
include("pretty.jl")
include("hooks.jl")
include("macro.jl")
include("precompile.jl")

export @awk, awk, @sed, sed, @grep, grep

# Loading the package leaves Julia's parser alone, unless the environment asks for it.
function __init__()
    syntaxasked() && installhooks(true)
    return
end

end
