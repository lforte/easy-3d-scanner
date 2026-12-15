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
    /// Qualidade mínima para aceitar o alinhamento de um quadro.
    var maxRMSE: Float = 0.004
    var minInlierFraction: Float = 0.3
    /// Limite de voxels do TSDF (memória ≈ 24 bytes × voxels).
    var maxVoxels = 4_000_000
    var minVoxelSize: Float = 0.001
    /// Mantém só a maior parte conectada (remove respingos soltos).
    var keepLargestPart = true
    /// Remove a distorção da lente das fotos (calibração gravada no HEIC) antes de usar a projeção pinhole.
    var correctLensDistortion = true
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

/// Contas comuns às reconstruções por fusão de profundidade: caixa do volume e orientação final.
nonisolated enum DepthFusionSupport {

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
