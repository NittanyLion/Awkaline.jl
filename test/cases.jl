# Programs with the output that they have to give; see the files in the folder `cases`.

struct Case
    program::String
    args::Vector{String}
    files::Vector{String}
    input::String
    output::String
    status::Int
    machine::String             # `linux` or `unix` for a case that tells about the machine: it is run only there
end

"The words of a line, some of which are between single quotes."
function words(line::AbstractString)
    out = String[]
    for m ∈ eachmatch(r"(?:'(?:[^']|'\\'')*'|[^ '])+", line)
        push!(out, startswith(m.match, "'") ? replace(m.match[2:prevind(m.match, end)], "'\\''" => "'") : m.match)
    end
    return out
end

function readcases(path::String)
    out = Case[]
    for chunk ∈ split(read(path, String), r"^%% program\n"m)[2:end]
        parts = split(chomp(chunk), r"^%% "m)
        case = Dict{String,String}("program" => chomp(parts[1]))
        for p ∈ parts[2:end]
            name, rest = match(r"^(\w+)(.*)"s, p)
            case[name] = startswith(rest, " \"") ? unescape_string(chomp(rest)[3:end-1]) :
                         startswith(rest, "\n") ? rest[2:end] : chomp(rest)[2:end]
        end
        value(name) = get(case, name, "")
        push!(out, Case(value("program"), words(value("args")), words(value("files")), value("input"), value("output"),
                        parse(Int, get(case, "status", "0")), value("where")))
    end
    return out
end

const DATA = joinpath(@__DIR__, "data")
const ENVIRONMENT = Dict("LC_ALL" => "en_US.UTF-8", "HOME" => "/home/user", "PATH" => "/usr/bin:/bin", "TZ" => "UTC0")

"Run a function with a folder that has the files of the folder `data`."
withdata(f) = mktempdir() do dir
    now = floor(time())
    for name ∈ readdir(DATA)
        write(joinpath(dir, name), read(joinpath(DATA, name)))
        Awkaline.settimes(joinpath(dir, name), now, now)        # the same age for all, whatever the clock of the file system
    end
    f(dir)
end

function outcome(c::Case)
    withdata() do dir
        out = IOBuffer()
        status = Awkaline.awkmain([c.args; c.program; c.files], Awkaline.World(IOBuffer(c.input), out, out, dir, copy(ENVIRONMENT)))
        return (replace(String(take!(out)), r"^(\t# gawk profile, created ).*$"m => s"\1DATE"), status)
    end
end

# links and permissions are not the same everywhere, and nothing is forbidden to root
possible(c::Case) = !(Sys.iswindows() && c.program == "{ system(\$0) }") && !(occursin("chmod 000", c.input) && Libc.getuid() == 0) &&
                    (c.machine == "linux" ? Sys.islinux() : c.machine == "unix" ? Sys.isunix() : isempty(c.machine) || error("where ", c.machine, "?"))

for file ∈ readdir(joinpath(@__DIR__, "cases"); join = true)
    @testset "$(first(splitext(basename(file))))" begin
        for c ∈ filter(possible, readcases(file))
            got = outcome(c)
            got == (c.output, c.status) || println("The program\n", c.program, "\nshould give\n", c.output, "and gives\n", got[1])
            @test got == (c.output, c.status)
        end
    end
end
