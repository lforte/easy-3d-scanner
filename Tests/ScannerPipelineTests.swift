import Testing
import Foundation
import simd

/// Testes da pipeline no estilo do 3D Scanner App: ORB, casamento, RANSAC, grafo de poses e a
/// pipeline completa numa cena sintética com textura (renderizada por "ray marching").
nonisolated struct ScannerPipelineTests {

    // MARK: - Cena sintética

    /// Objeto assimétrico (caixa arredondada + duas esferas), em metros.
    static func sceneSDF(_ p: SIMD3<Float>) -> Float {
        let q = simd_abs(p) - SIMD3(0.045, 0.03, 0.025)
        let box = simd_length(simd_max(q, .zero)) + min(max(q.x, max(q.y, q.z)), 0) - 0.008
        let head = simd_length(p - SIMD3(0.025, 0.045, 0.0)) - 0.028
        let bump = simd_length(p - SIMD3(-0.03, -0.01, 0.035)) - 0.015
        return min(box, min(head, bump))
    }

    /// Textura "de manchas": cada cubinho de 5 mm do espaço tem um tom de cinza sorteado.
    static func sceneColor(_ p: SIMD3<Float>) -> SIMD3<UInt8> {
        let c = SIMD3<Int32>((p / 0.005).rounded(.down))
        var h = UInt32(bitPattern: c.x &* 73_856_093 ^ c.y &* 19_349_663 ^ c.z &* 83_492_791)
        h = (h ^ (h >> 13)) &* 0x5bd1_e995
        h ^= h >> 15
        let v = UInt8(40 + h % 190)
        return SIMD3(v, UInt8(min(255, Int(v) + 10)), v)
    }

    static let intrinsics = PinholeIntrinsics(fx: 320, fy: 320, cx: 160, cy: 120)
    static let width = 320, height = 240

    /// Pose (câmera → mundo) de uma câmera em órbita em volta do eixo Y, olhando para a origem.
    static func orbitPose(angle: Float, distance: Float = 0.3, height: Float = 0.03) -> simd_float4x4 {
        let center = SIMD3(distance * sin(angle), height, -distance * cos(angle))
        let forward = simd_normalize(-center)
        let down = simd_normalize(SIMD3<Float>(0, -1, 0) - forward * simd_dot(SIMD3<Float>(0, -1, 0), forward))
        let right = simd_cross(down, forward)
        return simd_float4x4(rotation: simd_float3x3(right, down, forward), translation: center)
    }

    static func render(pose: simd_float4x4, wallDepth: Float? = 0.9) -> DepthFrame {
        let k = intrinsics
        var depth = [Float](repeating: 0, count: width * height)
        var rgb = [SIMD3<UInt8>](repeating: .zero, count: width * height)
        let r = pose.upperLeft3x3, origin = pose.translation
        for v in 0..<height {
            for u in 0..<width {
                let dir = simd_normalize(r * SIMD3((Float(u) - k.cx) / k.fx, (Float(v) - k.cy) / k.fy, 1))
                var t: Float = 0.05
                var hit = false
                for _ in 0..<160 {
                    let d = sceneSDF(origin + dir * t)
                    if d < 0.0002 { hit = true; break }
                    t += d
                    if t > 1 { break }
                }
                let i = v * width + u
                if hit {
                    let p = origin + dir * t
                    depth[i] = simd_dot(p - origin, r.columns.2)
                    rgb[i] = sceneColor(p)
                } else if let wallDepth {
                    depth[i] = wallDepth
                    rgb[i] = SIMD3(60, 60, 60)
                }
            }
        }
        return DepthFrame(width: width, height: height, depth: depth, rgb: rgb, intrinsics: k)
    }

    static func rotationAngle(_ m: simd_float4x4) -> Float {
        let r = m.upperLeft3x3
        return acos(min(1, max(-1, (r.columns.0.x + r.columns.1.y + r.columns.2.z - 1) / 2)))
    }

    static func randomRotation(_ rng: inout SplitMix64, maxAngle: Float) -> simd_float3x3 {
        let axis = simd_normalize(SIMD3(Float.random(in: -1...1, using: &rng), Float.random(in: -1...1, using: &rng),
                                        Float.random(in: -1...1, using: &rng)) + 1e-3)
        return simd_float3x3(simd_quatf(angle: Float.random(in: 0...maxAngle, using: &rng), axis: axis))
    }

    // MARK: - Alinhamento rígido

    @Test func hornFitRecoversTransform() throws {
        var rng = SplitMix64(seed: 3)
        let truth = simd_float4x4(rotation: Self.randomRotation(&rng, maxAngle: 2.5), translation: SIMD3(0.1, -0.05, 0.3))
        let source = (0..<50).map { _ in SIMD3(Float.random(in: -0.1...0.1, using: &rng), Float.random(in: -0.1...0.1, using: &rng),
                                               Float.random(in: -0.1...0.1, using: &rng)) }
        let target = source.map { truth.transformPoint($0) }
        let fit = try #require(RigidFit.fit(source: source, target: target))
        let error = truth.rigidInverse * fit
        #expect(Self.rotationAngle(error) < 1e-3)
        #expect(simd_length(error.translation) < 1e-4)
    }

    @Test func ransacIgnoresOutliers() throws {
        var rng = SplitMix64(seed: 7)
        let truth = simd_float4x4(rotation: Self.randomRotation(&rng, maxAngle: 0.5), translation: SIMD3(0.02, 0.01, -0.03))
        var source: [SIMD3<Float>] = [], target: [SIMD3<Float>] = []
        for k in 0..<120 {
            let p = SIMD3(Float.random(in: -0.08...0.08, using: &rng), Float.random(in: -0.08...0.08, using: &rng),
                          Float.random(in: 0.3...0.4, using: &rng))
            source.append(p)
            if k % 5 < 2 {
                // 40% de pares errados
                target.append(SIMD3(Float.random(in: -0.1...0.1, using: &rng), Float.random(in: -0.1...0.1, using: &rng), 0.35))
            } else {
                target.append(truth.transformPoint(p) + SIMD3(Float.random(in: -0.001...0.001, using: &rng), 0, 0))
            }
        }
        let result = try #require(RigidRANSAC.estimate(source: source, target: target))
        let error = truth.rigidInverse * result.transform
        #expect(Self.rotationAngle(error) < 0.5 * .pi / 180)
        #expect(simd_length(error.translation) < 0.002)
        #expect(result.inliers.count >= 70 && result.inliers.count <= 75)
    }

    // MARK: - ORB

    /// Imagem de blocos aleatórios (muitos cantos).
    static func blockImage(width: Int, height: Int, seed: UInt64) -> GrayImage {
        var rng = SplitMix64(seed: seed)
        let cell = 6
        let cols = width / cell + 2, rows = height / cell + 2
        let values = (0..<(cols * rows)).map { _ in Float.random(in: 20...235, using: &rng) }
        var img = GrayImage(width: width, height: height)
        for y in 0..<height { for x in 0..<width { img.pixels[y * width + x] = values[(y / cell) * cols + x / cell] } }
        return img
    }

    @Test func orbMatchesRotatedImage() {
        let w = 320, h = 240
        let base = Self.blockImage(width: w, height: h, seed: 11)
        // Mesma cena girada 25° em torno do centro
        let angle: Float = 25 * .pi / 180
        let c = SIMD2<Float>(Float(w) / 2, Float(h) / 2)
        var rotated = GrayImage(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                let d = SIMD2(Float(x), Float(y)) - c
                let s = SIMD2(cos(angle) * d.x + sin(angle) * d.y, -sin(angle) * d.x + cos(angle) * d.y) + c
                rotated.pixels[y * w + x] = base.bilinear(s.x, s.y)
            }
        }
        let a = ORBDetector.detect(base), b = ORBDetector.detect(rotated)
        #expect(a.count > 300 && b.count > 300)
        let matches = FeatureMatcher.match(b, a)
        #expect(matches.count > 60)
        // O ponto de `b` girado de volta tem que cair no ponto casado de `a`
        let correct = matches.filter { m in
            let d = b.keypoints[m.query].position - c
            let back = SIMD2(cos(angle) * d.x + sin(angle) * d.y, -sin(angle) * d.x + cos(angle) * d.y) + c
            return simd_distance(back, a.keypoints[m.train].position) < 3
        }.count
        #expect(Float(correct) / Float(max(1, matches.count)) > 0.7, "\(correct) de \(matches.count) corretos")
    }

    // MARK: - Grafo de poses

    @Test func poseGraphRemovesDrift() throws {
        var rng = SplitMix64(seed: 5)
        // Objeto: pontos numa esfera achatada com normais
        let points = (0..<600).map { _ -> (SIMD3<Float>, SIMD3<Float>) in
            let n = simd_normalize(SIMD3(Float.random(in: -1...1, using: &rng), Float.random(in: -1...1, using: &rng),
                                         Float.random(in: -1...1, using: &rng)))
            return (n * SIMD3(0.08, 0.06, 0.05), simd_normalize(n / SIMD3(0.08, 0.06, 0.05)))
        }
        let n = 10
        let truth = (0..<n).map { Self.orbitPose(angle: Float($0) * 30 * .pi / 180) }
        func edge(_ i: Int, _ j: Int, sequential: Bool) -> PoseGraphEdge {
            var e = PoseGraphEdge(i: i, j: j, relative: truth[i].rigidInverse * truth[j], pointsI: [], normalsI: [], pointsJ: [],
                                  isSequential: sequential)
            for (p, nrm) in points {
                e.pointsI.append(truth[i].rigidInverse.transformPoint(p))
                e.normalsI.append(truth[i].rigidInverse.upperLeft3x3 * nrm)
                e.pointsJ.append(truth[j].rigidInverse.transformPoint(p))
            }
            return e
        }
        var edges = (0..<(n - 1)).map { edge($0, $0 + 1, sequential: true) }
        edges.append(edge(0, n - 1, sequential: false))
        // Poses iniciais com deriva acumulada (1,5° e 3 mm por passo)
        var poses = [truth[0]]
        for k in 1..<n {
            let noise = simd_float4x4(rotation: simd_float3x3(simd_quatf(angle: 1.5 * .pi / 180, axis: SIMD3(0, 1, 0))),
                                      translation: SIMD3(0.003, 0, 0))
            poses.append(poses[k - 1] * (truth[k - 1].rigidInverse * truth[k]) * noise)
        }
        let report = PoseGraphOptimizer.optimize(poses: &poses, edges: edges)
        #expect(report.finalRMSE < 1e-4)
        #expect(report.finalRMSE < report.initialRMSE)
        for k in 0..<n {
            let error = truth[k].rigidInverse * poses[k]
            #expect(Self.rotationAngle(error) < 0.1 * .pi / 180, "rotação \(k)")
            #expect(simd_length(error.translation) < 0.0005, "translação \(k)")
        }
    }

    // MARK: - Pipeline completa

    @Test func pipelineReconstructsTexturedObject() throws {
        // Câmera parada, objeto girando 10° por foto para um lado e depois voltando (como uma cabeça
        // olhando para os lados), parede ao fundo. A volta revê as mesmas vistas: fechamentos de laço.
        let angles: [Float] = (0...8).map { Float($0) * 10 } + (0...6).reversed().map { Float($0) * 10 + 5 }
        let steps = angles.count
        let truePoses = angles.map { Self.orbitPose(angle: $0 * .pi / 180) }
        let frames = truePoses.map { Self.render(pose: $0) }
        let w = Self.width, h = Self.height, k = Self.intrinsics
        var settings = ScannerPipelineSettings()
        settings.depth.icpStride = 1
        settings.depth.icp.maxSamples = 2000
        settings.depth.maxVoxels = 400_000
        settings.texture.maxAtlasSide = 1024
        let source = ScannerPipeline.FrameSource(
            count: steps,
            depthFrame: { frames[$0] },
            textureCamera: { TextureCamera(intrinsics: k, width: w, height: h, rgb: frames[$0].rgb, imageWidth: w, imageHeight: h) },
            photo: { i in
                var img = RGBAImage(width: w, height: h)
                for (p, c) in frames[i].rgb.enumerated() {
                    img.pixels[p * 4] = c.x; img.pixels[p * 4 + 1] = c.y; img.pixels[p * 4 + 2] = c.z; img.pixels[p * 4 + 3] = 255
                }
                return img
            })
        let result = try ScannerPipeline.run(source: source, name: "sintetico", settings: settings)
        let report = result.report
        print("PIPELINE-SINTETICA\n" + report.summary)

        #expect(report.registeredFrames == steps)
        #expect(report.featureInitializedEdges > steps / 2, "o RANSAC dos pontos de interesse deve iniciar a maioria das ligações")
        #expect(report.loopEdges > 0)

        // Poses relativas à primeira iguais às verdadeiras
        let first = truePoses[0]
        for (i, pose) in result.poses.enumerated() {
            let pose = try #require(pose)
            let error = (first.rigidInverse * truePoses[i]).rigidInverse * pose
            #expect(Self.rotationAngle(error) < 0.7 * .pi / 180, "rotação da foto \(i)")
            #expect(simd_length(error.translation) < 0.0015, "translação da foto \(i)")
        }

        // Malha sobre a superfície verdadeira e texturizada
        let distances = result.worldMesh.positions.map { abs(Self.sceneSDF(first.transformPoint($0))) }
        #expect(distances.reduce(0, +) / Float(distances.count) < 0.0015)
        #expect(result.mesh.hasTexture)
        #expect(report.textureCoverage > 0.9)
    }

    // MARK: - Captura real (ferramenta do Mac)

    /// Pasta com as fotos HEIC de uma captura TrueDepth. Passe `TEST_RUNNER_EASY3D_REAL_FRAMES=<pasta>`
    /// ao `xcodebuild test`. A malha texturizada (OBJ + MTL + PNG), o PLY e o relatório vão para
    /// `TEST_RUNNER_EASY3D_PIPELINE_OUTPUT` (padrão: pasta temporária, mostrada no log).
    static var realFolder: URL? {
        ProcessInfo.processInfo.environment["EASY3D_REAL_FRAMES"].map { URL(fileURLWithPath: $0) }
    }

    @Test(.enabled(if: realFolder != nil)) func realCaptureProducesTexturedMesh() async throws {
        let folder = try #require(Self.realFolder)
        let images = PhotogrammetryEngine.imageURLs(in: folder)
        let output = ProcessInfo.processInfo.environment["EASY3D_PIPELINE_OUTPUT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("pipeline-3d-scanner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        // Ajustes para experimentos: faixa de profundidade (m) e limite de voxels do TSDF
        var settings = ScannerPipelineSettings()
        let env = ProcessInfo.processInfo.environment
        if let band = env["EASY3D_BAND"].flatMap(Float.init) { settings.depth.foregroundBand = band }
        if let top = env["EASY3D_TOP"].flatMap(Float.init) { settings.keepTopHeight = top > 0 ? top : nil }
        if let voxels = env["EASY3D_MAXVOXELS"].flatMap(Int.init) { settings.depth.maxVoxels = voxels }
        let result = try ScannerPipeline.run(images: images, name: "pipeline3dscanner", settings: settings, textureFolder: output)
        let objZip = try MeshExporter.export(result.mesh, format: .obj, to: output)
        _ = try MeshExporter.export(result.mesh, format: .ply, to: output)
        var text = "Captura: \(folder.lastPathComponent) (\(images.count) fotos)\n" + result.report.summary
        if !result.report.messages.isEmpty { text += "\n" + result.report.messages.joined(separator: "\n") }
        let size = result.mesh.size
        text += String(format: "\nTamanho: %.1f × %.1f × %.1f cm", size.x * 100, size.y * 100, size.z * 100)
        try text.write(to: output.appendingPathComponent("relatorio.txt"), atomically: true, encoding: .utf8)
        try await MeshSnapshot.write(result.mesh, angles: [0, 45, 90, -45, -90, 180], to: output, prefix: "vista")
        print("PIPELINE-REAL saída: \(output.path)\n\(text)\nOBJ: \(objZip.path)")

        #expect(result.report.registeredFrames >= images.count / 2)
        #expect(result.mesh.hasTexture)
        #expect(result.report.textureCoverage > 0.8)
    }
}
