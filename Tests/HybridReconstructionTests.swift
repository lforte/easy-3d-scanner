import Foundation
import Testing
import simd

/// Testes do protótipo híbrido (fotogrametria + profundidade TrueDepth + TSDF na GPU + textura).
@Suite struct HybridReconstructionTests {

    // MARK: - Cena sintética

    static let k = PinholeIntrinsics(fx: 220, fy: 220, cx: 80, cy: 60)
    static let sphereCenter = SIMD3<Float>(0, 0, 0.4)
    static let sphereRadius: Float = 0.08

    /// Mapa de profundidade de uma esfera vista pela câmera em `cameraToWorld`.
    static func sphereFrame(cameraToWorld: simd_float4x4, width: Int = 160, height: Int = 120) -> DepthFrame {
        let toCamera = cameraToWorld.rigidInverse
        let c = toCamera.transformPoint(sphereCenter)
        var depth = [Float](repeating: 0, count: width * height)
        var rgb = [SIMD3<UInt8>](repeating: .zero, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let dir = simd_normalize(SIMD3((Float(x) - k.cx) / k.fx, (Float(y) - k.cy) / k.fy, 1))
                let b = simd_dot(dir, c)
                let disc = b * b - (simd_length_squared(c) - sphereRadius * sphereRadius)
                guard disc >= 0 else { continue }
                let t = b - disc.squareRoot()
                depth[y * width + x] = (dir * t).z
                rgb[y * width + x] = SIMD3(UInt8(x % 256), UInt8(y % 256), 128)
            }
        }
        return DepthFrame(width: width, height: height, depth: depth, rgb: rgb, intrinsics: k)
    }

    /// Câmeras em volta da esfera, olhando para o centro.
    static func orbitPoses(_ n: Int) -> [simd_float4x4] {
        (0..<n).map { i in
            let a = Float(i) / Float(n) * 1.2 - 0.6
            let position = sphereCenter + SIMD3(sin(a), 0.1 * Float(i % 3), -cos(a)) * 0.4
            let forward = simd_normalize(sphereCenter - position)
            let right = simd_normalize(simd_cross(SIMD3(0, -1, 0), forward))
            let down = simd_cross(forward, right)
            return simd_float4x4(rotation: simd_float3x3(right, down, forward), translation: position)
        }
    }

    // MARK: - Fusão na GPU

    @Test func metalFusionMatchesCPU() throws {
        let poses = Self.orbitPoses(6)
        let frames = poses.map { Self.sphereFrame(cameraToWorld: $0) }
        let layout = TSDFVolume.fitting(min: Self.sphereCenter - 0.12, max: Self.sphereCenter + 0.12,
                                        maxVoxels: 80 * 80 * 80, minVoxelSize: 0.001)
        var cpu = layout
        let gpu = try MetalTSDFIntegrator(layout: layout)
        for (f, p) in zip(frames, poses) {
            cpu.integrate(f, cameraToWorld: p)
            try gpu.integrate(f, cameraToWorld: p)
        }
        let fromGPU = gpu.makeVolume()
        var maxDiff: Float = 0, weighted = 0, differentWeight = 0
        for z in 0..<layout.dims.z {
            for y in 0..<layout.dims.y {
                for x in 0..<layout.dims.x {
                    let a = cpu.sample(x, y, z), b = fromGPU.sample(x, y, z)
                    if a.weight != b.weight { differentWeight += 1 }
                    if a.weight > 0 { weighted += 1; maxDiff = max(maxDiff, abs(a.tsdf - b.tsdf)) }
                }
            }
        }
        #expect(weighted > 1000)
        // Arredondamentos diferentes podem levar um voxel de fronteira a outro pixel: tolera muito pouco
        #expect(Double(differentWeight) < Double(layout.voxelCount) * 0.001)
        #expect(maxDiff < 0.02 || differentWeight > 0)

        // Malha da GPU sobre a esfera verdadeira
        let mesh = fromGPU.extractMesh().largestConnectedComponent()
        #expect(mesh.triangles.count > 500)
        let errors = mesh.positions.map { abs(simd_distance($0, Self.sphereCenter) - Self.sphereRadius) }
        #expect(errors.reduce(0, +) / Float(errors.count) < 0.0015)
    }

    // MARK: - Modelo do COLMAP e escala

    @Test func colmapTextModelAndScale() throws {
        // Reconstrução "fotogramétrica" fictícia com escala 1/0,05: 1 unidade = 5 cm
        let unitsPerMeter: Float = 20
        let poses = Self.orbitPoses(4)
        let frames = poses.map { Self.sphereFrame(cameraToWorld: $0) }
        let pixelScale: Float = 3
        var pointLines = ["# POINT3D_ID, X, Y, Z, R, G, B, ERROR, TRACK[]"]
        var imageLines = ["# Image list", "#   IMAGE_ID, QW, QX, QY, QZ, TX, TY, TZ, CAMERA_ID, NAME"]
        // Pontos na superfície da esfera, voltados para as câmeras
        var points: [SIMD3<Float>] = []
        for i in 0..<200 {
            let a = Float(i) * 0.61, b = Float(i % 17) / 17 * 1.2 - 0.6
            let dir = simd_normalize(SIMD3(sin(a) * 0.6, b * 0.5, -1))
            points.append(Self.sphereCenter + dir * Self.sphereRadius)
        }
        for (id, p) in points.enumerated() {
            let s = p * unitsPerMeter
            pointLines.append("\(id + 1) \(s.x) \(s.y) \(s.z) 128 128 128 0.5 1 \(id)")
        }
        for (n, pose) in poses.enumerated() {
            let w2c = pose.rigidInverse
            let q = simd_quatf(w2c.upperLeft3x3)
            let t = w2c.translation * unitsPerMeter
            imageLines.append("\(n + 1) \(q.real) \(q.imag.x) \(q.imag.y) \(q.imag.z) \(t.x) \(t.y) \(t.z) 1 \(String(format: "%04d.jpg", n))")
            var obs: [String] = []
            for (id, p) in points.enumerated() {
                let c = w2c.transformPoint(p)
                let uv = Self.k.project(c)
                guard uv.x > 2, uv.y > 2, uv.x < 157, uv.y < 117 else { continue }
                let xy = (uv + 0.5) * pixelScale // COLMAP: centro do 1º pixel em 0,5
                obs.append("\(xy.x) \(xy.y) \(id + 1)")
            }
            imageLines.append(obs.joined(separator: " "))
        }
        let images = ColmapTextModel.parseImages(imageLines.joined(separator: "\n"))
        let parsedPoints = ColmapTextModel.parsePoints(pointLines.joined(separator: "\n"))
        #expect(images.count == 4)
        #expect(parsedPoints.count == points.count)
        let names = (0..<4).map { String(format: "%04d.jpg", $0) }
        let sfm = ColmapTextModel.sfmPoses(images: images, points: parsedPoints, names: names, pixelScale: pixelScale)
        #expect(sfm.poses.compactMap { $0 }.count == 4)
        let fit = try #require(SfMScale.fit(sfm, frames: frames))
        #expect(abs(fit.scale - 1 / unitsPerMeter) < 0.0005)
        // Poses em metros de volta às originais
        for (a, b) in zip(SfMScale.scaled(sfm.poses, by: fit.scale), poses) {
            let m = try #require(a)
            #expect(simd_distance(m.translation, b.translation) < 0.002)
        }
    }

    /// Escala pela consistência da profundidade (fontes de pose sem pontos 3D, como a da Apple).
    @Test func scaleByDepthConsistency() throws {
        let poses = Self.orbitPoses(12)
        let frames: [DepthFrame?] = poses.map { Self.sphereFrame(cameraToWorld: $0) }
        // Poses com as translações 8% maiores, como a fotogrametria da Apple na captura real
        let wrong: [simd_float4x4?] = poses.map { p in
            var m = p
            m.columns.3 = SIMD4(p.translation * 1.08, 1)
            return m
        }
        let fit = try #require(SfMScale.fitByDepthConsistency(poses: wrong, frames: frames, gaps: [1, 2, 4], stride: 3))
        #expect(abs(fit.scale - 1 / 1.08) < 0.004)
        #expect(fit.spread < 0.001)
    }

    // MARK: - Captura real (ferramenta do Mac)

    nonisolated static var realFolder: URL? {
        ProcessInfo.processInfo.environment["EASY3D_REAL_FRAMES"].map { URL(fileURLWithPath: $0) }
    }

    /// Roda o protótipo numa captura TrueDepth real com o COLMAP. Passe ao `xcodebuild test`:
    /// `TEST_RUNNER_EASY3D_REAL_FRAMES=<pasta Images do trabalho>` e, opcionalmente,
    /// `TEST_RUNNER_EASY3D_HYBRID_OUTPUT=<pasta de saída>`, `TEST_RUNNER_EASY3D_TOP=0` (corpo inteiro),
    /// `TEST_RUNNER_EASY3D_NOMASK=1` (fotogrametria sem máscara), `TEST_RUNNER_EASY3D_CPU=1` (fusão na CPU),
    /// `TEST_RUNNER_EASY3D_REUSE=1` (reaproveita o COLMAP da pasta de saída) e `TEST_RUNNER_EASY3D_NOLEVEL=1`
    /// (textura sem nivelamento das emendas). `TEST_RUNNER_EASY3D_POSES=apple` troca o COLMAP pela
    /// fotogrametria da Apple (`PhotogrammetrySession`, pedido `.poses`); `=swift`, pelo `DepthPoseSolver`
    /// (ORB + RANSAC + ICP + grafo de poses, o mesmo código do iPhone).
    @Test(.enabled(if: realFolder != nil && (ColmapPoseSolver.executable != nil
                                              || ["apple", "swift"].contains(ProcessInfo.processInfo.environment["EASY3D_POSES"]))))
    func realCaptureWithColmap() async throws {
        let folder = try #require(Self.realFolder)
        let images = PhotogrammetryEngine.imageURLs(in: folder)
        let env = ProcessInfo.processInfo.environment
        let output = env["EASY3D_HYBRID_OUTPUT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("prototipo-hibrido-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        var settings = HybridSettings()
        if let top = env["EASY3D_TOP"].flatMap(Float.init) { settings.keepTopHeight = top > 0 ? top : nil }
        if let voxels = env["EASY3D_MAXVOXELS"].flatMap(Int.init) { settings.maxVoxels = voxels }
        if env["EASY3D_CPU"] == "1" { settings.useGPU = false }
        var colmap = ColmapPoseSolver.Settings()
        if env["EASY3D_NOMASK"] == "1" { colmap.useMask = false }
        if env["EASY3D_REUSE"] == "1" { colmap.reuseExisting = true }
        if env["EASY3D_NOLEVEL"] == "1" { settings.texture.seamLeveling = false }
        var log: [String] = []
        let work = output.appendingPathComponent("colmap", isDirectory: true)
        let useApple = env["EASY3D_POSES"] == "apple"
        let useSwift = env["EASY3D_POSES"] == "swift"
        let appleLog = LogBox()
        let result = try await HybridReconstruction.run(
            images: images, name: "prototipohibrido", settings: settings,
            solver: { images, frames, foreground in
                if useSwift {
                    return try DepthPoseSolver.solve(foreground: foreground, log: { appleLog.append($0) })
                }
                if useApple {
                    return try await ApplePoseSolver.solve(images: images, foreground: foreground, log: { appleLog.append($0) })
                }
                return try ColmapPoseSolver.solve(images: images, frames: frames, foreground: foreground,
                                                  workFolder: work, settings: colmap, log: { log.append($0) })
            },
            textureFolder: output)
        log += appleLog.lines
        let objZip = try MeshExporter.export(result.mesh, format: .obj, to: output)
        _ = try MeshExporter.export(result.mesh, format: .ply, to: output)
        var text = "Captura: \(folder.path) (\(images.count) fotos)\n" + result.report.summary
        if !result.report.messages.isEmpty { text += "\n" + result.report.messages.joined(separator: "\n") }
        if !log.isEmpty { text += "\n" + log.joined(separator: "\n") }
        let size = result.mesh.size
        text += String(format: "\nTamanho: %.1f × %.1f × %.1f cm", size.x * 100, size.y * 100, size.z * 100)
        try text.write(to: output.appendingPathComponent("relatorio.txt"), atomically: true, encoding: .utf8)
        try await MeshSnapshot.write(result.mesh, angles: [0, 45, 90, -45, -90, 180], to: output, prefix: "vista")
        print("HIBRIDO-REAL saída: \(output.path)\n\(text)\nOBJ: \(objZip.path)")

        #expect(result.report.registeredFrames >= images.count / 2)
        #expect(result.mesh.hasTexture)
        #expect(result.report.textureCoverage > 0.7)
    }
}

/// Linhas de registro escritas de outra tarefa.
nonisolated final class LogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.lock(); storage.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}
