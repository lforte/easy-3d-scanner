import Foundation
import simd

/// Transformação rígida entre dois conjuntos de pontos 3D correspondentes.
nonisolated enum RigidFit {

    /// Rotação + translação que leva `source[i]` até `target[i]` com o menor erro quadrático
    /// (método de Horn, 1987, com quatérnios). `nil` com menos de 3 pares ou pontos degenerados.
    static func fit(source: [SIMD3<Float>], target: [SIMD3<Float>], weights: [Float]? = nil) -> simd_float4x4? {
        let n = min(source.count, target.count)
        guard n >= 3 else { return nil }
        var ws: Double = 0
        var cs = SIMD3<Double>.zero, ct = SIMD3<Double>.zero
        for i in 0..<n {
            let w = Double(weights?[i] ?? 1)
            ws += w
            cs += SIMD3<Double>(source[i]) * w
            ct += SIMD3<Double>(target[i]) * w
        }
        guard ws > 0 else { return nil }
        cs /= ws
        ct /= ws
        // Matriz de covariância cruzada S = Σ w (s − cs)(t − ct)ᵀ
        var s = [[Double]](repeating: [0, 0, 0], count: 3)
        for i in 0..<n {
            let w = Double(weights?[i] ?? 1)
            let a = SIMD3<Double>(source[i]) - cs, b = SIMD3<Double>(target[i]) - ct
            for r in 0..<3 { for c in 0..<3 { s[r][c] += w * a[r] * b[c] } }
        }
        let (sxx, sxy, sxz) = (s[0][0], s[0][1], s[0][2])
        let (syx, syy, syz) = (s[1][0], s[1][1], s[1][2])
        let (szx, szy, szz) = (s[2][0], s[2][1], s[2][2])
        let m: [Double] = [
            sxx + syy + szz, syz - szy, szx - sxz, sxy - syx,
            syz - szy, sxx - syy - szz, sxy + syx, szx + sxz,
            szx - sxz, sxy + syx, -sxx + syy - szz, syz + szy,
            sxy - syx, szx + sxz, syz + szy, -sxx - syy + szz
        ]
        let (values, vectors) = SymmetricEigen.decompose(m, n: 4)
        guard let best = values.indices.max(by: { values[$0] < values[$1] }) else { return nil }
        let q = (0..<4).map { vectors[$0 * 4 + best] } // coluna = autovetor
        let quat = simd_quatd(ix: q[1], iy: q[2], iz: q[3], r: q[0]).normalized
        let r = simd_float3x3(simd_quatf(ix: Float(quat.imag.x), iy: Float(quat.imag.y), iz: Float(quat.imag.z), r: Float(quat.real)))
        let t = SIMD3<Float>(ct) - r * SIMD3<Float>(cs)
        guard t.x.isFinite, t.y.isFinite, t.z.isFinite else { return nil }
        return simd_float4x4(rotation: r, translation: t)
    }
}

/// Autovalores e autovetores de matrizes simétricas pequenas (método de Jacobi).
nonisolated enum SymmetricEigen {
    /// - Returns: autovalores e matriz de autovetores (linha a linha; o autovetor k é a coluna k).
    static func decompose(_ input: [Double], n: Int) -> (values: [Double], vectors: [Double]) {
        var a = input
        var v = [Double](repeating: 0, count: n * n)
        for i in 0..<n { v[i * n + i] = 1 }
        for _ in 0..<60 {
            var off: Double = 0
            for p in 0..<n { for q in (p + 1)..<max(p + 1, n) { off += a[p * n + q] * a[p * n + q] } }
            if off < 1e-22 { break }
            for p in 0..<n {
                for q in (p + 1)..<max(p + 1, n) {
                    let apq = a[p * n + q]
                    guard abs(apq) > 1e-300 else { continue }
                    let theta = (a[q * n + q] - a[p * n + p]) / (2 * apq)
                    let t = (theta >= 0 ? 1 : -1) / (abs(theta) + (theta * theta + 1).squareRoot())
                    let c = 1 / (t * t + 1).squareRoot(), s = t * c
                    for k in 0..<n {
                        let akp = a[k * n + p], akq = a[k * n + q]
                        a[k * n + p] = c * akp - s * akq
                        a[k * n + q] = s * akp + c * akq
                    }
                    for k in 0..<n {
                        let apk = a[p * n + k], aqk = a[q * n + k]
                        a[p * n + k] = c * apk - s * aqk
                        a[q * n + k] = s * apk + c * aqk
                    }
                    for k in 0..<n {
                        let vkp = v[k * n + p], vkq = v[k * n + q]
                        v[k * n + p] = c * vkp - s * vkq
                        v[k * n + q] = s * vkp + c * vkq
                    }
                }
            }
        }
        return ((0..<n).map { a[$0 * n + $0] }, v)
    }
}

/// RANSAC de 3 pontos para pares 3D–3D (pontos de interesse com profundidade): sorteia trios de
/// pares, estima a transformação rígida e fica com a que tem mais pares concordando; no fim
/// reestima com todos os concordantes.
nonisolated enum RigidRANSAC {

    struct Parameters: Sendable {
        var iterations = 600
        /// Distância máxima (metros) para um par concordar com a transformação.
        var inlierThreshold: Float = 0.008
        var minInliers = 12
        /// Pontos de um trio mais próximos que isso tornam a estimativa instável.
        var minSampleSpacing: Float = 0.01
    }

    struct Result: Sendable {
        /// Leva os pontos da origem para o referencial do alvo.
        var transform: simd_float4x4
        var inliers: [Int]
        var rmse: Float
    }

    static func estimate(source: [SIMD3<Float>], target: [SIMD3<Float>],
                         parameters p: Parameters = Parameters(), seed: UInt64 = 1) -> Result? {
        let n = min(source.count, target.count)
        guard n >= max(3, p.minInliers) else { return nil }
        var rng = SplitMix64(seed: seed)
        let t2 = p.inlierThreshold * p.inlierThreshold
        var bestCount = 0
        var bestTransform: simd_float4x4?
        for _ in 0..<p.iterations {
            let i = Int(rng.next() % UInt64(n)), j = Int(rng.next() % UInt64(n)), k = Int(rng.next() % UInt64(n))
            guard i != j, j != k, i != k else { continue }
            let a = [source[i], source[j], source[k]], b = [target[i], target[j], target[k]]
            // Trio bem espalhado e com a mesma geometria dos dois lados (distâncias rígidas)
            let sp = p.minSampleSpacing
            guard simd_distance(a[0], a[1]) > sp, simd_distance(a[1], a[2]) > sp, simd_distance(a[0], a[2]) > sp else { continue }
            var consistent = true
            for (u, v) in [(0, 1), (1, 2), (0, 2)] where abs(simd_distance(a[u], a[v]) - simd_distance(b[u], b[v])) > 2 * p.inlierThreshold {
                consistent = false
            }
            guard consistent, let m = RigidFit.fit(source: a, target: b) else { continue }
            var count = 0
            for s in 0..<n where simd_distance_squared(m.transformPoint(source[s]), target[s]) < t2 { count += 1 }
            if count > bestCount {
                bestCount = count
                bestTransform = m
            }
        }
        guard var transform = bestTransform, bestCount >= p.minInliers else { return nil }
        // Reestima com os concordantes (duas rodadas: o conjunto pode crescer)
        var inliers: [Int] = []
        for _ in 0..<2 {
            inliers = (0..<n).filter { simd_distance_squared(transform.transformPoint(source[$0]), target[$0]) < t2 }
            guard inliers.count >= p.minInliers,
                  let refit = RigidFit.fit(source: inliers.map { source[$0] }, target: inliers.map { target[$0] }) else { break }
            transform = refit
        }
        inliers = (0..<n).filter { simd_distance_squared(transform.transformPoint(source[$0]), target[$0]) < t2 }
        guard inliers.count >= p.minInliers else { return nil }
        let sum = inliers.reduce(Float(0)) { $0 + simd_distance_squared(transform.transformPoint(source[$1]), target[$1]) }
        return Result(transform: transform, inliers: inliers, rmse: (sum / Float(inliers.count)).squareRoot())
    }
}
