import CoreGraphics
import Foundation
import Testing
import simd

/// Protótipo híbrido pedido pelo iPhone ao Studio: pedido no protocolo, USDZ de volta e o motor completo.
@Suite struct HybridStudioTests {

    /// Um Studio antigo (protocolo 4) envia o pedido sem os campos novos: tem de continuar decodificando.
    @Test func requestStaysCompatible() throws {
        let old = #"{"mode":"trueDepth","quality":"full","highFeatureSensitivity":false}"#
        let decoded = try JSONDecoder().decode(ReconstructionRequest.self, from: Data(old.utf8))
        #expect(decoded.engine == nil)
        #expect(decoded.hybridHeadOnly == nil)

        var hybrid = ReconstructionRequest(mode: .trueDepth, quality: .full)
        hybrid.engine = .hybrid
        hybrid.hybridHeadOnly = false
        let again = try JSONDecoder().decode(ReconstructionRequest.self, from: JSONEncoder().encode(hybrid))
        #expect(again == hybrid)
        #expect(again != ReconstructionRequest(mode: .trueDepth, quality: .full)) // mudar o motor reprocessa
    }

    /// O USDZ gravado pelo Mac volta a ser lido pelo carregador do app com a textura e as UVs.
    @Test func usdzRoundTripKeepsTexture() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("usdz-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // Textura 64×64: metade esquerda vermelha, direita azul
        let side = 64
        var pixels = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let i = (y * side + x) * 4
                pixels[i] = x < side / 2 ? 230 : 20
                pixels[i + 1] = 20
                pixels[i + 2] = x < side / 2 ? 20 : 230
            }
        }
        let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let texture = folder.appendingPathComponent("textura.png")
        #expect(MeshLoader.writePNG(context.makeImage()!, to: texture))

        let mesh = ScanMesh(name: "modelo",
                            positions: [SIMD3(0, 0, 0), SIMD3(0.1, 0, 0), SIMD3(0.1, 0.1, 0), SIMD3(0, 0.1, 0)],
                            normals: Array(repeating: SIMD3(0, 0, 1), count: 4),
                            uvs: [SIMD2(0, 0), SIMD2(1, 0), SIMD2(1, 1), SIMD2(0, 1)],
                            triangles: [SIMD3(0, 1, 2), SIMD3(0, 2, 3)],
                            textureURL: texture)
        let usdz = folder.appendingPathComponent("modelo.usdz")
        try HybridUSDZ.write(mesh, to: usdz)

        let loaded = try MeshLoader.load(url: usdz, textureDirectory: folder.appendingPathComponent("lida"))
        #expect(loaded.triangles.count == 2)
        #expect(loaded.hasTexture)
        #expect(simd_length(loaded.size - mesh.size) < 1e-4)
        // Cada vértice mantém a sua UV (a ordem dos vértices pode mudar na exportação)
        for (p, uv) in zip(loaded.positions, loaded.uvs) {
            let original = try #require(mesh.positions.firstIndex { simd_length($0 - p) < 1e-4 })
            #expect(simd_length(mesh.uvs[original] - uv) < 1e-3, "UV de \(p): \(uv)")
        }
    }

    /// Motor completo do Studio numa captura real (`TEST_RUNNER_EASY3D_REAL_FRAMES=<pasta Images>` e
    /// `TEST_RUNNER_EASY3D_STUDIO=1`). Grava o USDZ em `TEST_RUNNER_EASY3D_HYBRID_OUTPUT` (ou numa pasta temporária).
    @Test(.enabled(if: HybridReconstructionTests.realFolder != nil
                   && ProcessInfo.processInfo.environment["EASY3D_STUDIO"] == "1"))
    func studioEngineOnRealCapture() async throws {
        let images = try #require(HybridReconstructionTests.realFolder)
        let output = ProcessInfo.processInfo.environment["EASY3D_HYBRID_OUTPUT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("studio-hibrido-\(UUID().uuidString)")
        let usdz = output.appendingPathComponent("modelo.usdz")
        var request = ReconstructionRequest(mode: .trueDepth, quality: .full)
        request.engine = .hybrid
        let start = Date()
        var messages: [String] = []
        var completed: URL?
        for try await event in HybridStudioEngine.reconstruct(imagesFolder: images, outputURL: usdz,
                                                              workFolder: output.appendingPathComponent("hibrido"),
                                                              request: request) {
            switch event {
            case .message(let m): messages.append(m)
            case .completed(let url): completed = url
            case .progress: break
            }
        }
        print("STUDIO-HIBRIDO \(String(format: "%.1f s", Date().timeIntervalSince(start)))\n" + messages.joined(separator: "\n"))
        #expect(completed == usdz)
        let loaded = try MeshLoader.load(url: usdz, textureDirectory: output.appendingPathComponent("lida"))
        #expect(loaded.hasTexture)
        #expect(loaded.triangles.count > 10_000)
        try await MeshSnapshot.write(loaded, angles: [0, 45, -45], to: output, prefix: "usdz")
    }
}
