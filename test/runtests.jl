using BluseRawWatch
using Logging
using Test

@testset "BluseRawWatch.jl" begin
    @testset "stage_recipe" begin
        src = mktempdir()
        name = "MeerKAT-array_1-20220720T183706Z.bfr5"
        srcfile = joinpath(src, name)
        write(srcfile, "recipe-data-1")

        # Staging into a nonexistent destdir creates it:
        destdir = joinpath(src, "nonexistent", "stage")
        staged = stage_recipe(srcfile; destdir=destdir, keep=2)
        @test staged == joinpath(destdir, name)
        @test isfile(staged)
        @test read(staged, String) == "recipe-data-1"
        # No temp files left behind:
        @test filter(f -> occursin(".tmp.", f), readdir(destdir)) == String[]

        # Staging a missing file errors:
        @test_throws ErrorException stage_recipe(
            joinpath(src, "nosuchfile.bfr5"); destdir=destdir, keep=2)
        # ...and the failed temp file was cleaned up:
        @test filter(f -> occursin(".tmp.", f), readdir(destdir)) == String[]
    end

    @testset "prune_staged" begin
        src = mktempdir()
        destdir = mktempdir()
        # Stage 5 recipes with sleeps between so their mtimes are strictly
        # increasing (recipe-5 newest); keep=2 must retain 4 and 5:
        for i in 1:5
            p = joinpath(src, "recipe-$i.bfr5")
            write(p, "data-$i")
            stage_recipe(p; destdir=destdir, keep=100)
            sleep(0.05)
        end
        staged = filter(f -> endswith(f, ".bfr5"),
                        joinpath.(destdir, readdir(destdir)))
        @test length(staged) == 5
        # Files were staged sequentially, so recipe-5 has the newest mtime
        # and recipe-1 the oldest; keep=2 must retain recipe-4 and recipe-5.
        # Also plant a leftover temp file from an interrupted copy:
        tmp = joinpath(destdir, "recipe-3.bfr5.tmp.12345")
        write(tmp, "partial")
        BluseRawWatch.prune_staged(destdir; keep=2)
        remaining = sort(readdir(destdir))
        @test remaining == ["recipe-4.bfr5", "recipe-5.bfr5"]
        # Newest two survive, older ones and the temp file are gone:
        @test read(joinpath(destdir, "recipe-5.bfr5"), String) == "data-5"
        @test read(joinpath(destdir, "recipe-4.bfr5"), String) == "data-4"
    end

    @testset "stage_target" begin
        path = "/home/obs/bfr5/MeerKAT-array_1-20220720T183706Z.bfr5"
        # No host list -> stage everywhere:
        @test stage_target(path, "blpn127") == path
        # Host in the list -> stage:
        @test stage_target(path * " blpn64,blpn66", "blpn64") == path
        # Host not in the list -> skip:
        @test stage_target(path * " blpn64,blpn66", "blpn127") === nothing
        # Empty message -> nothing:
        @test stage_target("", "blpn64") === nothing
    end

    @testset "BFR5_CHANNEL" begin
        # Must match BFR5_CHANNEL in BluseBeamformerRecipes:
        @test BFR5_CHANNEL == "bfr5_generated"
    end

    @testset "bfr5_callback error handling" begin
        # A message pointing at a nonexistent file must NOT throw out of the
        # callback (a failed staging degrades to the analyzer's NFS fallback
        # and must never take down the subscription loop), and must log a
        # proper Warn (no raw showerror/backtrace dump to stderr):
        logger = Test.TestLogger(min_level=Logging.Info)
        with_logger(logger) do
            @test BluseRawWatch.bfr5_callback(
                joinpath(mktempdir(), "nosuch.bfr5")) === nothing
        end
        warns = [r for r in logger.logs if r.level == Logging.Warn]
        @test length(warns) == 1
        @test occursin("recipe staging failed", warns[1].message)
    end
end
