# The generator behind `rand`: additive feedback with a state of 63 words, followed by
# the shuffling of Bays and Durham ( ACM TOMS 2, 1976, 59–64 ), so that programs give
# the same numbers as with other implementations of the language.

const RANDSTATE = 63
const SHUFFLE = 512

mutable struct Random
    const state::Vector{UInt32}
    front::Int
    rear::Int
    const deck::Vector{Int64}
    filled::Bool
    last::Int64
end
Random(seed::Integer) = seed!(Random(zeros(UInt32, RANDSTATE), 1, 0, zeros(Int64, SHUFFLE), false, 0), seed)

"The multiplicative generator of Park and Miller, which spreads the seed over the state."
function minimalstandard(x::Int32)
    x == 0 && (x = Int32(123459876))
    hi, lo = divrem(x, Int32(127773))
    x = Int32(16807) * lo - Int32(2836) * hi
    return x < 0 ? x + 0x7fffffff % Int32 : x
end

function seed!(R::Random, seed::Integer)
    R.filled = false
    R.state[1] = seed % UInt32
    for i ∈ 2:RANDSTATE
        R.state[i] = minimalstandard(R.state[i-1] % Int32) % UInt32
    end
    R.front = 1
    R.rear = 0
    for _ ∈ 1:10*RANDSTATE
        next!(R)
    end
    return R
end

function feedback!(R::Random)
    x = @inbounds R.state[R.front+1] += R.state[R.rear+1]
    R.front = R.front + 1 == RANDSTATE ? 0 : R.front + 1
    R.rear = R.rear + 1 == RANDSTATE ? 0 : R.rear + 1
    return Int64(x >> 1)
end

"The next integer between 0 and 2³¹−1."
function next!(R::Random)
    if !R.filled
        for k ∈ 1:SHUFFLE
            R.deck[k] = feedback!(R)
        end
        R.last = feedback!(R)
        R.filled = true
    end
    r = feedback!(R)
    k = R.last & (SHUFFLE - 1) + 1
    R.last = R.deck[k]
    R.deck[k] = r
    return R.last
end

"A number from 0 up to but not including 1, made of two integers."
function uniform!(R::Random)
    while true
        a = next!(R)
        b = next!(R)
        x = 0.5 + (a / 2147483648.0 + b) / 2147483648.0
        x -= 0.5
        x == 1.0 || return x
    end
end
