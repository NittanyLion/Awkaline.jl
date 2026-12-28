# The syntax tree of an awk program, and the options that affect how it is read.

Base.@kwdef mutable struct Options
    traditional::Bool = false
    posix::Bool = false
    bytemode::Bool = false
    csv::Bool = false
    nondecimal::Bool = false
    bignum::Bool = false
    intervals::Bool = true
    sandbox::Bool = false
    uselocale::Bool = false
    lint::Bool = false
    lintinvalid::Bool = false       # only what is invalid, not what is merely unusual
    lintfatal::Bool = false
    lintext::Bool = false           # warn about extensions; set by `--lint` only
    lintold::Bool = false
    noassign::Bool = false          # option `-E`: no `var=value` arguments
    pretty::Bool = false            # list the program, but do not run it
    profile::Bool = false           # list the program after it has run, with counts
    listings::Vector{String} = String[]     # files for that; the last one is used
    optimize::Bool = true           # off with `-s`; then fewer constants are known in time
    dumpvars::Union{Nothing,String} = nothing
    genpot::Bool = false
    crlf::Int = 0                   # what `AWKALINE_CRLF` asks, see `crlfmode`
    stdcrlf::Int = 0                # what `BINMODE` left of that when the program began, for standard input and output
end

"A piece of program text: a file, or a command-line argument when `name` is empty."
struct SourceText
    name::String
    text::String
end

"A comment in the program, kept for a listing."
mutable struct Note
    text::String                    # with the `#` and the newline that ends it
    own::Bool                       # on lines of its own, not behind something else
    next::Union{Nothing,Note}       # the comment on the lines below
end

mutable struct Ast
    kind::Symbol
    kids::Vector{Ast}
    text::String
    n::Int
    line::Int
    src::Int
    note::Union{Nothing,Note}       # a comment that belongs to it
    Ast(kind, kids, text, n, line, src, note = nothing) = new(kind, kids, text, n, line, src, note)
end
const NOKIDS = Ast[]

"What comes before a rule or function: comments, and changes of the namespace with theirs."
struct Heading
    notes::Vector{Note}
    spaces::Vector{Tuple{String,Union{Nothing,Note}}}
end

struct FuncDef
    name::String
    params::Vector{String}
    body::Ast
    line::Int
    src::Int
    head::Heading
end

struct Rule
    kind::Symbol                    # :main, :begin, :end, :beginfile, :endfile
    patterns::Vector{Ast}           # none, one, or two for a range
    body::Union{Nothing,Ast}
    line::Int
    src::Int
    head::Heading
end

"Things that matter for a listing of the program only."
Base.@kwdef mutable struct Remarks
    keep::Bool = false                          # whether comments are kept
    first::Union{Nothing,Note} = nothing        # the comment at the start of the program
    waiting::Union{Nothing,Note} = nothing      # the last comment outside a rule; the next rule gets it
    spaces::Vector{Tuple{String,Union{Nothing,Note}}} = []      # changes of the namespace since the last rule
    changes::Bool = false                       # the program changes the namespace
    includes::Vector{Tuple{String,Union{Nothing,Note}}} = []    # files, in the order in which they are read
    loads::Dict{String,Note} = Dict{String,Note}()              # comments with `@load`
end

mutable struct Program
    sources::Vector{SourceText}
    rules::Vector{Rule}
    funcs::Dict{String,FuncDef}
    funcorder::Vector{String}
    globals::Vector{String}         # names of variables in order of appearance
    loads::Vector{String}           # libraries asked for with `@load` or `-l`
    strings::Vector{Tuple{String,Int,String,Union{Nothing,String}}}     # to be translated, for option `-g`
    remarks::Remarks
end
Program() = Program(SourceText[], Rule[], Dict{String,FuncDef}(), String[], String[], String[], [], Remarks())

"The program cannot be run; the messages have been printed."
struct AwkSyntaxError <: Exception
    status::Int
end

# least and greatest number of arguments of the built-in functions
const BUILTINS = Dict{String,Tuple{Int,Int}}(
    "asort" => (1, 3), "asorti" => (1, 3), "atan2" => (2, 2), "bindtextdomain" => (1, 2),
    "close" => (1, 2), "compl" => (1, 1), "cos" => (1, 1), "dcgettext" => (1, 3), "dcngettext" => (1, 5),
    "exp" => (1, 1), "fflush" => (0, 1), "gensub" => (3, 4), "gsub" => (2, 3), "index" => (2, 2),
    "int" => (1, 1), "isarray" => (1, 1), "length" => (0, 1), "log" => (1, 1), "lshift" => (2, 2),
    "match" => (2, 3), "mkbool" => (1, 1), "mktime" => (1, 2), "patsplit" => (2, 4), "rand" => (0, 0),
    "rshift" => (2, 2), "sin" => (1, 1), "split" => (2, 4), "sqrt" => (1, 1), "srand" => (0, 1),
    "strftime" => (0, 3), "strtonum" => (1, 1), "sub" => (2, 3), "substr" => (2, 3), "system" => (1, 1),
    "systime" => (0, 0), "tolower" => (1, 1), "toupper" => (1, 1), "typeof" => (1, 2),
    "and" => (0, typemax(Int)), "or" => (0, typemax(Int)), "xor" => (0, typemax(Int)), "sprintf" => (0, typemax(Int)))

# built-in functions and words that other awks do not have
const EXTENSIONS = Set(["asort", "asorti", "bindtextdomain", "BEGINFILE", "ENDFILE", "case", "compl", "dcgettext",
    "dcngettext", "default", "gensub", "isarray", "lshift", "mkbool", "mktime", "or", "patsplit", "rshift",
    "strftime", "strtonum", "switch", "systime", "typeof", "xor", "and"])

const DIRECTIVES = Set(["include", "load", "namespace"])

# words that came with the awk of 1985
const NEWWORDS = Set(["atan2", "close", "cos", "delete", "do", "func", "function", "getline", "gsub", "match", "rand",
    "return", "sin", "srand", "sub", "system", "tolower", "toupper"])

const KEYWORDS = Set(["BEGIN", "BEGINFILE", "END", "ENDFILE", "break", "case", "continue", "default", "delete", "do",
    "else", "exit", "for", "func", "function", "getline", "if", "in", "next", "nextfile", "print", "printf",
    "return", "switch", "while"])

# variables that belong to awk and keep their names in every namespace
const SPECIALNAMES = ["ARGC", "ARGIND", "ARGV", "BINMODE", "CONVFMT", "ENVIRON", "ERRNO", "FIELDWIDTHS", "FILENAME",
    "FNR", "FPAT", "FS", "FUNCTAB", "IGNORECASE", "LINT", "NF", "NR", "OFMT", "OFS", "ORS", "PREC", "PROCINFO",
    "RLENGTH", "ROUNDMODE", "RS", "RSTART", "RT", "SUBSEP", "SYMTAB", "TEXTDOMAIN"]
const SPECIALSET = Set(SPECIALNAMES)
