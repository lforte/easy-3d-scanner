import Testing
import Foundation
import simd

/// Fechamento para impressão 3D e escala por dois pontos.
struct SolidTests {

    /// Esfera de raio 5 cm; `skip` remove triângulos pelo centro deles.
    static func sphere(rings: Int = 40, segments: Int = 60, radius r: Float = 0.05, skip: (SIMD3<Float>) -> Bool = { _ in false }) -> ScanMesh {
        var m = ScanMesh(name: "esfera")
        for i in 0...rings {
            for j in 0...segments { // a coluna final repete a primeira, como numa emenda de textura
                let a = Float(i) / Float(rings) * .pi, b = Float(j % segments) / Float(segments) * 2 * .pi
                let s = i == 0 || i == rings ? 0 : sin(a)
                m.positions.append(SIMD3(r * s * cos(b), r * cos(a), r * s * sin(b)))
                m.uvs.append(SIMD2(Float(j) / Float(segments), Float(i) / Float(rings)))
                m.colors.append(SIMD3(Float(i) / Float(rings), 0.2, 0.4))
            }
        }
        let w = segments + 1
        for i in 0..<rings {
            for j in 0..<segments {
                let a = i * w + j, b = a + 1, c = a + w, d = c + 1
                for t in [[a, b, c], [b, d, c]] {
                    let p = t.map { m.positions[$0] }
                    guard simd_length(simd_cross(p[1] - p[0], p[2] - p[0])) > 1e-12, !skip((p[0] + p[1] + p[2]) / 3) else { continue }
                    m.triangles.append(SIMD3(UInt32(t[0]), UInt32(t[1]), UInt32(t[2])))
                }
            }
        }
        m.computeNormals()
        return m.compacted(triangles: m.triangles) // sem os vértices que ficaram sem face
    }

    static let fullVolume = 4.0 / 3 * Double.pi * pow(0.05, 3)

    @Test func checkSeesOpenAndClosed() {
        let closed = MeshSolidifier.check(Self.sphere())
        #expect(closed.isWatertight && abs(closed.volume / Self.fullVolume - 1) < 0.02, "\(closed)")
        #expect(!MeshSolidifier.check(Self.sphere { $0.y < -0.03 }).isWatertight)
        #expect(MeshSolidifier.check(ScanMesh.sampleCube()).isWatertight)
    }

    /// Base cortada (irregular) e um buraco na lateral: fecha mantendo textura e malha.
    @Test func fillsBaseAndSideHole() throws {
        let open = Self.sphere { p in
            p.y < -0.035 + 0.0015 * sin(p.x * 900) || simd_distance(p, SIMD3(0.05, 0.005, 0)) < 0.012
        }
        let result = try MeshSolidifier.solidify(open)
        #expect(result.report.isWatertight && !result.rebuilt && result.filledHoles == 2, "\(result.report) \(result.filledHoles)")
        #expect(result.mesh.hasUVs && result.mesh.hasNormals && result.mesh.hasColors)
        // Base plana e tamanho preservado
        let low = result.mesh.bounds.min.y
        let flat = result.mesh.positions.filter { $0.y < low + 1e-6 }.count
        #expect(abs(low - open.bounds.min.y) < 0.003 && flat > 100, "base \(low) (era \(open.bounds.min.y)), \(flat) pontos no plano")
        let grown = simd_length(result.mesh.bounds.max - open.bounds.max)
        #expect(grown < 0.001, "cresceu \(grown * 1000) mm")
        // Calota perdida embaixo: volume entre 80% e 100% da esfera
        #expect((0.8...1.0).contains(result.report.volume / Self.fullVolume), "\(result.report.volume / Self.fullVolume)")
    }

    @Test func closesPointCloud() throws {
        var cloud = Self.sphere(rings: 90, segments: 140)
        cloud.triangles = []
        let start = Date()
        let result = try MeshSolidifier.solidify(cloud, resolution: 120)
        #expect(result.rebuilt && result.report.isWatertight, "\(result.report)")
        #expect(abs(result.report.volume / Self.fullVolume - 1) < 0.05, "volume \(result.report.volume / Self.fullVolume), \(Date().timeIntervalSince(start)) s")
        let off = result.mesh.positions.map { abs(simd_length($0) - 0.05) }.max()!
        #expect(off < 0.0012, "desvio máximo \(off * 1000) mm")
        #expect(result.mesh.hasColors)
    }

    /// Nuvem sem a parte de baixo, como fica um objeto apoiado na mesa.
    @Test func closesPointCloudWithoutBase() throws {
        var cloud = Self.sphere(rings: 90, segments: 140) { $0.y < -0.03 }
        cloud.triangles = []
        let result = try MeshSolidifier.solidify(cloud, resolution: 120)
        #expect(result.report.isWatertight && abs(result.mesh.bounds.min.y + 0.03) < 0.002, "\(result.report) \(result.mesh.bounds.min.y)")
        #expect((0.8...0.95).contains(result.report.volume / Self.fullVolume), "\(result.report.volume / Self.fullVolume)")
    }

    /// Faces repetidas, cruzadas e viradas: a primeira via não serve, a segunda resolve.
    @Test func rebuildsBrokenMesh() throws {
        var broken = Self.sphere(rings: 60, segments: 90)
        broken.triangles = broken.triangles.enumerated().map { i, t in i % 3 == 0 ? SIMD3(t.x, t.z, t.y) : t }
        let result = try MeshSolidifier.solidify(broken, resolution: 110)
        #expect(result.report.isWatertight && abs(result.report.volume / Self.fullVolume - 1) < 0.06, "\(result.report)")
    }

    @Test func refusesFlatScan() {
        // Só um pedaço de parede: não há sólido nenhum para fechar pela superfície refeita
        let wall = ScanMesh(positions: (0..<400).map { SIMD3(Float($0 % 20) * 0.01, Float($0 / 20) * 0.01, 0) })
        #expect(throws: (any Error).self) { try MeshSolidifier.solidify(wall, resolution: 60) }
    }

    @Test func threeMFSharesVertices() {
        let data = ThreeMFExporter.modelXML(Self.sphere(rings: 10, segments: 12), options: ExportOptions())
        // 9 anéis × 12 pontos + 2 polos: a emenda não repete vértices
        let count = data.components(separatedBy: "<vertex ").count - 1
        #expect(count == 9 * 12 + 2, "\(count) vértices")
    }

    @MainActor @Test func twoPointScale() throws {
        let editor = MeshEditor(mesh: Self.sphere())
        editor.scaleNote = "estimado"
        editor.measureAutomatically(.height)
        #expect(abs(try #require(editor.measuredLength) - 0.1) < 1e-5)
        editor.setRealLength(0.25)
        #expect(abs(editor.mesh.size.y - 0.25) < 1e-4 && abs(editor.mesh.size.x / editor.mesh.size.y - 1) < 0.01)
        #expect(!editor.isMeasuring && editor.canUndo && editor.isDirty)
        #expect(editor.scaleNote != "estimado")
        editor.undo()
        #expect(editor.scaleNote == "estimado")
        #expect(abs(editor.mesh.size.y - 0.1) < 1e-5)
        // À mão: dois toques; o terceiro recomeça
        editor.isMeasuring = true
        editor.addMeasurePoint(SIMD3(0, 0.05, 0)); editor.addMeasurePoint(SIMD3(0.05, 0, 0))
        #expect(abs(editor.measuredLength! - 0.0707) < 1e-3)
        editor.addMeasurePoint(.zero)
        #expect(editor.measurePoints.count == 1 && editor.measuredLength == nil)
        // A maior medida de um bloco é a diagonal
        let cube = MeshEditor.extremes(of: .sampleCube(size: 1), kind: .longest)
        #expect(abs(simd_distance(cube[0], cube[1]) - 3.0.squareRoot().asFloat) < 1e-4)
    }
}

private extension Double { var asFloat: Float { Float(self) } }
