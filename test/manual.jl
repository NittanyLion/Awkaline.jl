# The examples of the manual. The sample files are the blocks `text file=...`. The blocks `julia` are run
# one after the other in a folder with these files, and what one prints, output and errors together, has
# to be the block `text` that comes right after it, or nothing.

"The blocks of code of a text in Markdown: what is said at their top, and their lines."
codeblocks(text::String) = [(String(m[1]), String(m[2]), m.offset + ncodeunits(m.match)) for m ∈ eachmatch(r"^```([^\n]*)\n(.*?)^```$"ms, text)]

"Run a block of the manual; returns what it prints."
function printed(where::Module, code::String)
    path, io = mktemp()
    try
        redirect_stdout(io) do
            redirect_stderr(io) do
                include_string(where, code, "manual")
                flush(stdout)
                flush(stderr)
            end
        end
    finally
        close(io)
    end
    return read(path, String)
end

"What each example of the manual prints: its code, the output that the manual shows, and the real one."
function examples(text::String)
    out = Tuple{String,String,String}[]
    blocks = codeblocks(text)
    folder = Module(:Manual)
    mktempdir() do dir
        cd(dir) do
            withenv("LC_ALL" => "en_US.UTF-8", "TZ" => nothing, "AWKPATH" => nothing, "POSIXLY_CORRECT" => nothing) do
                for (k, (kind, code, stop)) ∈ enumerate(blocks)
                    file = match(r"^text file=(\S+)$", kind)
                    file ≡ nothing || write(file[1], code)
                    kind == "julia" || continue
                    shown = k < length(blocks) && blocks[k+1][1] == "text" && isempty(strip(text[stop:prevind(text, first(findnext("```text", text, stop)))])) ?
                            blocks[k+1][2] : ""
                    push!(out, (code, shown, printed(folder, code)))
                end
            end
        end
    end
    return out
end

"Whether an example names a zone such as `America/New_York` where the system has no files that describe them, as on Windows."
nozones(code::String) = !isdir("/usr/share/zoneinfo") && occursin(r"\"TZ\"\]\s*=\s*\"[A-Z][A-Za-z_]*/", code)

@testset "manual" begin
    for (code, shown, real) ∈ examples(read(joinpath(@__DIR__, "..", "docs", "manual.md"), String))
        nozones(code) && continue
        real == shown || println("In the manual:\n", code, "prints\n", real, "instead of\n", shown)
        @test real == shown
    end
end
