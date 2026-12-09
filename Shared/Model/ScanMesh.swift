import Foundation
import simd

/// Representação neutra de uma malha 3D (ou nuvem de pontos) usada em todo o app.
///
/// Todos os modos de escaneamento (fotogrametria, TrueDepth, LiDAR, turntable)
/// convergem para este tipo, e todos os exportadores partem dele.
/// Unidade: metros. Sistema de coordenadas: Y para cima (mesmo do ARKit/RealityKit).
nonisolated struct ScanMesh: Sendable {
    /// Nome do objeto (usado nos arquivos exportados).
    var name: String
    /// Posições dos vértices.
    var positions: [SIMD3<Float>]
    /// Normais por vértice (vazio ou mesmo tamanho de `positions`).
    var normals: [SIMD3<Float>]
    /// Cores por vértice em RGB 0...1 (vazio ou mesmo tamanho de `positions`).
    var colors: [SIMD3<Float>]
    /// Coordenadas de textura por vértice (vazio ou mesmo tamanho de `positions`).
    var uvs: [SIMD2<Float>]
    /// Triângulos (índices nos vértices). Vazio = nuvem de pontos.
    var triangles: [SIMD3<UInt32>]
    /// Imagem PNG/JPG com a textura difusa, quando existir.
    var textureURL: URL?

    init(name: String = "scan",
         positions: [SIMD3<Float>] = [],
         normals: [SIMD3<Float>] = [],
         colors: [SIMD3<Float>] = [],
         uvs: [SIMD2<Float>] = [],
         triangles: [SIMD3<UInt32>] = [],
         textureURL: URL? = nil) {
        self.name = name
        self.positions = positions
        self.normals = normals
        self.colors = colors
        self.uvs = uvs
        self.triangles = triangles
        self.textureURL = textureURL
    }

    // MARK: - Propriedades de conveniência

    var isPointCloud: Bool { triangles.isEmpty }
    var hasNormals: Bool { !normals.isEmpty && normals.count == positions.count }
    var hasColors: Bool { !colors.isEmpty && colors.count == positions.count }
    var hasUVs: Bool { !uvs.isEmpty && uvs.count == positions.count }
    var hasTexture: Bool { hasUVs && textureURL != nil }

    /// Caixa delimitadora alinhada aos eixos (min, max).
    var bounds: (min: SIMD3<Float>, max: SIMD3<Float>) {
        guard var lo = positions.first else { return (.zero, .zero) }
        var hi = lo
        for p in positions {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return (lo, hi)
    }

    /// Dimensões do objeto em metros.
    var size: SIMD3<Float> {
        let b = bounds
        return b.max - b.min
    }

    // MARK: - Operações geométricas

    /// Calcula normais suaves por vértice (média ponderada por área das faces).
    mutating func computeNormals() {
        guard !triangles.isEmpty else { return }
        var acc = [SIMD3<Float>](repeating: .zero, count: positions.count)
        for t in triangles {
            let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
            let n = simd_cross(b - a, c - a) // tamanho proporcional à área
            acc[Int(t.x)] += n
            acc[Int(t.y)] += n
            acc[Int(t.z)] += n
        }
        normals = acc.map { simd_length($0) > 0 ? simd_normalize($0) : SIMD3<Float>(0, 1, 0) }
    }

    /// Aplica uma transformação afim a posições e normais.
    mutating func apply(transform m: simd_float4x4) {
        positions = positions.map { p in
            let v = m * SIMD4<Float>(p, 1)
            return SIMD3<Float>(v.x, v.y, v.z)
        }
        if hasNormals {
            let nm = simd_float3x3(
                SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z)
            ).inverse.transpose
            normals = normals.map { simd_normalize(nm * $0) }
        }
    }

    /// Move o objeto para que o centro da base fique na origem (útil para impressão 3D e visualização).
    mutating func centerOnFloor() {
        let b = bounds
        let offset = SIMD3<Float>((b.min.x + b.max.x) / 2, b.min.y, (b.min.z + b.max.z) / 2)
        positions = positions.map { $0 - offset }
    }

    /// Remove triângulos cujos 3 vértices estejam abaixo de `height` (corte do piso)
    /// e descarta vértices que ficaram órfãos.
    func removingGeometry(below height: Float) -> ScanMesh {
        if isPointCloud {
            let keep = positions.indices.filter { positions[$0].y >= height }
            return subset(vertexIndices: keep, triangles: [])
        }
        let kept = triangles.filter { t in
            positions[Int(t.x)].y >= height || positions[Int(t.y)].y >= height || positions[Int(t.z)].y >= height
        }
        return compacted(triangles: kept)
    }

    /// Mantém apenas o maior componente conectado (remove "sujeira" solta ao redor do objeto).
    func largestConnectedComponent() -> ScanMesh {
        guard !triangles.isEmpty else { return self }
        // Union-Find sobre os vértices
        var parent = Array(0..<positions.count)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x {
                parent[x] = parent[parent[x]]
                x = parent[x]
            }
            return x
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[ra] = rb }
        }
        for t in triangles {
            union(Int(t.x), Int(t.y))
            union(Int(t.y), Int(t.z))
        }
        var count: [Int: Int] = [:]
        for t in triangles { count[find(Int(t.x)), default: 0] += 1 }
        guard let biggest = count.max(by: { $0.value < $1.value })?.key else { return self }
        let kept = triangles.filter { find(Int($0.x)) == biggest }
        return compacted(triangles: kept)
    }

    /// Recria a malha só com os vértices usados pelos triângulos informados.
    func compacted(triangles kept: [SIMD3<UInt32>]) -> ScanMesh {
        var remap = [Int32](repeating: -1, count: positions.count)
        var order: [Int] = []
        order.reserveCapacity(positions.count)
        for t in kept {
            for i in [Int(t.x), Int(t.y), Int(t.z)] where remap[i] < 0 {
                remap[i] = Int32(order.count)
                order.append(i)
            }
        }
        var out = subset(vertexIndices: order, triangles: [])
        out.triangles = kept.map {
            SIMD3<UInt32>(UInt32(remap[Int($0.x)]), UInt32(remap[Int($0.y)]), UInt32(remap[Int($0.z)]))
        }
        return out
    }

    private func subset(vertexIndices idx: [Int], triangles tris: [SIMD3<UInt32>]) -> ScanMesh {
        ScanMesh(name: name,
                 positions: idx.map { positions[$0] },
                 normals: hasNormals ? idx.map { normals[$0] } : [],
                 colors: hasColors ? idx.map { colors[$0] } : [],
                 uvs: hasUVs ? idx.map { uvs[$0] } : [],
                 triangles: tris,
                 textureURL: textureURL)
    }

    /// Junta várias malhas em uma só (ex.: vários `ARMeshAnchor` do LiDAR).
    static func merged(_ meshes: [ScanMesh], name: String) -> ScanMesh {
        var out = ScanMesh(name: name)
        let allNormals = meshes.allSatisfy { $0.hasNormals || $0.positions.isEmpty }
        let allColors = meshes.allSatisfy { $0.hasColors || $0.positions.isEmpty }
        for m in meshes {
            let base = UInt32(out.positions.count)
            out.positions += m.positions
            if allNormals { out.normals += m.normals }
            if allColors { out.colors += m.colors }
            out.triangles += m.triangles.map { $0 &+ SIMD3<UInt32>(repeating: base) }
        }
        return out
    }

    /// Cubo de 10 cm usado em testes e pré-visualizações.
    static func sampleCube(size s: Float = 0.1) -> ScanMesh {
        let h = s / 2
        let p: [SIMD3<Float>] = [
            [-h, -h, -h], [h, -h, -h], [h, h, -h], [-h, h, -h],
            [-h, -h, h], [h, -h, h], [h, h, h], [-h, h, h]
        ]
        let t: [SIMD3<UInt32>] = [
            [0, 2, 1], [0, 3, 2], [4, 5, 6], [4, 6, 7],
            [0, 1, 5], [0, 5, 4], [3, 7, 6], [3, 6, 2],
            [1, 2, 6], [1, 6, 5], [0, 4, 7], [0, 7, 3]
        ]
        let c = p.map { ($0 / s) + SIMD3<Float>(repeating: 0.5) }
        var m = ScanMesh(name: "cubo", positions: p, colors: c, triangles: t)
        m.computeNormals()
        return m
    }
}
