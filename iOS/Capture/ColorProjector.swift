import ARKit
import CoreImage
import simd

/// Quadro-chave reduzido usado para colorir malhas do LiDAR/TrueDepth.
/// Guardamos só uma cópia pequena RGBA da imagem (≈ 480×360) para não reter os
/// `ARFrame` (o que travaria a sessão do ARKit).
nonisolated struct ColorKeyframe: Sendable {
    let worldToCamera: simd_float4x4
    let cameraPosition: SIMD3<Float>
    /// Intrínsecos já escalados para o tamanho reduzido.
    let fx: Float, fy: Float, cx: Float, cy: Float
    let width: Int, height: Int
    let rgba: [UInt8]
}

/// Projeta cada vértice nas imagens capturadas e escolhe a cor da imagem mais "de frente".
nonisolated enum ColorProjector {

    /// Cria um quadro-chave a partir do ARFrame atual (chamar na thread do delegate).
    static func keyframe(from frame: ARFrame, context: CIContext, scale: CGFloat = 0.25) -> ColorKeyframe? {
        let image = CIImage(cvPixelBuffer: frame.capturedImage)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = Int(image.extent.width), h = Int(image.extent.height)
        guard w > 0, h > 0 else { return nil }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        context.render(image, toBitmap: &rgba, rowBytes: w * 4,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let k = frame.camera.intrinsics
        let s = Float(scale)
        let t = frame.camera.transform
        return ColorKeyframe(worldToCamera: t.inverse,
                             cameraPosition: SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z),
                             fx: k[0][0] * s, fy: k[1][1] * s, cx: k[2][0] * s, cy: k[2][1] * s,
                             width: w, height: h, rgba: rgba)
    }

    /// Calcula a cor de cada vértice (cinza onde nenhuma imagem o enxergou).
    static func colorize(_ mesh: inout ScanMesh, keyframes: [ColorKeyframe]) {
        guard !keyframes.isEmpty else { return }
        if !mesh.hasNormals { mesh.computeNormals() }
        let count = mesh.positions.count
        // Buffer bruto: cada thread escreve em índices distintos, sem disputa.
        let colors = UnsafeMutableBufferPointer<SIMD3<Float>>.allocate(capacity: count)
        colors.initialize(repeating: SIMD3(repeating: 0.6))
        defer { colors.deallocate() }
        let positions = mesh.positions, normals = mesh.normals

        nonisolated(unsafe) let out = colors
        DispatchQueue.concurrentPerform(iterations: count / 4096 + 1) { chunk in
            let start = chunk * 4096
            let end = min(count, start + 4096)
            guard start < end else { return }
            for i in start..<end {
                let p = positions[i]
                let n = normals[i]
                var bestScore: Float = 0.15 // ignora vistas muito oblíquas
                var best: SIMD3<Float>?
                for kf in keyframes {
                    let c4 = kf.worldToCamera * SIMD4<Float>(p, 1)
                    // No ARKit a câmera olha para -Z; Y para cima no espaço da câmera, para baixo na imagem.
                    guard c4.z < -0.05 else { continue }
                    let u = kf.fx * (c4.x / -c4.z) + kf.cx
                    let v = kf.fy * (-c4.y / -c4.z) + kf.cy
                    guard u >= 0, v >= 0, u < Float(kf.width - 1), v < Float(kf.height - 1) else { continue }
                    let toCam = simd_normalize(kf.cameraPosition - p)
                    // Favorece vistas frontais e próximas do centro da imagem
                    let facing = simd_dot(n, toCam)
                    let du = (u / Float(kf.width)) - 0.5, dv = (v / Float(kf.height)) - 0.5
                    let score = facing * (1 - (du * du + dv * dv))
                    guard score > bestScore else { continue }
                    bestScore = score
                    let o = (Int(v) * kf.width + Int(u)) * 4
                    best = SIMD3(Float(kf.rgba[o]), Float(kf.rgba[o + 1]), Float(kf.rgba[o + 2])) / 255
                }
                if let best { out[i] = best }
            }
        }
        mesh.colors = Array(colors)
    }
}
