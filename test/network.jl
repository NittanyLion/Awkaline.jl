# Two awk programs that talk to each other through `/inet`.

using Awkaline: Sockets

"A port that is free at the moment."
function freeport()
    port, server = Sockets.listenany(Sockets.localhost, 21000)
    close(server)
    return Int(port)
end

server = raw"""
BEGIN {
    address = "/inet4/tcp/" port "/0/0"
    while ((address |& getline line) > 0) {
        print toupper(line) |& address
        if (line == "bye") break
    }
    close(address)
    print "served", NR
}"""
client = raw"""
BEGIN {
    PROCINFO["NONFATAL"]
    address = "/inet4/tcp/0/127.0.0.1/" port
    for (;;) {
        ERRNO = ""
        print "hello" |& address
        if (ERRNO == "" || ++n > 50) break
        close(address)
        system("sleep 0.1")
    }
    address |& getline answer
    print answer
    print "bye" |& address
    address |& getline answer
    print answer
    close(address)
}"""

port = freeport()
served = Base.@async awk(String, "-v", "port=$port", server)
@test awk(String, "-v", "port=$port", client) == "HELLO\nBYE\n"
@test fetch(served) == "served 0\n"
@test awk(String, "-v", "port=$(freeport())", raw"BEGIN { PROCINFO[\"NONFATAL\"]; print \"x\" |& (\"/inet4/tcp/0/127.0.0.1/\" port); print ERRNO }"; stderr = IOBuffer()) ==
      "Connection refused\n"
