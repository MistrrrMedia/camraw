import Foundation
import Testing
@testable import someCamera

@Suite("Capability table")
struct CapabilityTests {
    static let fixtures = ["synthetic-three-lens", "synthetic-single-lens", "iPhone19,2", "iPhone16,2"]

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

@Suite("Square sensor crop")
struct SquareCropTests {
    @Test("Square sizes crop to 3:4 portrait; 4:3 sizes don't")
    func crop() throws {
        let table = try CameraCapabilities.fixture(named: "iPhone19,2")
        let front = try #require(table.lenses.first { $0.position == .front && $0.maxPhotoDimensions.contains { $0.width == $0.height } })
        for size in front.maxPhotoDimensions {
            let crop = try #require(LensCapabilities.portraitCrop(of: size))
            #expect(crop.height == size.height)
            #expect(crop.width * 4 == crop.height * 3)
        }
        #expect(LensCapabilities.portraitCrop(of: PhotoDimensions(width: 4032, height: 3024)) == nil)
    }
}
}
