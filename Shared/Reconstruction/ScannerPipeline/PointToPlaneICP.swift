import Foundation
import simd

/// Grade de hash espacial para buscar o vizinho mais próximo numa nuvem de pontos.
/// Cada célula tem o tamanho do raio de busca, então basta olhar as 27 células em volta.
/// Usa uma tabela hash própria (endereçamento aberto) em vez de `Dictionary`, que é bem mais lenta
/// nesse uso intenso (milhões de consultas por reconstrução).
nonisolated struct SpatialHashGrid: Sendable {
    let cellSize: Float
    let points: [SIMD3<Float>]
    /// Índices dos pontos ordenados por célula.
    private let order: [Int32]
    /// Tabela hash: chave da célula (`UInt64.max` = vazio) e faixa de `order` ocupada por ela.
    private let slotKeys: [UInt64]
    private let slotStart: [Int32]
    private let slotEnd: [Int32]
    private let mask: Int

    init(points: [SIMD3<Float>], cellSize: Float) {
        precondition(cellSize > 0)
        self.cellSize = cellSize
        self.points = points
        let keys = points.map { Self.pack(Self.cell($0, cellSize)) }
        let order = (0..<points.count).sorted { keys[$0] < keys[$1] }
        var unique = 0
        for (n, i) in order.enumerated() where n == 0 || keys[order[n - 1]] != keys[i] { unique += 1 }
        var capacity = 16
        while capacity < unique * 2 { capacity <<= 1 }
        var slotKeys = [UInt64](repeating: .max, count: capacity)
        var slotStart = [Int32](repeating: 0, count: capacity)
        var slotEnd = [Int32](repeating: 0, count: capacity)
        var n = 0
        while n < order.count {
            let key = keys[order[n]]
            var end = n + 1
            while end < order.count && keys[order[end]] == key { end += 1 }
            var h = Self.hash(key) & (capacity - 1)
            while slotKeys[h] != .max { h = (h + 1) & (capacity - 1) }
            slotKeys[h] = key
            slotStart[h] = Int32(n)
            slotEnd[h] = Int32(end)
            n = end
        }
        self.order = order.map { Int32($0) }
        self.slotKeys = slotKeys
        self.slotStart = slotStart
        self.slotEnd = slotEnd
        self.mask = capacity - 1
    }

    @inline(__always) private static func cell(_ p: SIMD3<Float>, _ size: Float) -> SIMD3<Int> {
        let c = (p / size).rounded(.down)
        return SIMD3(Int(c.x), Int(c.y), Int(c.z))
    }

    /// Junta as três coordenadas (21 bits cada) numa chave de 64 bits.
    @inline(__always) private static func pack(_ c: SIMD3<Int>) -> UInt64 {
        UInt64(truncatingIfNeeded: c.x & 0x1FFFFF) | UInt64(truncatingIfNeeded: c.y & 0x1FFFFF) << 21
            | UInt64(truncatingIfNeeded: c.z & 0x1FFFFF) << 42
    }

    @inline(__always) private static func hash(_ key: UInt64) -> Int {
        Int(truncatingIfNeeded: (key &* 0x9E37_79B9_7F4A_7C15) >> 29)
    }

    /// Ponto mais próximo de `p` a no máximo `radius` (que deve ser ≤ `cellSize`).
    func nearest(to p: SIMD3<Float>, within radius: Float) -> (index: Int, distanceSquared: Float)? {
        guard p.x.isFinite, p.y.isFinite, p.z.isFinite, abs(p.x) < 1e5, abs(p.y) < 1e5, abs(p.z) < 1e5 else { return nil }
        let c = Self.cell(p, cellSize)
        var best = -1
        var bestD2 = min(radius, cellSize) * min(radius, cellSize)
        for dz in -1...1 {
            for dy in -1...1 {
                for dx in -1...1 {
                    let key = Self.pack(SIMD3(c.x + dx, c.y + dy, c.z + dz))
                    var h = Self.hash(key) & mask
                    while slotKeys[h] != key {
                        if slotKeys[h] == .max { h = -1; break }
                        h = (h + 1) & mask
                    }
                    guard h >= 0 else { continue }
                    for o in Int(slotStart[h])..<Int(slotEnd[h]) {
                        let i = Int(order[o])
                        let d2 = simd_distance_squared(points[i], p)
                        if d2 < bestD2 {
                            bestD2 = d2
                            best = i
                        }
                    }
                }
            }
        }
        return best >= 0 ? (best, bestD2) : nil
    }
}

/// Alvo pronto para o ICP: nuvem com normais e uma grade de busca para cada raio usado.
nonisolated struct ICPTarget: Sendable {
    let cloud: PointCloud
    let grids: [SpatialHashGrid]

    init(cloud: PointCloud, distances: [Float]) {
        precondition(cloud.hasNormals, "O alvo do ICP ponto-a-plano precisa de normais")
        self.cloud = cloud
        self.grids = distances.map { SpatialHashGrid(points: cloud.points, cellSize: $0) }
    }

    var distances: [Float] { grids.map(\.cellSize) }
}

/// ICP ponto-a-plano (Chen & Medioni / Low 2004), como no `registration_icp` do Open3D usado pelo
/// repositório de referência Open3D_TrueDepth_registration, reescrito em Swift.
///
/// A cada iteração, cada ponto da origem é ligado ao ponto mais próximo do alvo e minimiza-se a soma
/// das distâncias ao plano tangente do alvo, linearizando a rotação (ângulos pequenos). A busca vai do
/// raio maior ao menor (grosso → fino), o que amplia a "bacia" de convergência.
nonisolated enum PointToPlaneICP {

    struct Parameters: Sendable {
        /// Raios de correspondência, do maior ao menor (metros), usados ao montar o `ICPTarget`.
        var maxDistances: [Float] = [0.04, 0.02, 0.01, 0.005]
        var iterationsPerLevel = 12
        /// Pontos da origem usados (amostra uniforme), para limitar o custo.
        var maxSamples = 4000
        /// Cosseno mínimo entre as normais de um par (rejeita frente × verso de superfícies finas).
        var normalAgreement: Float = 0.5
        var minCorrespondences = 30
    }

    struct Result: Sendable {
        /// Transformação que leva a origem até o alvo.
        var transform: simd_float4x4
        /// Erro RMS ponto-a-plano dos pares no raio mais fino (metros).
        var rmse: Float
        /// Fração dos pontos amostrados que encontraram par no raio mais fino.
        var inlierFraction: Float
        var correspondences: Int
    }

    /// - Parameter maxStartDistance: pula os raios de busca maiores que este (palpite inicial já bom:
    ///   os raios grandes deixam o alinhamento "escorregar" por superfícies lisas, como rosto e peito).
    static func align(source: PointCloud, target: ICPTarget,
                      initial: simd_float4x4 = matrix_identity_float4x4,
                      parameters: Parameters = Parameters(), maxStartDistance: Float = .infinity) -> Result? {
        guard !source.isEmpty, !target.grids.isEmpty else { return nil }
        let step = max(1, source.count / max(1, parameters.maxSamples))
        let samples = Array(Swift.stride(from: 0, to: source.count, by: step))
        let useNormals = source.hasNormals
        var transform = initial

        for (level, grid) in target.grids.enumerated() {
            let radius = grid.cellSize
            if radius > maxStartDistance && level < target.grids.count - 1 { continue }
            let isLast = level == target.grids.count - 1
            for _ in 0..<parameters.iterationsPerLevel {
                guard let system = buildSystem(source: source, samples: samples, target: target.cloud, grid: grid,
                                               radius: radius, transform: transform, useNormals: useNormals,
                                               normalAgreement: parameters.normalAgreement),
                      system.count >= parameters.minCorrespondences,
                      let x = LinearSolver.solve6(system.ata, system.rhs) else {
                    if isLast { return nil }
                    break
                }
                let omega = SIMD3(Float(x[0]), Float(x[1]), Float(x[2]))
                let t = SIMD3(Float(x[3]), Float(x[4]), Float(x[5]))
                let angle = simd_length(omega)
                let rotation = angle > 1e-12 ? simd_float3x3(simd_quatf(angle: angle, axis: omega / angle)) : matrix_identity_float3x3
                transform = simd_float4x4(rotation: rotation, translation: t) * transform
                if angle < 1e-5 && simd_length(t) < 1e-6 { break }
            }
        }

        // Estatísticas finais no raio mais fino
        let finest = target.grids[target.grids.count - 1]
        guard let final = buildSystem(source: source, samples: samples, target: target.cloud, grid: finest,
                                      radius: finest.cellSize, transform: transform, useNormals: useNormals,
                                      normalAgreement: parameters.normalAgreement),
              final.count >= parameters.minCorrespondences else { return nil }
        return Result(transform: transform,
                      rmse: Float((final.sumSquares / Double(final.count)).squareRoot()),
                      inlierFraction: Float(final.count) / Float(samples.count),
                      correspondences: final.count)
    }

    private struct NormalEquations {
        /// Linhas de JᵀWJ (só as 6 primeiras posições de cada SIMD8 são usadas).
        var rows = [SIMD8<Double>](repeating: .zero, count: 6)
        var atb = SIMD8<Double>.zero
        var sumSquares: Double = 0
        var count = 0

        var ata: [Double] { (0..<36).map { rows[$0 / 6][$0 % 6] } }
        var rhs: [Double] { (0..<6).map { atb[$0] } }
    }

    /// Monta as equações normais JᵀWJ·x = −JᵀWr, com J = [p × n, n] e peso de Huber.
    /// As amostras são divididas em blocos processados em paralelo e somados no fim.
    private static func buildSystem(source: PointCloud, samples: [Int], target: PointCloud, grid: SpatialHashGrid,
                                    radius: Float, transform: simd_float4x4, useNormals: Bool,
                                    normalAgreement: Float) -> NormalEquations? {
        let rotation = transform.upperLeft3x3
        let translation = transform.translation
        let huber = Double(radius) * 0.5
        let checkBoundary = target.isBoundary.count == target.count
        let chunks = min(8, max(1, samples.count / 256))
        var partials = [NormalEquations](repeating: NormalEquations(), count: chunks)
        partials.withUnsafeMutableBufferPointer { buffer in
            // Cada bloco escreve só na própria posição: sem disputa entre threads.
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                var eq = NormalEquations()
                let lo = samples.count * chunk / chunks, hi = samples.count * (chunk + 1) / chunks
                for s in lo..<hi {
                    let i = samples[s]
                    let p = rotation * source.points[i] + translation
                    guard let match = grid.nearest(to: p, within: radius) else { continue }
                    if checkBoundary && target.isBoundary[match.index] { continue }
                    let q = target.points[match.index]
                    let n = target.normals[match.index]
                    if useNormals, simd_dot(rotation * source.normals[i], n) < normalAgreement { continue }
                    let r = Double(simd_dot(p - q, n))
                    let c = simd_cross(p, n)
                    let j = SIMD8<Double>(Double(c.x), Double(c.y), Double(c.z), Double(n.x), Double(n.y), Double(n.z), 0, 0)
                    let w = abs(r) <= huber ? 1 : huber / abs(r)
                    for a in 0..<6 { eq.rows[a] += j * (w * j[a]) }
                    eq.atb -= j * (w * r)
                    eq.sumSquares += r * r
                    eq.count += 1
                }
                out[chunk] = eq
            }
        }
        var eq = NormalEquations()
        for part in partials {
            for a in 0..<6 { eq.rows[a] += part.rows[a] }
            eq.atb += part.atb
            eq.sumSquares += part.sumSquares
            eq.count += part.count
        }
        guard eq.count > 0 else { return nil }
        // Regulariza levemente (superfícies degeneradas, como um plano, deixam direções livres)
        for a in 0..<6 { eq.rows[a][a] += 1e-9 }
        return eq
    }
}

/// Resolve sistemas lineares pequenos (eliminação de Gauss com pivoteamento parcial).
nonisolated enum LinearSolver {
    /// Resolve A·x = b para A 6×6 (linha a linha). `nil` se A for singular.
    static func solve6(_ a: [Double], _ b: [Double]) -> [Double]? {
        solve(a, b, n: 6)
    }

    static func solve(_ a: [Double], _ b: [Double], n: Int) -> [Double]? {
        precondition(a.count == n * n && b.count == n)
        var m = a, v = b
        for col in 0..<n {
            var pivot = col
            for row in (col + 1)..<max(col + 1, n) where abs(m[row * n + col]) > abs(m[pivot * n + col]) {
                pivot = row
            }
            guard abs(m[pivot * n + col]) > 1e-15 else { return nil }
            if pivot != col {
                for k in 0..<n { m.swapAt(col * n + k, pivot * n + k) }
                v.swapAt(col, pivot)
            }
            let inv = 1 / m[col * n + col]
            for row in (col + 1)..<max(col + 1, n) {
                let f = m[row * n + col] * inv
                guard f != 0 else { continue }
                for k in col..<n { m[row * n + k] -= f * m[col * n + k] }
                v[row] -= f * v[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var s = v[row]
            for k in (row + 1)..<max(row + 1, n) { s -= m[row * n + k] * x[k] }
            x[row] = s / m[row * n + row]
        }
        return x
    }
}
