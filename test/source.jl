# The package may use nothing but Julia: it must not start a process, nor call into the C
# library to have one started. So look for what could do that in the code itself.

const FORBIDDEN = Set([:run, :pipeline, :Cmd, :setenv, :addenv, :spawn, :_spawn, :spawn_opts_inherit, :process_running,
                       :ccall, :cglobal, :llvmcall, :dlopen, :dlsym, :foreigncall, :systemerror_posix, :Process, :Base_process,
                       :open_nothrow, :uv_spawn, :popen, :execve, :posix_spawn, :shell_split, :shell_parse, :cmd_gen, :eachline_cmd])

"The names that some code calls, refers to as `Base.name`, or uses as a macro."
function used!(out::Vector{Symbol}, ex)
    ex isa Expr || return out
    if ex.head ≡ :call || ex.head ≡ :.
        f = ex.args[1]
        f isa Symbol && ex.head ≡ :call && push!(out, f)
        ex.head ≡ :. && length(ex.args) == 2 && ex.args[2] isa QuoteNode && ex.args[2].value isa Symbol && push!(out, ex.args[2].value)
    elseif ex.head ≡ :macrocall
        m = ex.args[1]
        m isa GlobalRef && (m = m.name)
        m isa Symbol && push!(out, Symbol(lstrip(string(m), '@')))
    elseif ex.head ∈ (:using, :import)
        for x ∈ ex.args
            x isa Expr && x.head ≡ :(:) && append!(out, Symbol[last(y.args) for y ∈ x.args if y isa Expr && y.head ≡ :.])
        end
    end
    for x ∈ ex.args
        used!(out, x)
    end
    return out
end

@test :run ∈ used!(Symbol[], :(run(x))) && :run ∈ used!(Symbol[], :(Base.run)) && :cmd ∈ used!(Symbol[], Meta.parse("f(`ls`)"))
@test :ccall ∈ used!(Symbol[], Meta.parse("@ccall getpid()::Cint")) && :ccall ∈ used!(Symbol[], :(ccall(:getpid, Cint, ())))

folder = joinpath(dirname(@__DIR__), "src")
for file ∈ readdir(folder)
    code = Meta.parseall(read(joinpath(folder, file), String); filename = file)
    names = used!(Symbol[], code)
    @test isempty(intersect(names, FORBIDDEN))
    @test :cmd ∉ names                      # a command between backticks
end

# nothing but Julia and its standard library
project = read(joinpath(dirname(@__DIR__), "Project.toml"), String)
deps = match(r"(?ms)^\[deps\]\n(.*?)(^\[|\z)", project)
@test deps ≡ nothing || all(l -> first(split(l, " ")) ∈ ("Dates", "Sockets"), split(strip(deps[1]), '\n'))
