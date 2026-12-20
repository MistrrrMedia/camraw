import Foundation
import Testing
@testable import someCamera

@Suite("Capability table")
struct CapabilityTests {
    static let fixtures = ["synthetic-three-lens", "synthetic-single-lens"]

    @Test("Every fixture decodes and round-trips", arguments: fixtures)
    func decodes(_ name: String) throws {
        let table = try CameraCapabilities.fixture(named: name)
        #expect(!table.lenses.isEmpty)
        let again = try JSONDecoder().decode(CameraCapabilities.self, from: Data(table.json().utf8))
        #expect(again.lenses == table.lenses)
        for lens in table.lenses {
            #expect(table[lens.id] == lens)
        }
    }

    @Test("Back lenses come first, widest to longest")
    func ordering() throws {
        let table = try CameraCapabilities.fixture(named: "synthetic-three-lens")
        #expect(table.lenses.map(\.position) == [.back, .back, .back, .front])
        let focal = table.backLenses.map(\.equivalentFocalLength)
        #expect(focal == focal.sorted())
        #expect(table.backLenses.map { table.label(for: $0) } == ["0.5×", "1×", "5×"])
    }

    @Test("A phone without ProRAW reports none on any lens")
    func noProRAW() throws {
        let table = try CameraCapabilities.fixture(named: "synthetic-single-lens")
        #expect(table.lenses.allSatisfy { !$0.supportsProRAW })
        #expect(table.mainLens?.supportsBayerRAW == true)
    }

    @Test("35 mm equivalent from field of view")
    func equivalentFocalLength() {
        // A 4:3 frame 69.4° wide is about a 25 mm lens on 35 mm film.
        #expect(abs(LensCapabilities.equivalentFocalLength(horizontalFieldOfView: 69.4) - 24.9) < 0.3)
        #expect(LensCapabilities.equivalentFocalLength(horizontalFieldOfView: 0) == 0)
    }
}

@Suite("Format choice")
struct FormatChoiceTests {
    @Test("Largest 4:3 photo wins, then 60 fps, then the smallest video frame")
    func best() {
        let formats = [
            FormatSummary(videoWidth: 1920, videoHeight: 1080, maxFrameRate: 60, maxPhotoPixels: 48_000_000),
            FormatSummary(videoWidth: 4032, videoHeight: 3024, maxFrameRate: 30, maxPhotoPixels: 48_000_000),
            FormatSummary(videoWidth: 1920, videoHeight: 1440, maxFrameRate: 60, maxPhotoPixels: 48_000_000),
            FormatSummary(videoWidth: 1440, videoHeight: 1080, maxFrameRate: 60, maxPhotoPixels: 12_000_000),
        ]
        #expect(FormatSummary.best(formats) == 2)
    }

    @Test("Falls back to 30 fps when the largest photo has no 60 fps format")
    func fallback() {
        let formats = [
            FormatSummary(videoWidth: 4032, videoHeight: 3024, maxFrameRate: 30, maxPhotoPixels: 48_000_000),
            FormatSummary(videoWidth: 1440, videoHeight: 1080, maxFrameRate: 60, maxPhotoPixels: 12_000_000),
        ]
        #expect(FormatSummary.best(formats) == 0)
    }

    @Test("No 4:3 format means no choice")
    func none() {
        #expect(FormatSummary.best([FormatSummary(videoWidth: 1920, videoHeight: 1080, maxFrameRate: 60, maxPhotoPixels: 1)]) == nil)
    }
}
