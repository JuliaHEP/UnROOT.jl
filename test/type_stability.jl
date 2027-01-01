using Test
using UnROOT


@testset "Type stability" begin
    rootfile = UnROOT.samplefile("NanoAODv5_sample.root")
    t = LazyTree(rootfile, "Events", ["MET_pt"])[1:10]

    function f1()
        s = 0.0f0
        for evt in t
            s += evt.MET_pt
        end
        s
    end
    f2() = sum(t.MET_pt)

    @inferred f1()
    @inferred f2()

    close(rootfile)
end

@testset "Type stability: jagged branch" begin
    rootfile = UnROOT.samplefile("NanoAODv5_sample.root")
    t = LazyTree(rootfile, "Events", ["Muon_pt"])[1:10]

    function count_muons()
        n = 0
        for evt in t
            n += length(evt.Muon_pt)
        end
        n
    end

    @test (@inferred count_muons()) >= 0
end
