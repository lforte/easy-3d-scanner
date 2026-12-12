import Foundation
import simd

/// Ajustes da reconstrução por fusão de profundidade.
nonisolated struct DepthFusionSettings: Sendable {
    /// Espessura da faixa de profundidade mantida a partir do ponto mais próximo (metros).
    var foregroundBand: Float = 0.25
    /// Profundidade máxima considerada (o TrueDepth perde precisão além de ~1 m).
    var maxDepth: Float = 1.2
    /// Usa 1 pixel a cada `icpStride` no alinhamento (a fusão usa todos).
    var icpStride = 2
    /// ICP quadro a quadro (grosso → fino).
    var icp = PointToPlaneICP.Parameters()
    /// Raios do refinamento contra o modelo acumulado.
    var refineDistances: [Float] = [0.01, 0.005]
    /// Qualidade mínima para aceitar o alinhamento de um quadro.
    var maxRMSE: Float = 0.004
    var minInlierFraction: Float = 0.3
    /// Resolução do modelo acumulado usado no refinamento (metros).
    var modelVoxel: Float = 0.002
    /// Limite de voxels do TSDF (memória ≈ 24 bytes × voxels).
    var maxVoxels = 4_000_000
    var minVoxelSize: Float = 0.001
    /// Mantém só a maior parte conectada (remove respingos soltos).
    var keepLargestPart = true
    /// Remove a distorção da lente das fotos (calibração gravada no HEIC) antes de usar a projeção pinhole.
    var correctLensDistortion = true
}

/// Resultado da reconstrução.
nonisolated struct DepthFusionResult: Sendable {
    /// Malha final: Y para cima, base centrada na origem, em metros.
    var mesh: ScanMesh
    /// Malha no referencial da câmera do primeiro quadro aceito (antes de pôr em pé).
    var worldMesh: ScanMesh
    /// Pose de cada quadro (câmera → mundo); `nil` = quadro descartado.
    var poses: [simd_float4x4?]
    /// Transformação do referencial do primeiro quadro para o da malha final.
    var outputTransform: simd_float4x4
    var registeredCount: Int { poses.compactMap { $0 }.count }
    var messages: [String]
}

nonisolated enum DepthFusionError: LocalizedError {
    case noDepthPhotos
    case tooFewFrames(Int)
    case emptyMesh

    var errorDescription: String? {
        switch self {
        case .noDepthPhotos:
            return "As fotos não têm mapa de profundidade. Capture no modo TrueDepth (câmera frontal) ou use o Mac."
        case .tooFewFrames(let n):
            return "Só \(n) foto(s) puderam ser alinhadas. Gire o objeto mais devagar, mantenha-o a 30–50 cm da câmera e tire mais fotos."
        case .emptyMesh:
            return "Não foi possível formar uma superfície com as fotos. Tente com mais luz e o objeto mais perto da câmera."
        }
    }
}

/// Reconstrução 3D 100% local a partir de mapas de profundidade (TrueDepth), sem a
/// `PhotogrammetrySession` (que exige LiDAR no iPhone):
///
/// 1. isola o objeto mais próximo em cada quadro (faixa de profundidade);
/// 2. alinha cada quadro ao anterior com ICP ponto-a-plano e refina contra o modelo acumulado
///    (reduz a deriva e fecha a volta quando o objeto gira 360°);
/// 3. funde todos os quadros num volume TSDF;
/// 4. extrai a malha com cor por vértice, remove fragmentos e põe o modelo em pé
///    (gravidade medida ou orientação EXIF da foto).
///
/// Os quadros são carregados duas vezes (alinhamento e fusão) para não manter todos na memória.
nonisolated enum DepthFusionPipeline {

    typealias FrameLoader = (Int) throws -> DepthFrame?
    typealias Progress = (Double, String) -> Void

    static func run(frameCount: Int, name: String, settings: DepthFusionSettings = DepthFusionSettings(),
                    load: FrameLoader, progress: Progress = { _, _ in }) throws -> DepthFusionResult {
        var messages: [String] = []

        // 1–2. Alinhamento
        let registration = try register(frameCount: frameCount, settings: settings, load: load) { i in
            progress(0.5 * Double(i + 1) / Double(max(1, frameCount)), "Alinhando fotos (\(i + 1) de \(frameCount))")
        }
        let accepted = registration.poses.compactMap { $0 }.count
        guard accepted >= 3 else { throw DepthFusionError.tooFewFrames(accepted) }
        let skipped = registration.loadedCount - accepted
        if skipped > 0 {
            messages.append("\(skipped) foto(s) não se encaixaram e foram ignoradas.")
        }
        if registration.segmentCount > 1 {
            messages.append("O rastreamento se perdeu \(registration.segmentCount - 1) vez(es) (movimento rápido entre fotos); foi usado o trecho mais longo.")
        }

        // 3. Fusão
        guard let bounds = robustBounds(registration.model.points, padding: 0.01) else { throw DepthFusionError.emptyMesh }
        var volume = TSDFVolume.fitting(min: bounds.min, max: bounds.max, maxVoxels: settings.maxVoxels,
                                        minVoxelSize: settings.minVoxelSize)
        var fused = 0
        for (i, pose) in registration.poses.enumerated() {
            try Task.checkCancellation()
            guard let pose, var frame = try load(i) else { continue }
            frame.isolateForeground(band: settings.foregroundBand, maxDepth: settings.maxDepth)
            volume.integrate(frame, cameraToWorld: pose)
            fused += 1
            progress(0.5 + 0.4 * Double(fused) / Double(accepted), "Fundindo profundidade (\(fused) de \(accepted))")
        }

        // 4. Malha
        progress(0.92, "Gerando malha")
        try Task.checkCancellation()
        var worldMesh = volume.extractMesh(name: name)
        if settings.keepLargestPart { worldMesh = worldMesh.largestConnectedComponent() }
        guard worldMesh.triangles.count >= 4 else { throw DepthFusionError.emptyMesh }

        progress(0.97, "Colocando em pé")
        let orientation = outputTransform(mesh: worldMesh, poses: registration.poses,
                                          gravity: registration.gravity, imageUp: registration.imageUp)
        messages.append(orientation.message)
        var mesh = worldMesh
        mesh.apply(transform: orientation.transform)
        let shift = floorShift(mesh)
        mesh.positions = mesh.positions.map { $0 - shift }
        var transform = orientation.transform
        transform.columns.3 -= SIMD4(shift, 0)
        messages.append(String(format: "%d fotos alinhadas, voxel de %.1f mm.", accepted, volume.voxelSize * 1000))
        return DepthFusionResult(mesh: mesh, worldMesh: worldMesh, poses: registration.poses,
                                 outputTransform: transform, messages: messages)
    }

    // MARK: - Alinhamento

    struct Registration {
        var poses: [simd_float4x4?]
        var gravity: [SIMD3<Float>?]
        var imageUp: [SIMD2<Float>]
        var model: PointCloud
        /// Quadros com objeto visível (alinhados ou não).
        var loadedCount: Int
        /// Quantas vezes o rastreamento se perdeu e recomeçou.
        var segmentCount: Int
    }

    /// Trecho contínuo de quadros alinhados entre si (o mundo é a câmera do primeiro quadro do trecho).
    private struct Segment {
        var poses: [Int: simd_float4x4] = [:]
        var model: VoxelAccumulator
        var previous: (cloud: PointCloud, pose: simd_float4x4)
        var velocity = matrix_identity_float4x4
        var consecutiveFailures = 0
    }

    /// Alinha os quadros em sequência. Quando o rastreamento se perde (movimento brusco entre fotos),
    /// começa um novo trecho a partir do quadro atual; no fim fica o trecho com mais quadros.
    static func register(frameCount: Int, settings: DepthFusionSettings, load: FrameLoader,
                         progress: (Int) -> Void = { _ in }) throws -> Registration {
        var gravity = [SIMD3<Float>?](repeating: nil, count: frameCount)
        var imageUp = [SIMD2<Float>](repeating: SIMD2(0, -1), count: frameCount)
        var segments: [Segment] = []
        var loaded = 0

        for i in 0..<frameCount {
            try Task.checkCancellation()
            defer { progress(i) }
            guard var frame = try load(i),
                  frame.isolateForeground(band: settings.foregroundBand, maxDepth: settings.maxDepth) != nil else { continue }
            let cloud = frame.pointCloud(stride: settings.icpStride)
            guard cloud.count >= 200 else { continue }
            loaded += 1
            gravity[i] = frame.gravity
            imageUp[i] = frame.imageUp

            func startSegment() {
                var model = VoxelAccumulator(voxelSize: settings.modelVoxel)
                model.add(cloud)
                segments.append(Segment(poses: [i: matrix_identity_float4x4], model: model,
                                        previous: (cloud, matrix_identity_float4x4)))
            }
            guard var segment = segments.popLast() else {
                startSegment()
                continue
            }

            if let pose = align(cloud, to: segment, settings: settings) {
                segment.poses[i] = pose
                segment.velocity = segment.previous.pose.rigidInverse * pose
                segment.model.add(cloud.transformed(by: pose))
                segment.previous = (cloud, pose)
                segment.consecutiveFailures = 0
                segments.append(segment)
            } else {
                // Uma foto ruim isolada é só ignorada; com o rastreamento perdido de vez (ou num trecho
                // ainda curto), recomeça a partir desta foto.
                segment.consecutiveFailures += 1
                let lost = segment.consecutiveFailures >= 2 || segment.poses.count < 3
                segments.append(segment)
                if lost { startSegment() }
            }
        }

        var poses = [simd_float4x4?](repeating: nil, count: frameCount)
        let best = segments.max { $0.poses.count < $1.poses.count }
        for (i, pose) in best?.poses ?? [:] { poses[i] = pose }
        return Registration(poses: poses, gravity: gravity, imageUp: imageUp,
                            model: best?.model.cloud() ?? PointCloud(), loadedCount: loaded,
                            segmentCount: segments.count)
    }

    /// Pose (câmera → mundo do trecho) do quadro, ou `nil` se não encaixar.
    private static func align(_ cloud: PointCloud, to segment: Segment, settings: DepthFusionSettings) -> simd_float4x4? {
        let prev = segment.previous
        // Palpites: "mesmo movimento do passo anterior", "parado" e "centros alinhados"
        var guesses = [segment.velocity]
        if !isIdentity(segment.velocity) { guesses.append(matrix_identity_float4x4) }
        if let a = centroid(cloud.points), let b = centroid(prev.cloud.points) {
            var shift = matrix_identity_float4x4
            shift.columns.3 = SIMD4(b - a, 1)
            guesses.append(shift)
        }
        let target = ICPTarget(cloud: prev.cloud, distances: settings.icp.maxDistances)
        let candidates = guesses.compactMap { PointToPlaneICP.align(source: cloud, target: target, initial: $0, parameters: settings.icp) }
        var pose: simd_float4x4?
        if let best = candidates.max(by: { score($0, settings) < score($1, settings) }), isAcceptable(best, settings) {
            pose = prev.pose * best.transform
        }

        // Refinamento contra o modelo acumulado (em coordenadas do mundo). Se o quadro a quadro falhou,
        // ainda tenta direto contra o modelo (grosso → fino), a partir do movimento previsto.
        let distances = pose == nil ? settings.icp.maxDistances : settings.refineDistances
        let modelTarget = ICPTarget(cloud: segment.model.cloud(), distances: distances)
        let start = pose ?? prev.pose * segment.velocity
        if let refined = PointToPlaneICP.align(source: cloud, target: modelTarget, initial: start, parameters: settings.icp),
           isAcceptable(refined, settings) {
            pose = refined.transform
        }
        return pose
    }

    private static func centroid(_ points: [SIMD3<Float>]) -> SIMD3<Float>? {
        points.isEmpty ? nil : points.reduce(.zero, +) / Float(points.count)
    }

    private static func score(_ r: PointToPlaneICP.Result, _ s: DepthFusionSettings) -> Float {
        r.inlierFraction * (1 - min(1, r.rmse / s.maxRMSE) * 0.5)
    }

    private static func isAcceptable(_ r: PointToPlaneICP.Result, _ s: DepthFusionSettings) -> Bool {
        r.inlierFraction >= s.minInlierFraction && r.rmse <= s.maxRMSE
    }

    private static func isIdentity(_ m: simd_float4x4) -> Bool {
        let d = m - matrix_identity_float4x4
        return [d.columns.0, d.columns.1, d.columns.2, d.columns.3].allSatisfy { simd_reduce_max(simd_abs($0)) < 1e-6 }
    }

    /// Caixa que contém quase todos os pontos (ignora 0,5% de cada lado por eixo), com folga.
    static func robustBounds(_ points: [SIMD3<Float>], padding: Float) -> (min: SIMD3<Float>, max: SIMD3<Float>)? {
        guard points.count >= 10 else { return nil }
        var lo = SIMD3<Float>.zero, hi = SIMD3<Float>.zero
        for axis in 0..<3 {
            let values = points.map { $0[axis] }.sorted()
            let cut = values.count / 200
            lo[axis] = values[cut] - padding
            hi[axis] = values[values.count - 1 - cut] + padding
        }
        return (lo, hi)
    }

    // MARK: - Orientação

    /// Rotação que deixa o modelo em pé e com a frente (o lado visto na primeira foto) voltada para +Z.
    static func outputTransform(mesh: ScanMesh, poses: [simd_float4x4?], gravity: [SIMD3<Float>?],
                                imageUp: [SIMD2<Float>]) -> (transform: simd_float4x4, message: String) {
        var rotation: simd_quatf?
        var message = ""

        // Com o aparelho em movimento, as poses + a gravidade dizem onde é "para cima"
        var rotations: [simd_quatf] = [], translations: [SIMD3<Float>] = [], vectors: [SIMD3<Float>] = []
        for (i, pose) in poses.enumerated() {
            guard let pose, let g = gravity[i], simd_length(g) > 0.1 else { continue }
            rotations.append(simd_quatf(pose.upperLeft3x3))
            translations.append(pose.translation)
            vectors.append(simd_normalize(g))
        }
        if vectors.count >= 5 {
            let mean = simd_normalize(vectors.reduce(.zero, +))
            let moved = vectors.contains { simd_dot($0, mean) < cos(Float(10) * .pi / 180) }
            if moved, let result = UprightEstimator.estimate(rotations: rotations, translations: translations, gravity: vectors) {
                rotation = result.rotation
                message = "Modelo colocado em pé pela gravidade medida em \(result.cameraCount) fotos."
            }
        }
        // Aparelho parado (objeto girando): o "para cima" é o da primeira foto, pela orientação EXIF
        if rotation == nil, let first = poses.firstIndex(where: { $0 != nil }), let pose = poses[first] {
            let upCamera = SIMD3<Float>(imageUp[first].x, imageUp[first].y, 0)
            let up = simd_normalize(pose.upperLeft3x3 * upCamera)
            rotation = simd_quatf(from: up, to: SIMD3(0, 1, 0))
            message = "Modelo colocado em pé pela orientação da primeira foto."
        }
        let q = rotation ?? simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))

        // Gira em torno de Y para a primeira câmera ficar em +Z (o modelo "olha" para quem vê)
        var yaw: Float = 0
        if let first = poses.first(where: { $0 != nil }) ?? nil, !mesh.positions.isEmpty {
            let center = mesh.positions.reduce(.zero, +) / Float(mesh.positions.count)
            let toCamera = q.act(first.translation - center)
            if toCamera.x * toCamera.x + toCamera.z * toCamera.z > 1e-8 { yaw = atan2(toCamera.x, toCamera.z) }
        }
        let total = simd_quatf(angle: -yaw, axis: SIMD3(0, 1, 0)) * q
        return (simd_float4x4(total), message)
    }

    /// Deslocamento que põe o centro da base do modelo na origem.
    static func floorShift(_ mesh: ScanMesh) -> SIMD3<Float> {
        let b = mesh.bounds
        return SIMD3((b.min.x + b.max.x) / 2, b.min.y, (b.min.z + b.max.z) / 2)
    }
}

/// Nuvem acumulada com no máximo um ponto por voxel (média dos pontos e das normais que caem nele).
nonisolated struct VoxelAccumulator {
    let voxelSize: Float
    private var cells: [SIMD3<Int32>: Int] = [:]
    private var sums: [SIMD3<Float>] = []
    private var normalSums: [SIMD3<Float>] = []
    private var counts: [Float] = []
    private var boundaryCounts: [Float] = []

    init(voxelSize: Float) { self.voxelSize = voxelSize }

    var count: Int { sums.count }

    mutating func add(_ cloud: PointCloud) {
        let hasNormals = cloud.hasNormals
        let hasBoundary = cloud.isBoundary.count == cloud.count
        for (i, p) in cloud.points.enumerated() {
            let c = (p / voxelSize).rounded(.down)
            let key = SIMD3(Int32(clamping: Int(c.x)), Int32(clamping: Int(c.y)), Int32(clamping: Int(c.z)))
            let n = hasNormals ? cloud.normals[i] : .zero
            let b: Float = hasBoundary && cloud.isBoundary[i] ? 1 : 0
            if let slot = cells[key] {
                sums[slot] += p
                normalSums[slot] += n
                counts[slot] += 1
                boundaryCounts[slot] += b
            } else {
                cells[key] = sums.count
                sums.append(p)
                normalSums.append(n)
                counts.append(1)
                boundaryCounts.append(b)
            }
        }
    }

    func cloud() -> PointCloud {
        var out = PointCloud()
        out.points.reserveCapacity(sums.count)
        out.normals.reserveCapacity(sums.count)
        for i in sums.indices {
            let len = simd_length(normalSums[i])
            guard len > 1e-6 else { continue } // normais opostas se anularam: ponto ambíguo
            out.points.append(sums[i] / counts[i])
            out.normals.append(normalSums[i] / len)
            // Borda do modelo: a maioria das medidas que caíram aqui eram bordas
            out.isBoundary.append(boundaryCounts[i] * 2 > counts[i])
        }
        return out
    }
}
