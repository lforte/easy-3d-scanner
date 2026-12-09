import Foundation
import Testing

/// Testes dos exportadores: geram um cubo colorido em todos os formatos e validam a estrutura.
@Suite("Exportadores 3D")
struct ExporterTests {

    let cube = ScanMesh.sampleCube()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("e3ds-tests-\(UUID().uuidString)")

    @Test("Todos os formatos geram arquivo", arguments: ExportFormat.allCases)
    func exportsAllFormats(format: ExportFormat) throws {
        let url = try MeshExporter.export(cube, format: format, to: dir)
        let data = try Data(contentsOf: url)
        #expect(data.count > 0)
    }

    @Test func stlBinaryHasCorrectSize() {
        let data = STLExporter.make(cube, options: ExportOptions())
        #expect(data.count == 84 + 12 * 50)
        #expect(data.readLE(UInt32.self, at: 80) == 12)
    }

    @Test func plyRoundTripKeepsColorsAndFaces() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("cubo.ply")
        try PLYExporter.make(cube, options: ExportOptions()).write(to: url)
        let back = try PLYReader.read(url: url)
        #expect(back.positions.count == 8)
        #expect(back.triangles.count == 12)
        #expect(back.hasColors)
        #expect(abs(back.positions[6].x - cube.positions[6].x) < 1e-6)
    }

    @Test func objHasVerticesAndFaces() {
        let (obj, mtl) = OBJExporter.make(cube, mtlName: "a.mtl", textureName: nil, options: ExportOptions())
        #expect(obj.components(separatedBy: "\nv ").count - 1 == 8)
        #expect(obj.components(separatedBy: "\nf ").count - 1 == 12)
        #expect(mtl.contains("newmtl"))
    }

    @Test func fbxHasHeaderAndFooter() {
        let data = FBXExporter.make(cube, textureName: nil, options: ExportOptions())
        #expect(data.prefix(18) == Data("Kaydara FBX Binary".utf8))
        #expect(data.readLE(UInt32.self, at: 23) == 7400)
        #expect(data.suffix(16) == Data([0xf8, 0x5a, 0x8c, 0x6a, 0xde, 0xf5, 0xd9, 0x7e, 0xec, 0xe9, 0x0c, 0xe3, 0x75, 0x8f, 0x29, 0x0b]))
    }

    @Test func threeDSMainChunkSizeMatchesFile() {
        let data = ThreeDSExporter.make(cube, textureName: nil, options: ExportOptions())
        #expect(data.readLE(UInt16.self, at: 0) == 0x4D4D)
        #expect(Int(data.readLE(UInt32.self, at: 2)) == data.count)
    }

    @Test func threeMFIsValidZip() throws {
        let data = ThreeMFExporter.make(cube, options: ExportOptions())
        #expect(data.readLE(UInt32.self, at: 0) == 0x04034b50)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("cubo.3mf")
        try data.write(to: url)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-tq", url.path]
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
    }

    @Test func crc32KnownValue() {
        #expect(CRC32.checksum(Data("123456789".utf8)) == 0xCBF43926)
    }

    @Test func floorRemovalAndLargestComponent() {
        var two = ScanMesh.merged([cube, {
            var c = ScanMesh.sampleCube(size: 0.02)
            c.apply(transform: simd_float4x4(translation: [1, 0, 0]))
            return c
        }()], name: "dois")
        #expect(two.triangles.count == 24)
        two = two.largestConnectedComponent()
        #expect(two.triangles.count == 12)
        let cut = cube.removingGeometry(below: 0.06)
        #expect(cut.triangles.isEmpty)
    }
}

import simd
extension simd_float4x4 {
    init(translation t: SIMD3<Float>) {
        self = matrix_identity_float4x4
        columns.3 = SIMD4<Float>(t, 1)
    }
}

/// Gera amostras de todos os formatos numa pasta fixa quando a variável
/// E3DS_EXPORT_DIR estiver definida (usado para validar os arquivos no Blender).
@Test func writeSamplesForExternalValidation() throws {
    guard let path = ProcessInfo.processInfo.environment["E3DS_EXPORT_DIR"] else { return }
    let dir = URL(fileURLWithPath: path)
    for format in ExportFormat.allCases {
        _ = try MeshExporter.export(ScanMesh.sampleCube(), format: format, to: dir)
    }
}
