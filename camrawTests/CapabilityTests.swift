import Foundation
import Testing
@testable import camraw

@Suite("Capability table")
struct CapabilityTests {
    static let fixtures = ["synthetic-three-lens", "synthetic-single-lens", "iPhone19,2", "iPhone18,4", "iPhone16,2"]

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

    @Test("Only the front ultra wide of the 18 Pro and the Air has a square sensor", arguments: [("iPhone19,2", 1), ("iPhone18,4", 1), ("iPhone16,2", 0), ("synthetic-single-lens", 0)])
    func squareSensor(_ name: String, _ count: Int) throws {
        let table = try CameraCapabilities.fixture(named: name)
        #expect(table.lenses.filter(\.hasSquareSensor).count == count)
        #expect(table.backLenses.allSatisfy { !$0.hasSquareSensor })
    }
}
