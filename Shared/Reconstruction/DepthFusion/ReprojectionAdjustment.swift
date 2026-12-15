import Foundation
import simd

/// Ajuste das poses pelo erro de reprojeção (em pixels) dos pontos de interesse, no estilo de um
/// ajuste de feixes ("bundle adjustment"), mas sem variáveis de ponto: cada ponto 3D vem da
/// profundidade TrueDepth da foto onde foi detectado e é projetado nas outras fotos que o viram.
///
/// Por que: numa cabeça (quase uma esfera) o alinhamento só pela geometria (ICP) deixa a superfície
/// "escorregar" — girar em torno do centro da cabeça quase não muda a distância entre as nuvens. A
/// posição dos pontos na imagem não tem essa ambiguidade e é muito mais precisa que a profundidade
/// (1 pixel a 40 cm ≈ 1 mm de lado), que é o que torna o COLMAP preciso.
nonisolated enum ReprojectionAdjustment {

    /// Um ponto 3D (câmera `source`) visto no pixel `pixel` da foto `target`.
    struct Observation: Sendable {
        var source: Int
        var target: Int
        var point: SIMD3<Float>
        var pixel: SIMD2<Float>
    }

    struct Parameters: Sendable {
        /// Limites de erro (pixels) para manter uma observação, um por rodada (do mais folgado ao mais justo).
        var gates: [Float] = [24, 8, 4]
        var iterationsPerRound = 8
        /// Escala do Huber (pixels).
        var huber: Float = 1.5
        /// Peso da regularização de Levenberg-Marquardt.
        var damping: Double = 1e-3
    }

    struct Report: Sendable {
        var observations = 0
        var kept = 0
        var initialMedian: Float = 0
        var finalMedian: Float = 0
    }

    /// Otimiza `poses` (câmera → mundo) no lugar. `intrinsics[k]` é a câmera da pose `k`.
    /// As observações usam os índices de `poses`. `fixed` fica parada (referencial).
    @discardableResult
    static func adjust(poses: inout [simd_float4x4], intrinsics: [PinholeIntrinsics], observations: [Observation],
                       fixed: Int = 0, parameters p: Parameters = Parameters()) -> Report {
        var report = Report(observations: observations.count)
        report.initialMedian = median(errors(observations, poses: poses, intrinsics: intrinsics))
        var active = observations
        for gate in p.gates {
            let errs = errors(observations, poses: poses, intrinsics: intrinsics)
            active = zip(observations, errs).filter { $0.1 < gate }.map(\.0)
            guard active.count >= 50 else { break }
            for _ in 0..<p.iterationsPerRound {
                guard step(poses: &poses, intrinsics: intrinsics, observations: active, fixed: fixed, parameters: p) else { break }
            }
        }
        report.kept = active.count
        report.finalMedian = median(errors(active, poses: poses, intrinsics: intrinsics))
        return report
    }

    /// Erro de reprojeção (pixels) de cada observação; infinito se o ponto cair atrás da câmera.
    static func errors(_ observations: [Observation], poses: [simd_float4x4], intrinsics: [PinholeIntrinsics]) -> [Float] {
        let inverse = poses.map(\.rigidInverse)
        return observations.map { o in
            let world = poses[o.source].transformPoint(o.point)
            let c = inverse[o.target].transformPoint(world)
            guard c.z > 0.05 else { return .infinity }
            return simd_distance(intrinsics[o.target].project(c), o.pixel)
        }
    }

    /// Uma iteração de Gauss-Newton (com amortecimento). Devolve `false` quando o passo ficou pequeno.
    private static func step(poses: inout [simd_float4x4], intrinsics: [PinholeIntrinsics], observations: [Observation],
                             fixed: Int, parameters p: Parameters) -> Bool {
        let n = poses.count
        let dim = 6 * n
        var h = [Double](repeating: 0, count: dim * dim)
        var g = [Double](repeating: 0, count: dim)
        let inverse = poses.map(\.rigidInverse)
        for o in observations {
            let w = poses[o.source].transformPoint(o.point)          // ponto no mundo
            let rjT = inverse[o.target].upperLeft3x3
            let c = inverse[o.target].transformPoint(w)                // ponto na câmera que observa
            guard c.z > 0.05 else { continue }
            let k = intrinsics[o.target]
            let iz = 1 / c.z
            let r = SIMD2(k.fx * c.x * iz + k.cx, k.fy * c.y * iz + k.cy) - o.pixel
            // d(projeção)/d(c)
            let du = SIMD3<Float>(k.fx * iz, 0, -k.fx * c.x * iz * iz)
            let dv = SIMD3<Float>(0, k.fy * iz, -k.fy * c.y * iz * iz)
            // Perturbação à esquerda nas poses do mundo: dW/dξ_s = [−[W]×, I]; dc/dξ_t = Rtᵀ·[[W]×, −I]
            // Linha de d r / d ξ: para a direção u (linha da projeção), q = Rtᵀᵀ·u = Rt·u (no mundo):
            //   d(u·c)/dω_s = (W × q)... calculado como q·(ω × W) = ω·(W × q).
            func rows(_ dproj: SIMD3<Float>) -> (s: SIMD8<Double>, t: SIMD8<Double>) {
                let q = rjT.transpose * dproj                              // gradiente no mundo
                let wq = simd_cross(w, q)
                let s = SIMD8<Double>(Double(wq.x), Double(wq.y), Double(wq.z), Double(q.x), Double(q.y), Double(q.z), 0, 0)
                return (s, -s)
            }
            let ru = rows(du), rv = rows(dv)
            let norm = simd_length(r)
            let weight = Double(norm <= p.huber ? 1 : p.huber / norm)
            let a = o.source, b = o.target
            guard a != b else { continue }
            for (jac, res) in [(ru, Double(r.x)), (rv, Double(r.y))] {
                let blocks = [(a, jac.s), (b, jac.t)]
                for (na, ja) in blocks {
                    for x in 0..<6 {
                        g[6 * na + x] += weight * ja[x] * res
                        for (nb, jb) in blocks {
                            let row = (6 * na + x) * dim + 6 * nb
                            for y in 0..<6 { h[row + y] += weight * ja[x] * jb[y] }
                        }
                    }
                }
            }
        }
        for x in 0..<dim { h[x * dim + x] *= 1 + p.damping; h[x * dim + x] += 1e-9 }
        for x in 0..<6 { h[(6 * fixed + x) * dim + 6 * fixed + x] += 1e12 }
        guard let delta = Cholesky.solve(h, g.map { -$0 }, n: dim) else { return false }
        var maxStep: Float = 0
        for v in 0..<n {
            let omega = SIMD3<Float>(Float(delta[6 * v]), Float(delta[6 * v + 1]), Float(delta[6 * v + 2]))
            let t = SIMD3<Float>(Float(delta[6 * v + 3]), Float(delta[6 * v + 4]), Float(delta[6 * v + 5]))
            let angle = simd_length(omega)
            let rot = angle > 1e-12 ? simd_float3x3(simd_quatf(angle: angle, axis: omega / angle)) : matrix_identity_float3x3
            poses[v] = PoseGraphOptimizer.orthonormalized(simd_float4x4(rotation: rot, translation: t) * poses[v])
            maxStep = max(maxStep, angle, simd_length(t))
        }
        return maxStep > 1e-7
    }

    private static func median(_ values: [Float]) -> Float {
        let finite = values.filter(\.isFinite).sorted()
        return finite.isEmpty ? 0 : finite[finite.count / 2]
    }
}
