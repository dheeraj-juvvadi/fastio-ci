import CoreGraphics
import Testing
@testable import Fastio

struct DetailSplitSourceTests {
    @Test(arguments: ["2160p.REMUX.DV", "4K.BDREMUX.Dolby.Vision", "UHD.UHDREMUX.DoVi"])
    func remuxAndDolbyVisionCanAppearTogether(release: String) {
        let stream = file("Dune.Part.Two.2024.\(release).mkv")
        #expect(DetailFormatMark.marks(for: stream) == [.resolution("4K"), .remux, .dolbyVision])
    }

    @Test(arguments: [
        ("Dune.Part.Two.2024.IMAX.2160p.DV.mkv", DetailFormatMark.imax),
        ("Dune.Part.Two.2024.2160p.DV.IMAX-Enhanced.mkv", .imaxEnhanced),
        ("Dune.Part.Two.2024.2160p.DV.IMAXEnhanced.mkv", .imaxEnhanced),
        ("Dune.Part.Two.2160p.DV.IMAX.mkv", .imax)
    ])
    func imaxRequiresAnExplicitReleaseMarker(release: String, mark: DetailFormatMark) {
        #expect(DetailFormatMark.marks(for: file(release)) == [.resolution("4K"), .dolbyVision, mark])
    }

    @Test func imaxIsNotInferredFromProviderPlotOrRemux() {
        let stream = file("Dune.Part.Two.2024.2160p.REMUX.mkv", providerLabel: "IMAX collection",
                          description: "Filmed in IMAX. Also available in Dolby Vision.")
        #expect(DetailFormatMark.marks(for: stream) == [.resolution("4K"), .remux])
        #expect(DetailFormatMark.marks(for: file("Dune.Part.Two.2024.Non-IMAX.2160p.mkv")) == [.resolution("4K")])
        #expect(DetailFormatMark.marks(for: file("Dune.Part.Two.2024.IMAXED.2160p.mkv")) == [.resolution("4K")])
        #expect(DetailFormatMark.marks(for: file("IMAX.Space.Station.2002.1080p.mkv")) == [.resolution("1080p")])
        #expect(DetailFormatMark.marks(for: file("IMAX.Space.Station.1080p.mkv")) == [.resolution("1080p")])
    }

    @Test func selectedFileWinsOverBroaderLabels() {
        let stream = file("Dune.Part.Two.2024.1080p.WEB-DL.mkv", providerLabel: "4K Dolby Vision REMUX")
        #expect(DetailFormatMark.marks(for: stream) == [.resolution("1080p")])
    }

    @Test func playableFileWithoutFormatHintsHasNoMarks() {
        let stream = Stream(url: "https://example.invalid/video.mkv", name: "4K Dolby Vision REMUX catalog")
        #expect(DetailFormatMark.marks(for: stream).isEmpty)
    }

    @Test func releaseTitleSuppliesMarksWithoutAFilename() {
        let stream = Stream(url: "https://example.invalid/video.mkv",
                            title: "Breaking.Bad.S01E04.1080p.WEB-DL\nAlso available in 4K Dolby Vision")
        #expect(DetailFormatMark.marks(for: stream) == [.resolution("1080p")])
    }

    @Test(arguments: [false, true])
    func playbackRequiresAPlayableSourceAndTarget(isChecking: Bool) {
        let empty = DetailSplitSource(hasPlayableSource: false, isChecking: isChecking, marks: [])
        #expect(!empty.canPlay(hasTarget: true, isStarting: false))
        let available = DetailSplitSource(hasPlayableSource: true, isChecking: isChecking, marks: [])
        #expect(available.canPlay(hasTarget: true, isStarting: false))
        #expect(!available.canPlay(hasTarget: false, isStarting: false))
        #expect(!available.canPlay(hasTarget: true, isStarting: true))
    }

    @Test func segmentShapeFollowsOuterCapsuleArcAndInsetsEvenly() {
        let rect = CGRect(x: 0, y: 0, width: 46, height: 52)
        let trailing = DetailSplitSegmentShape(isLeading: false, innerRadius: 0).path(in: rect)
        let bounds = trailing.boundingRect
        #expect(abs(bounds.minX - 0) < 0.5)
        #expect(abs(bounds.maxX - 46) < 0.5)
        #expect(abs(bounds.height - 52) < 0.5)
        #expect(!trailing.contains(CGPoint(x: 45, y: 1)))
        #expect(trailing.contains(CGPoint(x: 1, y: 1)))
        #expect(trailing.contains(CGPoint(x: 44, y: 26)))

        let insetFocus = DetailSplitSegmentShape(isLeading: false, innerRadius: 4).inset(by: 2).path(in: rect)
        #expect(abs(insetFocus.boundingRect.width - 42) < 0.5)
        #expect(abs(insetFocus.boundingRect.height - 48) < 0.5)
    }

    private func file(_ name: String, providerLabel: String? = nil, description: String? = nil) -> Stream {
        var hints = BehaviorHints()
        hints.filename = name
        return Stream(url: "https://example.invalid/video.mkv", name: providerLabel, description: description,
                      behaviorHints: hints)
    }
}
