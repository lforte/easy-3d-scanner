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

    /// O ajuste por reprojeção recupera poses perturbadas (câmeras em volta de uma "cabeça" de pontos).
    @Test func reprojectionAdjustmentRecoversPoses() {
        let k = PinholeIntrinsics(fx: 440, fy: 440, cx: 320, cy: 240)
        var rng = SystemRandomNumberGenerator()
        let center = SIMD3<Float>(0, 0, 0.4)
        let points = (0..<300).map { _ -> SIMD3<Float> in
            let d = simd_normalize(SIMD3<Float>(.random(in: -1...1, using: &rng), .random(in: -1...1, using: &rng), -abs(.random(in: 0.2...1, using: &rng))))
            return center + d * 0.09
        }
        // Câmeras girando em volta do centro (câmera → mundo)
        let truth: [simd_float4x4] = (0..<6).map { n in
            let q = simd_quatf(angle: Float(n) * 0.08, axis: SIMD3(0, 1, 0))
            let rotation = simd_float3x3(q)
            return simd_float4x4(rotation: rotation, translation: center - rotation * center)
        }
        var observations: [ReprojectionAdjustment.Observation] = []
        for a in truth.indices {
            for b in truth.indices where a != b {
                for p in points {
                    let ca = truth[a].rigidInverse.transformPoint(p), cb = truth[b].rigidInverse.transformPoint(p)
                    guard ca.z > 0.1, cb.z > 0.1 else { continue }
                    observations.append(.init(source: a, target: b, point: ca, pixel: k.project(cb)))
                }
            }
        }
        var poses = truth
        for n in 1..<poses.count {
            let noise = simd_float4x4(rotation: simd_float3x3(simd_quatf(angle: 0.02, axis: simd_normalize(SIMD3(1, 2, 3)))),
                                      translation: SIMD3(0.004, -0.003, 0.002))
            poses[n] = noise * poses[n]
        }
        let report = ReprojectionAdjustment.adjust(poses: &poses, intrinsics: Array(repeating: k, count: poses.count),
                                                   observations: observations)
        #expect(report.finalMedian < 0.05)
        for n in poses.indices {
            let e = truth[n].rigidInverse * poses[n]
            #expect(simd_quatf(e.upperLeft3x3).angle * 180 / .pi < 0.05)
            #expect(simd_length(e.translation) < 0.0005)
        }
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
        if ProcessInfo.processInfo.environment["EASY3D_POSES"] == "swift" { request.hybridPoses = .swift }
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
