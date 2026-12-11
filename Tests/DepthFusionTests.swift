import Testing
import Foundation
import simd

/// Testes da reconstrução local por profundidade (TrueDepth): retroprojeção, ICP, TSDF e pipeline,
/// com mapas de profundidade sintéticos gerados por "ray marching" de formas conhecidas.
nonisolated struct DepthFusionTests {

    // MARK: - Cena sintética

    /// Distância com sinal até um objeto assimétrico (caixa arredondada + duas esferas), em metros.
    /// Sem simetrias de rotação, para que o alinhamento tenha solução única.
    static func sceneSDF(_ p: SIMD3<Float>) -> Float {
        let q = simd_abs(p) - SIMD3(0.045, 0.03, 0.025)
        let box = simd_length(simd_max(q, .zero)) + min(max(q.x, max(q.y, q.z)), 0) - 0.008
        let head = simd_length(p - SIMD3(0.025, 0.045, 0.0)) - 0.028
        let bump = simd_length(p - SIMD3(-0.03, -0.01, 0.035)) - 0.015
        return min(box, min(head, bump))
    }

    static let intrinsics = PinholeIntrinsics(fx: 150, fy: 150, cx: 80, cy: 60)
    static let width = 160, height = 120

    /// Pose (câmera → mundo) de uma câmera em órbita em volta do eixo Y, olhando para a origem.
    /// Câmera no padrão AVFoundation: X direita, Y para baixo, Z para a frente.
    static func orbitPose(angle: Float, distance: Float = 0.3, height: Float = 0.03) -> simd_float4x4 {
        let center = SIMD3(distance * sin(angle), height, -distance * cos(angle))
        let forward = simd_normalize(-center)
        let down = simd_normalize(SIMD3<Float>(0, -1, 0) - forward * simd_dot(SIMD3<Float>(0, -1, 0), forward))
        let right = simd_cross(down, forward)
        return simd_float4x4(rotation: simd_float3x3(right, down, forward), translation: center)
    }

    /// Renderiza o mapa de profundidade (e uma cor que depende da posição) da cena vista em `pose`.
    /// Opcionalmente põe uma parede ao fundo, que o isolamento de primeiro plano deve remover.
    static func render(pose: simd_float4x4, sdf: (SIMD3<Float>) -> Float = sceneSDF, wallDepth: Float? = nil) -> DepthFrame {
        let k = intrinsics
        var depth = [Float](repeating: 0, count: width * height)
        var rgb = [SIMD3<UInt8>](repeating: .zero, count: width * height)
        let r = pose.upperLeft3x3, origin = pose.translation
        for v in 0..<height {
            for u in 0..<width {
                let dirCamera = SIMD3((Float(u) - k.cx) / k.fx, (Float(v) - k.cy) / k.fy, 1)
                let dir = simd_normalize(r * dirCamera)
                var t: Float = 0.05
                var hit = false
                for _ in 0..<160 {
                    let d = sdf(origin + dir * t)
                    if d < 0.0002 { hit = true; break }
                    t += d
                    if t > 1 { break }
                }
                let i = v * width + u
                if hit {
                    let p = origin + dir * t
                    depth[i] = simd_dot(p - origin, r.columns.2) // Z no referencial da câmera
                    let c = (p * 8 + 0.5).clamped(lowerBound: .zero, upperBound: .one)
                    rgb[i] = SIMD3(UInt8(c.x * 255), UInt8(c.y * 255), UInt8(c.z * 255))
                } else if let wallDepth {
                    depth[i] = wallDepth
                    rgb[i] = SIMD3(40, 40, 40)
                }
            }
        }
        return DepthFrame(width: width, height: height, depth: depth, rgb: rgb, intrinsics: k)
    }

    static func rotationAngle(_ m: simd_float4x4) -> Float {
        let r = m.upperLeft3x3
        let c = (r.columns.0.x + r.columns.1.y + r.columns.2.z - 1) / 2
        return acos(min(1, max(-1, c)))
    }

    // MARK: - Geometria básica

    @Test func projectionRoundTrip() {
        let k = Self.intrinsics
        let p = SIMD3<Float>(0.03, -0.02, 0.4)
        let uv = k.project(p)
        let back = k.unproject(u: uv.x, v: uv.y, depth: p.z)
        #expect(simd_distance(p, back) < 1e-6)
    }

    @Test func planeBackProjectionHasNormalsFacingCamera() {
        let k = Self.intrinsics
        let frame = DepthFrame(width: 40, height: 30, depth: [Float](repeating: 0.5, count: 1200), intrinsics: k)
        let cloud = frame.pointCloud(stride: 1)
        #expect(cloud.count == 39 * 29)
        #expect(cloud.points.allSatisfy { abs($0.z - 0.5) < 1e-6 })
        #expect(cloud.normals.allSatisfy { simd_distance($0, SIMD3(0, 0, -1)) < 1e-4 })
    }

    @Test func depthJumpsAreDiscarded() {
        // Metade da imagem a 0,4 m e metade a 0,8 m: a borda entre as duas não vira ponto
        let w = 20, h = 10
        let depth = (0..<(w * h)).map { $0 % w < 10 ? Float(0.4) : Float(0.8) }
        let cloud = DepthFrame(width: w, height: h, depth: depth, intrinsics: Self.intrinsics).pointCloud(stride: 1)
        #expect(cloud.count == (w - 2) * (h - 1))
    }

    @Test func foregroundIsolationRemovesBackground() {
        var frame = Self.render(pose: Self.orbitPose(angle: 0), wallDepth: 0.9)
        let before = frame.validPixelCount
        let near = frame.isolateForeground(band: 0.25, maxDepth: 1.2)
        #expect(near != nil)
        #expect(abs((near ?? 0) - 0.25) < 0.03) // a frente do objeto fica a ~0,3 − 0,05 m
        #expect(frame.depth.allSatisfy { $0 == 0 || $0 < 0.6 })
        #expect(frame.validPixelCount < before)
        #expect(frame.validPixelCount > 1000)
    }

    @Test func exifOrientationUpDirections() {
        #expect(ExifOrientation.imageUp(1) == SIMD2(0, -1))
        #expect(ExifOrientation.imageUp(3) == SIMD2(0, 1))
        #expect(ExifOrientation.imageUp(6) == SIMD2(-1, 0))
        #expect(ExifOrientation.imageUp(8) == SIMD2(1, 0))
    }

    @Test func calibrationIntrinsicsAreScaledToDepthMap() {
        // Referência em paisagem, ponto principal plausível: só escala
        let k = PinholeIntrinsics.fromCalibration(fx: 3000, fy: 3000, cx: 2010, cy: 1500,
                                                  referenceWidth: 4032, referenceHeight: 3024, width: 640, height: 480)
        #expect(abs(k.fx - 3000 * 640 / 4032) < 1e-3)
        #expect(abs(k.cx - 2010 * 640 / 4032) < 1e-3 && abs(k.cy - 1500 * 640 / 4032) < 1e-3)
        // Câmera frontal do iPhone 17: referência em retrato e ponto principal fora do mapa → centro
        let front = PinholeIntrinsics.fromCalibration(fx: 2751.3, fy: 2751.3, cx: 563.6, cy: 1577.4,
                                                      referenceWidth: 3024, referenceHeight: 4032, width: 640, height: 480)
        #expect(abs(front.fx - 2751.3 * 640 / 4032) < 1e-2)
        #expect(front.cx == 320 && front.cy == 240)
    }

    @Test func rigidInverseUndoesTransform() {
        let m = Self.orbitPose(angle: 0.7)
        let p = SIMD3<Float>(0.1, -0.2, 0.3)
        #expect(simd_distance(m.rigidInverse.transformPoint(m.transformPoint(p)), p) < 1e-5)
    }

    // MARK: - Álgebra e busca

    @Test func linearSolverSolvesSystem() throws {
        let a: [Double] = [
            4, 1, 0, 0, 0, 1,
            1, 5, 2, 0, 0, 0,
            0, 2, 6, 1, 0, 0,
            0, 0, 1, 7, 3, 0,
            0, 0, 0, 3, 8, 1,
            1, 0, 0, 0, 1, 9
        ]
        let x: [Double] = [1, -2, 3, -4, 5, -6]
        let b = (0..<6).map { r in (0..<6).reduce(0.0) { $0 + a[r * 6 + $1] * x[$1] } }
        let solved = try #require(LinearSolver.solve6(a, b))
        for i in 0..<6 { #expect(abs(solved[i] - x[i]) < 1e-9) }
        #expect(LinearSolver.solve(Array(repeating: 1, count: 4), [1, 2], n: 2) == nil) // singular
    }

    @Test func spatialHashMatchesBruteForce() {
        var generator = SystemRandomNumberGenerator()
        let points = (0..<2000).map { _ in SIMD3<Float>.random(in: -0.1...0.1, using: &generator) }
        let grid = SpatialHashGrid(points: points, cellSize: 0.02)
        for _ in 0..<200 {
            let q = SIMD3<Float>.random(in: -0.12...0.12, using: &generator)
            let brute = points.indices.min { simd_distance_squared(points[$0], q) < simd_distance_squared(points[$1], q) }!
            let bruteDistance = simd_distance(points[brute], q)
            let found = grid.nearest(to: q, within: 0.02)
            if bruteDistance < 0.02 {
                #expect(found?.index == brute)
            } else {
                #expect(found == nil)
            }
        }
    }

    // MARK: - ICP

    @Test func icpRecoversKnownMotion() throws {
        let frame = Self.render(pose: Self.orbitPose(angle: 0))
        let target = frame.pointCloud(stride: 1)
        // Move a nuvem com uma transformação conhecida; o ICP deve achar a inversa
        let motion = simd_float4x4(rotation: simd_float3x3(simd_quatf(angle: 6 * .pi / 180, axis: simd_normalize(SIMD3(0.3, 1, 0.2)))),
                                   translation: SIMD3(0.008, -0.004, 0.006))
        let source = target.transformed(by: motion)
        let result = try #require(PointToPlaneICP.align(source: source, target: ICPTarget(cloud: target, distances: [0.04, 0.02, 0.01, 0.005])))
        let error = result.transform * motion // deve ser a identidade
        #expect(Self.rotationAngle(error) < 0.2 * .pi / 180)
        #expect(simd_length(error.translation) < 0.0005)
        #expect(result.inlierFraction > 0.8) // pares com pontos de borda do alvo são descartados
        #expect(result.rmse < 0.0005)
    }

    @Test func icpBetweenViewsMatchesGroundTruth() throws {
        // Duas vistas reais da cena com 10° de diferença (sobreposição parcial)
        let pose0 = Self.orbitPose(angle: 0), pose1 = Self.orbitPose(angle: 10 * .pi / 180)
        let target = Self.render(pose: pose0).pointCloud(stride: 1)
        let source = Self.render(pose: pose1).pointCloud(stride: 1)
        let result = try #require(PointToPlaneICP.align(source: source, target: ICPTarget(cloud: target, distances: [0.04, 0.02, 0.01, 0.005])))
        let truth = pose0.rigidInverse * pose1
        let error = truth.rigidInverse * result.transform
        #expect(Self.rotationAngle(error) < 0.5 * .pi / 180)
        #expect(simd_length(error.translation) < 0.001)
    }

    // MARK: - TSDF

    @Test func tsdfOfSphereHasCorrectSurface() {
        let radius: Float = 0.05
        let sphere: (SIMD3<Float>) -> Float = { simd_length($0) - radius }
        var volume = TSDFVolume.fitting(min: SIMD3(repeating: -0.07), max: SIMD3(repeating: 0.07),
                                        maxVoxels: 120_000, minVoxelSize: 0.001)
        for step in 0..<12 {
            let angle = Float(step) * 2 * .pi / 12
            let pose = Self.orbitPose(angle: angle, height: step.isMultiple(of: 2) ? 0.08 : -0.08)
            volume.integrate(Self.render(pose: pose, sdf: sphere), cameraToWorld: pose)
        }
        let mesh = volume.extractMesh(name: "esfera")
        #expect(mesh.triangles.count > 500)
        #expect(mesh.hasColors)
        #expect(mesh.connectedComponents().count == 1)

        // Vértices sobre a esfera (erro bem menor que o voxel)
        let errors = mesh.positions.map { abs(simd_length($0) - radius) }
        let mean = errors.reduce(0, +) / Float(errors.count)
        #expect(mean < volume.voxelSize * 0.5)
        #expect(errors.max()! < volume.voxelSize * 1.5)

        // Triângulos orientados para fora
        let outward = mesh.positions.indices.filter { simd_dot(mesh.normals[$0], simd_normalize(mesh.positions[$0])) > 0.5 }.count
        #expect(Float(outward) / Float(mesh.positions.count) > 0.98)

        // Superfície fechada: cada aresta é compartilhada por exatamente 2 triângulos
        var edgeUse: [SIMD2<UInt32>: Int] = [:]
        for t in mesh.triangles {
            for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] {
                edgeUse[SIMD2(min(a, b), max(a, b)), default: 0] += 1
            }
        }
        // (os polos são vistos quase de raspão e podem ficar com furinhos; Surface Nets também pode gerar
        // algumas arestas não-manifold)
        let bad = edgeUse.values.filter { $0 != 2 }.count
        #expect(bad < edgeUse.count / 100)
    }

    @Test func tsdfIgnoresUnseenSpace() {
        // Grade de 5 mm com Z de 0,20 a 0,32 m; parede plana a 0,30 m vista de frente pela câmera na origem
        var volume = TSDFVolume(origin: SIMD3(-0.05, -0.05, 0.2), voxelSize: 0.005, dims: SIMD3(21, 21, 25), truncation: 0.01)
        let frame = DepthFrame(width: Self.width, height: Self.height,
                               depth: [Float](repeating: 0.3, count: Self.width * Self.height), intrinsics: Self.intrinsics)
        volume.integrate(frame, cameraToWorld: matrix_identity_float4x4)
        // z = 0,25: espaço livre, positivo e truncado
        let free = volume.sample(10, 10, 10)
        #expect(free.weight == 1 && free.tsdf == 1)
        // z = 0,305: logo atrás da parede, negativo
        let behind = volume.sample(10, 10, 21)
        #expect(behind.weight == 1 && abs(behind.tsdf + 0.5) < 0.01)
        // z = 0,315: além do truncamento atrás da parede, não observado
        #expect(volume.sample(10, 10, 23).weight == 0)
    }

    // MARK: - Pipeline completo

    @Test func pipelineReconstructsRotatingObject() throws {
        // Câmera parada, objeto girando 8° por foto (equivale à câmera orbitando), com parede ao fundo
        let steps = 14
        let truePoses = (0..<steps).map { Self.orbitPose(angle: Float($0) * 8 * .pi / 180) }
        let frames = truePoses.map { Self.render(pose: $0, wallDepth: 0.9) }
        var settings = DepthFusionSettings()
        settings.icpStride = 1
        settings.icp.maxSamples = 1500
        settings.maxVoxels = 300_000
        let result = try DepthFusionPipeline.run(frameCount: steps, name: "teste", settings: settings, load: { frames[$0] })

        #expect(result.registeredCount >= steps - 1)

        // Poses relativas à primeira foto iguais às verdadeiras
        let first = truePoses[0]
        for (i, pose) in result.poses.enumerated() {
            guard let pose else { continue }
            let truth = first.rigidInverse * truePoses[i]
            let error = truth.rigidInverse * pose
            #expect(Self.rotationAngle(error) < 1 * .pi / 180, "rotação da foto \(i)")
            #expect(simd_length(error.translation) < 0.002, "translação da foto \(i)")
        }

        // A malha (no referencial da 1ª câmera) fica sobre a superfície verdadeira, sem a parede
        let mesh = result.worldMesh
        #expect(mesh.triangles.count > 300)
        #expect(mesh.hasColors)
        let distances = mesh.positions.map { abs(Self.sceneSDF(first.transformPoint($0))) }
        let mean = distances.reduce(0, +) / Float(distances.count)
        #expect(mean < 0.0015)
        #expect(distances.filter { $0 > 0.005 }.count < distances.count / 100)

        // Saída final: Y para cima (o eixo vertical da cena) e base na origem
        let output = result.mesh
        let b = output.bounds
        #expect(abs(b.min.y) < 1e-4)
        let sceneHeight = output.size.y
        #expect(sceneHeight > 0.09 && sceneHeight < 0.12) // de −0,038 a 0,073 m
        // O "para cima" da cena vira +Y na saída (a câmera está ~6° inclinada, então tolera 8°)
        let sceneUp = result.outputTransform.upperLeft3x3 * (first.upperLeft3x3.transpose * SIMD3(0, 1, 0))
        #expect(simd_dot(sceneUp, SIMD3(0, 1, 0)) > cos(8 * Float.pi / 180))
    }

    @Test func pipelineFailsWithoutEnoughFrames() {
        let frames = [Self.render(pose: Self.orbitPose(angle: 0))]
        #expect(throws: DepthFusionError.self) {
            _ = try DepthFusionPipeline.run(frameCount: 1, name: "x", load: { frames[$0] })
        }
    }

    // MARK: - StandardCyborg

    @Test func standardCyborgReconstructsRotatingObject() throws {
        guard StandardCyborgFusionEngine.isAvailable else { return }
        let steps = 14
        let truePoses = (0..<steps).map { Self.orbitPose(angle: Float($0) * 8 * .pi / 180) }
        let frames = truePoses.map { Self.render(pose: $0, wallDepth: 0.9) }
        let urls = (0..<steps).map { URL(fileURLWithPath: "/quadro/\($0)") }
        let result = try StandardCyborgFusionEngine.run(images: urls, name: "teste", settings: DepthFusionSettings(),
                                                        load: { frames[urls.firstIndex(of: $0)!] }, progress: { _, _ in })
        #expect(result.registeredCount >= steps / 2)
        // A convenção de câmera põe as poses no mesmo referencial das verdadeiras (relativas à 1ª
        // foto). A biblioteca deriva alguns graus (o ICP dela foi feito para vídeo a 30 fps e aqui a
        // parede ao fundo puxa para "parado"), mas um eixo ou sentido trocado daria erro de 2× o giro.
        let first = truePoses[0]
        for (i, pose) in result.poses.enumerated() {
            guard let pose, let p0 = result.poses[0] else { continue }
            let truth = first.rigidInverse * truePoses[i]
            let error = truth.rigidInverse * (p0.rigidInverse * pose)
            #expect(Self.rotationAngle(error) < 0.4 * Self.rotationAngle(truth) + 2 * .pi / 180, "rotação da foto \(i)")
        }
        if let pose = result.poses[1], let p0 = result.poses[0] {
            let error = (first.rigidInverse * truePoses[1]).rigidInverse * (p0.rigidInverse * pose)
            #expect(Self.rotationAngle(error) < 2 * .pi / 180)
            #expect(simd_length(error.translation) < 0.005)
        }
        // A malha Poisson fica sobre a superfície do objeto
        let mesh = result.worldMesh
        #expect(mesh.triangles.count > 300)
        guard let p0 = result.poses[0] else { return }
        let toFirstCamera = first * p0.rigidInverse
        let near = mesh.positions.filter { abs(Self.sceneSDF(toFirstCamera.transformPoint($0))) < 0.004 }.count
        #expect(Float(near) > Float(mesh.positions.count) * 0.5)
    }

    @Test func bplyHeaderMatchesPayload() throws {
        let frame = Self.render(pose: Self.orbitPose(angle: 0))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("teste-\(UUID().uuidString).ply")
        defer { try? FileManager.default.removeItem(at: url) }
        try StandardCyborgFusionEngine.writeBPLY(frame, to: url, timestamp: 1)
        let data = try Data(contentsOf: url)
        let end = try #require(data.range(of: Data("end_header\n".utf8)))
        let header = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        let metadataSize = try #require(header.split(separator: "\n").first { $0.hasPrefix("element metadata") }
            .flatMap { Int($0.split(separator: " ").last!) })
        let n = frame.width * frame.height
        #expect(data.count - end.upperBound == metadataSize + n * 3 * 4 + n * 4)
        let json = try JSONSerialization.jsonObject(with: data[end.upperBound..<end.upperBound + metadataSize]) as? [String: Any]
        #expect(json?["width"] as? Int == frame.width)
    }
}
