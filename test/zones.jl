# Files of the time zone database. The one here is made up, so that the test does not depend
# on the system: standard time XST is UTC+1, and on 1980-01-01 the zone goes to UTC+2 for good,
# with summer time by the rule at the end.

big(x, n) = UInt8[x >> 8k & 0xff for k ∈ n-1:-1:0]
"One of the two blocks: the times take `n` bytes each."
function block(n)
    names = [codeunits("XST"); 0x00; codeunits("XWT"); 0x00]
    return UInt8[codeunits("TZif2"); zeros(UInt8, 15); big.((0, 0, 0, 1, 2, length(names)), 4)...; big(315532800, n); 0x01;
                 big(3600, 4); 0x00; 0x00; big(7200, 4); 0x00; 0x04; names]
end

mktempdir() do dir
    write(joinpath(dir, "Made"), [block(4); block(8); codeunits("\nXWT-2XWS,M3.5.0,M10.5.0/3\n")])
    write(joinpath(dir, "Empty"), "TZif")
    env = Dict("TZDIR" => dir, "TZ" => "Made", "LC_ALL" => "C")
    show(times...) = awk(String, raw"BEGIN { for (i = 1; i < ARGC; i++) print strftime(\"%F %T %Z %z\", ARGV[i]) }", string.(times)...; env)
    @test show(0, 315532799, 315532800) == "1970-01-01 01:00:00 XST +0100\n1980-01-01 00:59:59 XST +0100\n1980-01-01 02:00:00 XWT +0200\n"
    @test show(1782000000, 1798000000) == "2026-06-21 03:00:00 XWS +0300\n2026-12-23 06:26:40 XWT +0200\n"
    seconds(text) = awk(String, raw"BEGIN { print mktime(ARGV[1]) }", text; env)
    @test seconds("1970 01 01 01 00 00") == "0\n"
    @test seconds("1980 01 01 01 30 00") ∈ ("315531000\n", "315534600\n", "315527400\n")   # skipped
    @test seconds("2026 06 21 03 00 00") == "1782000000\n"
    @test awk(String, raw"BEGIN { print strftime(\"%Z\", 0); ENVIRON[\"TZ\"] = \"Empty\"; print strftime(\"%H %Z\", 0); ENVIRON[\"TZ\"] = \"UTC0\"; print strftime(\"%Z\", 0) }"; env) ==
          "XST\n00 Empty\nUTC\n"
end
