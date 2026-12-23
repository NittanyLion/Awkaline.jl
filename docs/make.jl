using Documenter

# The manual is docs/manual.md: the readme links to it, and the tests run its examples. The site shows a
# copy of it, docs/src/index.md, which is made here and is not kept in the repository.

"The headings of a text in Markdown, without those inside blocks of code."
function headings(text::AbstractString)
    out, code = String[], false
    for line ∈ eachline(IOBuffer(text))
        startswith(line, "```") && (code = !code)
        m = code ? nothing : match(r"^#{1,6} +(.*?) *$", line)
        m ≡ nothing || push!(out, replace(m[1], '`' => ""))
    end
    return out
end

"The name that GitHub gives to the place of a heading."
github(heading::AbstractString) = replace(replace(lowercase(heading), r"[^\p{L}\p{N} _-]" => ""), ' ' => '-')

"The manual as a page for Documenter."
function page(text::AbstractString)
    # a link to a heading is written the way GitHub names it; Documenter has names of its own
    names = Dict{String,String}()
    for heading ∈ headings(text)
        haskey(names, github(heading)) && error("two headings of the manual are called ", heading)
        names[github(heading)] = Documenter.slugify(heading)
    end
    text = replace(text, r"\]\(#([^)\s]+)\)" => function (link)
        name = link[4:end-1]
        haskey(names, name) || error("the manual links to #", name, ", and no heading has that name")
        return "](#" * names[name] * ")"
    end)
    # `text file=name` at the top of a block tells the tests to write that file; for the site it is text
    return replace(text, r"^```text file=\S+$"m => "```text")
end

const here = @__DIR__
mkpath(joinpath(here, "src"))
write(joinpath(here, "src", "index.md"), page(read(joinpath(here, "manual.md"), String)))

makedocs(;
    authors = "Joris Pinkse <pinkse@gmail.com>",
    sitename = "Awkaline.jl",
    format = Documenter.HTML(;
        canonical = "https://NittanyLion.github.io/Awkaline.jl",
        edit_link = nothing,
        size_threshold = 1_000_000,
    ),
    pages = ["Manual" => "index.md"],
)

deploydocs(;
    repo = "github.com/NittanyLion/Awkaline.jl",
    devbranch = "main",
)
