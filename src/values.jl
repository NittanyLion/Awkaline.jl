# Values: what an awk expression yields and what a variable holds.

const T_ABSENT = 0x00       # empty slot of an array
const T_UNINIT = 0x01       # scalar without a value: both "" and 0
const T_NUM = 0x02
const T_STR = 0x03
const T_INPUT = 0x04        # text from outside, a number if it looks like one
const T_STRNUM = 0x05       # such text that is known to look like a number
const T_INTKEY = 0x06       # string that is the index of an array element, as an integer
const T_REGEX = 0x07        # typed regular expression, `@/.../`
const T_BOOL = 0x08         # result of `mkbool`
const T_NEW = 0x09          # variable or element of which not even the type is known
const T_ARRAY = 0x0a
const T_REF = 0x0b          # parameter that stands for a variable or element of the caller
const T_BUF = 0x0c          # long string under construction, a `StringBuffer`

"A value of an awk program whose numbers have type `N` ( `Float64`, or `Big` under `-M` )."
struct Value{N}
    tag::UInt8
    num::N
    obj::Any
end

numzero(::Type{Float64}) = 0.0
const BIGZERO = big(0)
const BIGONE = big(1)
numzero(::Type{Big}) = BIGZERO::Big

mknum(::Type{Float64}, x::Integer) = Float64(x)
mknum(::Type{Float64}, x::Float64) = x
mknum(::Type{Big}, x::Bool) = (x ? BIGONE : BIGZERO)::Big
mknum(::Type{Big}, x::Integer) = big(x)::Big
mknum(::Type{Big}, x::BigFloat) = x::Big
mknum(::Type{Big}, x::Float64) = (isfinite(x) && trunc(x) == x ? BigInt(x) : BigFloat(x))::Big

@inline absent(::Type{N}) where {N} = Value{N}(T_ABSENT, numzero(N), "")
@inline uninit(::Type{N}) where {N} = Value{N}(T_UNINIT, numzero(N), "")
@inline untyped(::Type{N}) where {N} = Value{N}(T_NEW, numzero(N), "")
@inline number(::Type{N}, x::N) where {N} = Value{N}(T_NUM, x, "")
@inline number(::Type{Float64}, x::Int) = Value{Float64}(T_NUM, Float64(x), "")
@inline number(::Type{Big}, x::Int) = Value{Big}(T_NUM, big(x), "")
@inline number(::Type{Big}, x::Union{BigInt,BigFloat}) = Value{Big}(T_NUM, x, "")
@inline string_(::Type{N}, s::String) where {N} = Value{N}(T_STR, numzero(N), s)
@inline input(::Type{N}, s::String) where {N} = Value{N}(T_INPUT, numzero(N), s)
@inline intkey(::Type{N}, k::Int) where {N} = Value{N}(T_INTKEY, mknum(N, k), "")
@inline truth(::Type{Float64}, b::Bool) = Value{Float64}(T_NUM, Float64(b), "")
@inline truth(::Type{Big}, b::Bool) = Value{Big}(T_NUM, b ? BIGONE : BIGZERO, "")

"A string that grows in place, so that repeated `s = s x` takes linear time."
mutable struct StringBuffer
    data::Vector{UInt8}
end

"A variable, parameter or local of an awk program."
mutable struct Cell{N}
    val::Value{N}
    special::UInt8              # number of a built-in variable, or 0
    name::String
end
Cell{N}(name::String) where {N} = Cell{N}(untyped(N), 0x00, name)
