import Foundation
import Testing
import simd

/// Testes da reconstrução por reprojeção (pontos de interesse + TSDF na GPU + textura).
@Suite struct ReprojectionReconstructionTests {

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

    // MARK: - Ajuste das poses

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

    // MARK: - Captura real (ferramenta do Mac)

    /// Roda o método numa captura TrueDepth real: `TEST_RUNNER_EASY3D_REAL_FRAMES=<pasta>` no `xcodebuild test`.
    /// O modelo (OBJ) e as vistas vão para `TEST_RUNNER_EASY3D_PIPELINE_OUTPUT`.
    @Test(.enabled(if: PoseGraphReconstructionTests.realFolder != nil)) func realCaptureProducesTexturedMesh() async throws {
        let folder = try #require(PoseGraphReconstructionTests.realFolder)
        let output = (ProcessInfo.processInfo.environment["EASY3D_PIPELINE_OUTPUT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("reprojecao", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let images = PhotogrammetryEngine.imageURLs(in: folder)
        let result = try ReprojectionReconstruction.run(images: images, name: "reprojecao", textureFolder: output)
        _ = try MeshExporter.export(result.mesh, format: .obj, to: output)
        try await MeshSnapshot.write(result.mesh, angles: [0, 45, 90, -45, -90, 180], to: output, prefix: "vista")
        print("REPROJECAO-REAL \(output.path)\n\(result.report.summary)")
        #expect(result.report.registeredFrames >= images.count / 2)
        #expect(result.mesh.hasTexture)
    }
}
