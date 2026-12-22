# Connections over a network: files with names such as `/inet/tcp/0/localhost/http`.

import Sockets
using Sockets: IPAddr, IPv4, IPv6, InetAddr, TCPSocket, UDPSocket

"A connection, of which the two directions are closed apart from each other."
mutable struct Connection <: IO
    const socket::Union{TCPSocket,UDPSocket}
    const peer::Union{Nothing,InetAddr}     # where datagrams go and come from
    datagram::Vector{UInt8}                 # what came last and has not been read
    reading::Bool
    writing::Bool
end

function Base.eof(C::Connection)
    C.reading || return true
    C.socket isa TCPSocket && return eof(C.socket)
    isempty(C.datagram) || return false
    while true
        from, data = Sockets.recvfrom(C.socket)
        from == C.peer || continue
        C.datagram = data
        return isempty(data)
    end
end
function Base.readavailable(C::Connection)
    C.socket isa TCPSocket && return readavailable(C.socket)
    eof(C)
    data = C.datagram
    C.datagram = UInt8[]
    return data
end
function Base.unsafe_write(C::Connection, p::Ptr{UInt8}, n::UInt)
    C.socket isa TCPSocket && return unsafe_write(C.socket, p, n)
    data = Vector{UInt8}(undef, n)
    GC.@preserve data unsafe_copyto!(pointer(data), p, n)
    Sockets.send(C.socket, C.peer.host, C.peer.port, data)
    return Int(n)
end
Base.write(C::Connection, b::UInt8) = write(C, UInt8[b])
Base.flush(::Connection) = nothing
Base.isopen(C::Connection) = C.reading || C.writing

function closewrite!(C::Connection)
    C.writing = false
    C.reading || return close(C.socket)
    C.socket isa TCPSocket && closewrite(C.socket)
    return
end
function closeread!(C::Connection)
    C.reading = false
    C.writing || close(C.socket)
    return
end
Base.close(C::Connection) = (C.reading = C.writing = false; close(C.socket))

const BADSERVICE = "Servname not supported for ai_socktype"

"The number of a port that is given by that number or by the name of a service, or `nothing`."
function portnumber(text::String, protocol::String)
    all(isdigit, text) && return Int(mod(parse(BigInt, text), 65536))
    file = Sys.iswindows() ? joinpath(get(ENV, "SystemRoot", "C:\\Windows"), "System32", "drivers", "etc", "services") :
           "/etc/services"
    isfile(file) || return nothing
    for line ∈ eachline(file)
        words = split(first(split(line, '#'; limit = 2)))
        length(words) ≥ 2 && endswith(words[2], "/" * protocol) || continue
        (words[1] == text || text ∈ view(words, 3:length(words))) && return parse(Int, first(split(words[2], '/')))
    end
    return nothing
end

"The addresses of a computer, or a text that says why there are none."
function addresses(host::String, kinds)
    found = try
        Sockets.getalladdrinfo(host)
    catch e
        e isa Sockets.DNSError || rethrow()
        return e.code == Base.UV_EAI_AGAIN ? "Temporary failure in name resolution" :
               e.code == Base.UV_EAI_NODATA ? "No address associated with hostname" :
               e.code == Base.UV_EAI_FAIL ? "Non-recoverable failure in name resolution" : "Name or service not known"
    end
    filter!(a -> any(T -> a isa T, kinds), found)
    return isempty(found) ? "Address family for hostname not supported" : found
end

"""
The connection for a file with the name `/inet/PROTOCOL/PORT/HOST/PORT`, where the first
port is the one of this computer. Returns the number of the error if it can not be made,
and `nothing` for any other name. A program that uses 0 for the host waits until another
one connects to it.
"""
function connection(I::Interp, name::String, reads::Bool, writes::Bool)
    startswith(name, "/inet") && !I.opts.traditional || return nothing
    m = match(r"\A/inet([46]?)/(tcp|udp)/([^/]+)/([^/]+)/([^/]+)\z", name)
    m ≡ nothing && return nothing
    family, protocol, localport, host, remoteport = String.(m.captures)
    kinds = family == "4" ? (IPv4,) : family == "6" ? (IPv6,) : (IPv4, IPv6)
    port = portnumber(localport, protocol)
    if port ≡ nothing
        warn(I, "local port $localport invalid in `/inet': $BADSERVICE")
        return Int(Libc.ENOENT)
    end
    far = portnumber(remoteport, protocol)
    hosts = far ≡ nothing ? BADSERVICE : host == "0" ? IPAddr[T(0) for T ∈ kinds] : addresses(host, kinds)
    if hosts isa String
        warn(I, "remote host and port information ($host, $remoteport) invalid: $hosts")
        return Int(startswith(hosts, r"Serv|Addr") ? Libc.ENOENT : Libc.EINVAL)
    end
    setting(name, default) = something(tryparse(Int, get(I.world.env, name, "")), default)
    tries = isnonfatal(I, name) ? 1 : max(1, setting("GAWK_SOCK_RETRIES", 20))
    pause = max(0, setting("GAWK_MSEC_SLEEP", 1)) / 1000
    errnum = 0
    while true
        for T ∈ kinds, there ∈ hosts
            if there isa T
                C = connect(protocol == "udp", T(0), port, there, far, host == "0", reads, writes)
                C isa Connection && return C
                errnum = C
            else
                errnum = Int(T ≡ IPv4 ? Libc.EINVAL : Libc.EAFNOSUPPORT)
            end
        end
        (tries -= 1) > 0 || return errnum
        sleep(pause)
    end
end

"Make a connection from `here` to `there`, or wait for one; returns the number of the error if it fails."
function connect(udp::Bool, here::IPAddr, port::Int, there::IPAddr, far::Int, serve::Bool, reads::Bool, writes::Bool)
    socket = udp ? UDPSocket() : serve ? Sockets.TCPServer() : TCPSocket()
    try
        port == 0 && !serve && !udp || Sockets.bind(socket, here, port) || return Int(Libc.EADDRINUSE)
        if udp
            from, data = serve ? Sockets.recvfrom(socket) : (InetAddr(there, far), UInt8[])
            C = Connection(socket, from, data, reads, writes)
        elseif serve
            Sockets.listen(socket; backlog = 1)
            C = Connection(Sockets.accept(socket), nothing, UInt8[], reads, writes)
            close(socket)
        else
            C = Connection(Sockets.connect(socket, there, far), nothing, UInt8[], reads, writes)
        end
        return C
    catch e
        close(socket)
        e isa Base.IOError || rethrow()
        return errornumber(e)
    end
end
