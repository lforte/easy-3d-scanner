import Foundation
import simd

/// Partes conectadas da malha ("ilhas"), usadas para remover fragmentos soltos.
///
/// Importante: os modelos da fotogrametria repetem o mesmo vértice nas emendas da textura
/// (mesma posição, coordenadas UV diferentes). Se a conexão fosse feita só pelos índices,
/// o próprio objeto apareceria quebrado em dezenas de pedaços. Por isso os vértices são
/// "soldados" pela posição antes de agrupar os triângulos.
nonisolated extension ScanMesh {

    /// Índices de triângulos de cada parte conectada, da maior para a menor.
    func connectedComponents() -> [[Int]] {
        guard !triangles.isEmpty else { return [] }
        let weld = weldedVertexIDs()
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
            let a = weld[Int(t.x)], b = weld[Int(t.y)], c = weld[Int(t.z)]
            union(a, b)
            union(b, c)
        }
        var groups: [Int: [Int]] = [:]
        for (i, t) in triangles.enumerated() {
            groups[find(weld[Int(t.x)]), default: []].append(i)
        }
        return groups.values.sorted { $0.count > $1.count }
    }

    /// Mantém apenas a maior parte conectada (remove "sujeira" solta ao redor do objeto).
    func largestConnectedComponent() -> ScanMesh {
        guard let biggest = connectedComponents().first else { return self }
        return keepingTriangles(biggest)
    }

    /// Mantém só a parte conectada mais perto de um ponto (o objeto que o usuário tocou).
    func component(near point: SIMD3<Float>) -> ScanMesh {
        var best: (distance: Float, part: [Int])?
        for part in connectedComponents() {
            for i in part {
                let t = triangles[i]
                let center = (positions[Int(t.x)] + positions[Int(t.y)] + positions[Int(t.z)]) / 3
                let d = simd_distance_squared(center, point)
                if d < best?.distance ?? .infinity { best = (d, part) }
            }
        }
        return best.map { keepingTriangles($0.part) } ?? self
    }

    /// Cópia com outro nome (usado no nome dos arquivos exportados).
    func renamed(_ newName: String) -> ScanMesh {
        var m = self
        m.name = newName
        return m
    }

    /// Nova malha só com os triângulos informados.
    func keepingTriangles<S: Sequence>(_ indices: S) -> ScanMesh where S.Element == Int {
        compacted(triangles: indices.sorted().map { triangles[$0] })
    }

    /// Nova malha sem os triângulos informados.
    func removingTriangles(_ indices: Set<Int>) -> ScanMesh {
        compacted(triangles: triangles.indices.filter { !indices.contains($0) }.map { triangles[$0] })
    }

    /// Para cada vértice, o índice do primeiro vértice na mesma posição (com tolerância de
    /// 1 milionésimo do tamanho do objeto).
    func weldedVertexIDs() -> [Int] {
        let b = bounds
        let tolerance = max(simd_length(b.max - b.min) * 1e-6, 1e-9)
        var first: [SIMD3<Int32>: Int] = [:]
        first.reserveCapacity(positions.count)
        return positions.indices.map { i in
            let p = positions[i]
            let key = SIMD3<Int32>(Int32(clamping: Int((p.x / tolerance).rounded())),
                                   Int32(clamping: Int((p.y / tolerance).rounded())),
                                   Int32(clamping: Int((p.z / tolerance).rounded())))
            if let existing = first[key] { return existing }
            first[key] = i
            return i
        }
    }
}
