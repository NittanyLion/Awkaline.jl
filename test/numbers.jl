# Numbers as text and text as numbers.

value(program, args...) = chomp(awk(String, "BEGIN { $program }", args...))

for x ∈ (0.1, 1 / 3, 2.0^-1074, floatmax(), 123456.789, 1e22, 1e23, 5e-324, 9007199254740993.0)
    @test parse(Float64, value("printf \"%.17g\", $x")) == x
    @test parse(Float64, value("printf \"%.30e\", $x")) == x
end
@test value("print 1e6, 1000000, 1234567.5, 0.000001, 100000 * 100000, 2^53 + 1, 1e18, 1e19") == "1000000 1000000 1.23457e+06 1e-06 10000000000 9007199254740992 1000000000000000000 10000000000000000000"
@test value("printf \"%.0f %.0f %.0f %.1f\", 0.5, 1.5, 2.5, 0.25") == "0 2 2 0.2"             # to even
@test value("printf \"%.50f\", 0.1") == "0.10000000000000000555111512312578270211815834045410"
@test value("printf \"%d\", 2^70") == "1180591620717411303424"
@test value("printf \"%5.3d|%-8.3x|%+.3o\", 7, 255, 8") == "  007|0ff     |010"
@test value("print ARGV[1] + 0, ARGV[2] + 0, ARGV[3] + 0, ARGV[4] + 0", " 12abc", ".5e1x", "+-3", "0x11") == "12 5 0 0"
@test value("print strtonum(ARGV[1]), strtonum(ARGV[2]), strtonum(ARGV[3])", "0x11", "011", "11") == "17 9 11"
