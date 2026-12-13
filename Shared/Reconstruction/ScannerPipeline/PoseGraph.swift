import Foundation
import simd

/// Ligação entre duas fotos do grafo de poses: pares de pontos que devem coincidir.
///
/// `pointsJ[k]` (no referencial da câmera `j`) corresponde a `pointsI[k]` com normal `normalsI[k]`
/// (no referencial da câmera `i`). Os pares vêm do ICP (ponto-a-plano) e dos pontos de interesse
/// casados (ponto-a-ponto, `normalsI[k] == .zero`).
nonisolated struct PoseGraphEdge: Sendable {
    var i: Int
    var j: Int
    /// Leva a câmera `j` para a câmera `i` (medida pelo alinhamento do par).
    var relative: simd_float4x4
    var pointsI: [SIMD3<Float>]
    var normalsI: [SIMD3<Float>]
    var pointsJ: [SIMD3<Float>]
    /// Ligação entre fotos vizinhas na sequência (confiável) ou fechamento de laço (pode ser falso).
    var isSequential: Bool
    var weight: Float = 1
    /// Pares do ICP (`true`) ou dos pontos de interesse. A decisão de remover um laço falso usa só os
    /// do ICP (mais precisos); os pontos de interesse da mesma ligação saem junto.
    var isICP = true
}

/// Otimização global das poses (o "cloud alignment" do 3D Scanner App, no estilo de Choi, Zhou e
/// Koltun, 2015): ajusta todas as poses ao mesmo tempo para que os pares de pontos de todas as
/// ligações coincidam, espalhando a deriva acumulada e fechando os laços.
///
/// Gauss-Newton com perturbação à esquerda (T ← exp(ξ)·T) e peso de Huber; a primeira pose fica
/// fixa. Ligações de laço que continuam com erro alto depois da otimização são removidas e a
/// otimização é refeita (laços falsos entortariam o modelo inteiro).
nonisolated enum PoseGraphOptimizer {

    struct Parameters: Sendable {
        var iterations = 12
        /// Escala do Huber (metros).
        var huber: Float = 0.004
        /// Erro RMS acima do qual uma ligação de laço é considerada falsa.
        var maxLoopRMSE: Float = 0.006
        /// Idem para ligações sequenciais.
        var maxSequentialRMSE: Float = 0.006
        /// Acima disso a ligação sai mesmo que seja a única a ligar duas partes: as fotos do lado
        /// menor são descartadas (melhor um buraco do que um rosto duplicado).
        var maxBridgeRMSE: Float = 0.012
        var pruneRounds = 3
    }

    struct Report: Sendable {
        var initialRMSE: Float
        var finalRMSE: Float
        /// Ligações removidas por erro alto (laços falsos ou ICP que caiu num mínimo local).
        var removedLoops: Int
        var keptLoops: Int
        /// Fotos mantidas (maior parte que continua ligada depois da poda).
        var kept: [Bool]
    }

    /// Otimiza `poses` (câmera → mundo) no lugar. `fixed` é o índice da pose mantida parada.
    static func optimize(poses: inout [simd_float4x4], edges input: [PoseGraphEdge], fixed: Int = 0,
                         parameters p: Parameters = Parameters()) -> Report {
        var edges = input
        var fixed = fixed
        var kept = [Bool](repeating: true, count: poses.count)
        let initial = rmse(poses: poses, edges: edges)
        var removed = 0
        for round in 0...p.pruneRounds {
            solve(poses: &poses, edges: edges, fixed: fixed, parameters: p)
            guard round < p.pruneRounds else { break }
            // Ligações com erro alto, da pior para a melhor. Uma ligação sequencial também pode estar
            // errada (o ICP cai num mínimo local). Uma ligação que separaria o grafo só sai se o erro
            // for claramente de ligação errada (`maxBridgeRMSE`).
            let ranked = edges.indices
                .filter { edges[$0].isICP }
                .map { (index: $0, error: edgeRMSE(edges[$0], poses: poses)) }
                .filter { $0.error > (edges[$0.index].isSequential ? p.maxSequentialRMSE : p.maxLoopRMSE) }
                .sorted { $0.error > $1.error }
            var bad = Set<SIMD2<Int32>>()
            for r in ranked {
                let e = edges[r.index]
                let key = SIMD2(Int32(e.i), Int32(e.j))
                if r.error > p.maxBridgeRMSE || componentCount(kept: kept, edges: edges, removing: bad.union([key])) == 1 {
                    bad.insert(key)
                }
            }
            guard !bad.isEmpty else { break }
            removed += bad.count
            edges.removeAll { bad.contains(SIMD2(Int32($0.i), Int32($0.j))) }
            // Fica só com a maior parte ainda ligada
            let labels = componentLabels(kept: kept, edges: edges)
            var sizes = [Int: Int]()
            for v in kept.indices where kept[v] { sizes[labels[v], default: 0] += 1 }
            if sizes.count > 1, let main = sizes.max(by: { $0.value < $1.value })?.key {
                for v in kept.indices where kept[v] && labels[v] != main { kept[v] = false }
                edges.removeAll { !kept[$0.i] || !kept[$0.j] }
                if !kept[fixed], let f = kept.firstIndex(of: true) { fixed = f }
            }
        }
        return Report(initialRMSE: initial, finalRMSE: rmse(poses: poses, edges: edges),
                      removedLoops: removed, keptLoops: edges.filter { !$0.isSequential && $0.isICP }.count, kept: kept)
    }

    private static func solve(poses: inout [simd_float4x4], edges: [PoseGraphEdge], fixed: Int, parameters p: Parameters) {
        let n = poses.count
        let dim = 6 * n
        guard n > 1 else { return }
        for _ in 0..<p.iterations {
            var h = [Double](repeating: 0, count: dim * dim)
            var g = [Double](repeating: 0, count: dim)
            for e in edges {
                let ti = poses[e.i], tj = poses[e.j]
                let ri = ti.upperLeft3x3
                for k in e.pointsJ.indices {
                    let a = tj.transformPoint(e.pointsJ[k])
                    let b = ti.transformPoint(e.pointsI[k])
                    let nLocal = e.normalsI[k]
                    if nLocal == .zero {
                        // Ponto-a-ponto: 3 resíduos (um por eixo)
                        let d = a - b
                        for axis in 0..<3 {
                            var u = SIMD3<Float>.zero
                            u[axis] = 1
                            accumulate(r: d[axis], jI: rowFor(point: b, normal: u, sign: -1, extra: .zero),
                                       jJ: rowFor(point: a, normal: u, sign: 1, extra: .zero),
                                       i: e.i, j: e.j, weight: e.weight, huber: p.huber, h: &h, g: &g, dim: dim)
                        }
                    } else {
                        // Ponto-a-plano: r = n·(a − b), com n girando junto com a câmera i
                        let nw = ri * nLocal
                        let r = simd_dot(nw, a - b)
                        // d r / d ω_i = −(b × n) + n × (a − b);  d r / d v_i = −n
                        let extra = simd_cross(nw, a - b)
                        accumulate(r: r, jI: rowFor(point: b, normal: nw, sign: -1, extra: extra),
                                   jJ: rowFor(point: a, normal: nw, sign: 1, extra: .zero),
                                   i: e.i, j: e.j, weight: e.weight, huber: p.huber, h: &h, g: &g, dim: dim)
                    }
                }
            }
            // Fixa a pose de referência (gauge) e regulariza levemente
            for a in 0..<dim { h[a * dim + a] += 1e-6 }
            for a in 0..<6 { h[(6 * fixed + a) * dim + 6 * fixed + a] += 1e9 }
            guard let x = Cholesky.solve(h, g.map { -$0 }, n: dim) else { return }
            var maxStep: Double = 0
            for v in 0..<n {
                let omega = SIMD3<Float>(Float(x[6 * v]), Float(x[6 * v + 1]), Float(x[6 * v + 2]))
                let t = SIMD3<Float>(Float(x[6 * v + 3]), Float(x[6 * v + 4]), Float(x[6 * v + 5]))
                let angle = simd_length(omega)
                let r = angle > 1e-12 ? simd_float3x3(simd_quatf(angle: angle, axis: omega / angle)) : matrix_identity_float3x3
                poses[v] = orthonormalized(simd_float4x4(rotation: r, translation: t) * poses[v])
                maxStep = max(maxStep, Double(angle), Double(simd_length(t)))
            }
            if maxStep < 1e-6 { break }
        }
    }

    /// Linha do jacobiano [dω, dv] de um resíduo n·(±p) em relação a uma pose.
    @inline(__always) private static func rowFor(point: SIMD3<Float>, normal: SIMD3<Float>, sign: Float,
                                                 extra: SIMD3<Float>) -> [Double] {
        let c = simd_cross(point, normal) * sign + extra
        let n = normal * sign
        return [Double(c.x), Double(c.y), Double(c.z), Double(n.x), Double(n.y), Double(n.z)]
    }

    @inline(__always) private static func accumulate(r: Float, jI: [Double], jJ: [Double], i: Int, j: Int, weight: Float,
                                                     huber: Float, h: inout [Double], g: inout [Double], dim: Int) {
        let ar = abs(r)
        let w = Double(weight) * (ar <= huber ? 1 : Double(huber / ar))
        let blocks = [(i, jI), (j, jJ)]
        for (na, ja) in blocks {
            for a in 0..<6 {
                g[6 * na + a] += w * ja[a] * Double(r)
                for (nb, jb) in blocks {
                    let row = (6 * na + a) * dim + 6 * nb
                    for b in 0..<6 { h[row + b] += w * ja[a] * jb[b] }
                }
            }
        }
    }

    /// Rótulo da parte conectada de cada foto mantida (só ligações do ICP).
    static func componentLabels(kept: [Bool], edges: [PoseGraphEdge], removing: Set<SIMD2<Int32>> = []) -> [Int] {
        var parent = Array(0..<kept.count)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        for e in edges where e.isICP && kept[e.i] && kept[e.j] && !removing.contains(SIMD2(Int32(e.i), Int32(e.j))) {
            let a = find(e.i), b = find(e.j)
            if a != b { parent[a] = b }
        }
        return kept.indices.map { find($0) }
    }

    /// Quantas partes desligadas as fotos mantidas formam sem as ligações `removing`.
    static func componentCount(kept: [Bool], edges: [PoseGraphEdge], removing: Set<SIMD2<Int32>>) -> Int {
        let labels = componentLabels(kept: kept, edges: edges, removing: removing)
        return Set(kept.indices.filter { kept[$0] }.map { labels[$0] }).count
    }

    /// Erro RMS de uma ligação com as poses atuais (metros).
    static func edgeRMSE(_ e: PoseGraphEdge, poses: [simd_float4x4]) -> Float {
        var sum: Float = 0
        var count = 0
        for k in e.pointsJ.indices {
            let a = poses[e.j].transformPoint(e.pointsJ[k]), b = poses[e.i].transformPoint(e.pointsI[k])
            let n = e.normalsI[k]
            if n == .zero {
                sum += simd_distance_squared(a, b)
            } else {
                let d = simd_dot(poses[e.i].upperLeft3x3 * n, a - b)
                sum += d * d
            }
            count += 1
        }
        return count > 0 ? (sum / Float(count)).squareRoot() : 0
    }

    /// Erro RMS das ligações do ICP (metros).
    static func rmse(poses: [simd_float4x4], edges: [PoseGraphEdge]) -> Float {
        let values = edges.filter(\.isICP).map { edgeRMSE($0, poses: poses) }
        guard !values.isEmpty else { return 0 }
        return (values.map { $0 * $0 }.reduce(0, +) / Float(values.count)).squareRoot()
    }

    /// Remove o acúmulo de erro numérico na rotação.
    static func orthonormalized(_ m: simd_float4x4) -> simd_float4x4 {
        let q = simd_quatf(m.upperLeft3x3).normalized
        return simd_float4x4(rotation: simd_float3x3(q), translation: m.translation)
    }
}

/// Resolve sistemas simétricos positivos definidos (decomposição de Cholesky).
nonisolated enum Cholesky {
    static func solve(_ a: [Double], _ b: [Double], n: Int) -> [Double]? {
        var l = a
        for j in 0..<n {
            var d = l[j * n + j]
            for k in 0..<j { d -= l[j * n + k] * l[j * n + k] }
            guard d > 1e-18 else { return nil }
            let djj = d.squareRoot()
            l[j * n + j] = djj
            let inv = 1 / djj
            // Coluna j abaixo da diagonal (linhas independentes)
            l.withUnsafeMutableBufferPointer { buf in
                nonisolated(unsafe) let m = buf
                let rows = n - j - 1
                let chunks = rows > 256 ? 8 : 1
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    let lo = j + 1 + rows * c / chunks, hi = j + 1 + rows * (c + 1) / chunks
                    for i in lo..<hi {
                        var s = m[i * n + j]
                        for k in 0..<j { s -= m[i * n + k] * m[j * n + k] }
                        m[i * n + j] = s * inv
                    }
                }
            }
        }
        // L·y = b
        var y = b
        for i in 0..<n {
            var s = y[i]
            for k in 0..<i { s -= l[i * n + k] * y[k] }
            y[i] = s / l[i * n + i]
        }
        // Lᵀ·x = y
        var x = y
        for i in stride(from: n - 1, through: 0, by: -1) {
            var s = x[i]
            for k in (i + 1)..<max(i + 1, n) { s -= l[k * n + i] * x[k] }
            x[i] = s / l[i * n + i]
        }
        return x
    }
}
