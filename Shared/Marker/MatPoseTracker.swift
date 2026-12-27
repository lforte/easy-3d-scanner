import Foundation
import simd

/// Guarda onde o tapete está no mundo do ARKit, mesmo quando ele deixa de ser visto.
///
/// Antes, a captura parava assim que o reconhecimento falhava (objeto alto tampando o tapete, câmera
/// baixa). Andando em volta do objeto o tapete fica parado: basta lembrar a última posição e deixar o
/// ARKit acompanhar o iPhone. No turntable o tapete gira, então só vale uma leitura recente.
nonisolated struct MatPoseTracker: Sendable {
    /// O tapete gira junto com o objeto?
    var isRotating: Bool
    /// Sem ver o tapete por mais tempo que isso, a posição lembrada deixa de ser confiável.
    var memory: TimeInterval { isRotating ? 0.35 : 25 }

    private(set) var matInWorld: simd_float4x4?
    private(set) var lastSeen: TimeInterval = -.infinity
    private var samples = 0
    private var disagreements = 0

    init(isRotating: Bool) { self.isRotating = isRotating }

    mutating func reset() { self = MatPoseTracker(isRotating: isRotating) }

    /// Nova leitura do tapete.
    mutating func observe(_ pose: simd_float4x4, at time: TimeInterval) {
        guard !isRotating, let old = matInWorld, time - lastSeen < memory else {
            matInWorld = pose
            samples = 1
            disagreements = 0
            lastSeen = time
            return
        }
        let q0 = simd_quatf(old), q1 = simd_quatf(pose)
        let p0 = old.columns.3.xyz, p1 = pose.columns.3.xyz
        let angle = (q0.inverse * q1).angle
        let turn = min(angle, 2 * .pi - angle)
        // Uma leitura discrepante é descartada; várias seguidas significam que o tapete mudou de lugar
        if simd_length(p1 - p0) > 0.02 || turn > 0.12 {
            disagreements += 1
            if disagreements >= 4 {
                matInWorld = pose
                samples = 1
                disagreements = 0
                lastSeen = time
            }
            return
        }
        disagreements = 0
        lastSeen = time
        samples = min(samples + 1, 20)
        // Média móvel: tira o tremor e ainda acompanha a deriva lenta do ARKit
        let weight = 1 / Float(samples)
        var mixed = simd_float4x4(simd_slerp(q0, q1, weight))
        mixed.columns.3 = SIMD4(p0 + (p1 - p0) * weight, 1)
        matInWorld = mixed
    }

    /// Posição do tapete neste instante, se ainda for confiável.
    func current(at time: TimeInterval) -> simd_float4x4? { time - lastSeen <= memory ? matInWorld : nil }

    /// O tapete está sendo visto agora (e não só lembrado)?
    func isSeen(at time: TimeInterval) -> Bool { time - lastSeen < 0.5 }
}
