import Foundation
import Testing
import simd

/// Diagnóstico: compara as poses da fotogrametria da Apple com as do COLMAP na mesma captura (só roda
/// com `TEST_RUNNER_EASY3D_COMPARE_COLMAP=<pasta colmap de uma execução anterior>` e
/// `TEST_RUNNER_EASY3D_REAL_FRAMES`).
@Suite struct HybridPoseDiagnostics {

    nonisolated static var colmapFolder: URL? {
        ProcessInfo.processInfo.environment["EASY3D_COMPARE_COLMAP"].map { URL(fileURLWithPath: $0) }
    }

    @Test(.enabled(if: colmapFolder != nil && HybridReconstructionTests.realFolder != nil))
    func compareAppleWithColmap() async throws {
        let images = PhotogrammetryEngine.imageURLs(in: try #require(HybridReconstructionTests.realFolder))
        let frames = images.map { CaptureFrameIO.loadFrame(from: $0) }
        let foreground = frames.map { frame -> DepthFrame? in
            guard var f = frame, f.isolateForeground(band: 0.25, maxDepth: 1.2) != nil else { return nil }
            f.keepTop(height: 0.28)
            return f
        }
        var settings = ColmapPoseSolver.Settings()
        settings.reuseExisting = true
        let colmap = try ColmapPoseSolver.solve(images: images, frames: frames, foreground: foreground,
                                                workFolder: try #require(Self.colmapFolder), settings: settings)
        let fit = try #require(SfMScale.fit(colmap, frames: frames))
        let c = SfMScale.scaled(colmap.poses, by: fit.scale)
        let a = try await ApplePoseSolver.solve(images: images, foreground: foreground).poses

        // Rotação relativa entre fotos vizinhas (i → i+3) nas duas: ângulo e eixo no referencial da câmera
        var lines: [String] = []
        var angleDiff: [Float] = []
        for i in 0..<(images.count - 3) {
            guard let c0 = c[i], let c1 = c[i + 3], let a0 = a[i], let a1 = a[i + 3] else { continue }
            let rc = simd_quatf(c0.upperLeft3x3.transpose * c1.upperLeft3x3)
            let ra = simd_quatf(a0.upperLeft3x3.transpose * a1.upperLeft3x3)
            let tc = simd_length(c1.translation - c0.translation), ta = simd_length(a1.translation - a0.translation)
            angleDiff.append(abs(rc.angle - ra.angle) * 180 / .pi)
            if i % 8 == 0 {
                lines.append(String(format: "%2d: COLMAP %.1f° eixo (%.2f %.2f %.2f) %.1f mm | Apple %.1f° eixo (%.2f %.2f %.2f) %.1f mm",
                                    i, rc.angle * 180 / .pi, rc.axis.x, rc.axis.y, rc.axis.z, tc * 1000,
                                    ra.angle * 180 / .pi, ra.axis.x, ra.axis.y, ra.axis.z, ta * 1000))
            }
        }
        // Melhor correção fixa do lado da câmera (24 rotações de eixos): A_i ≈ W · C_i · K
        var best: (error: Float, k: simd_float3x3)?
        for k in Self.axisRotations() {
            var errors: [Float] = []
            for i in 0..<(images.count - 3) {
                guard let c0 = c[i], let c1 = c[i + 3], let a0 = a[i], let a1 = a[i + 3] else { continue }
                let rc = k.transpose * (c0.upperLeft3x3.transpose * c1.upperLeft3x3) * k
                let ra = a0.upperLeft3x3.transpose * a1.upperLeft3x3
                errors.append(simd_quatf(rc.transpose * ra).angle * 180 / .pi)
            }
            errors.sort()
            let median = errors[errors.count / 2]
            if median < (best?.error ?? .infinity) { best = (median, k) }
        }
        angleDiff.sort()
        lines.append(String(format: "Diferença do ângulo relativo (mediana): %.2f°", angleDiff[angleDiff.count / 2]))
        if let best {
            lines.append(String(format: "Melhor correção de eixos: erro mediano %.2f°, K = %@", best.error, "\(best.k)"))
        }
        print("COMPARA-POSES\n" + lines.joined(separator: "\n"))
    }

    static func axisRotations() -> [simd_float3x3] {
        var out: [simd_float3x3] = []
        let axes: [SIMD3<Float>] = [SIMD3(1, 0, 0), SIMD3(-1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, -1, 0), SIMD3(0, 0, 1), SIMD3(0, 0, -1)]
        for x in axes {
            for y in axes where abs(simd_dot(x, y)) < 0.5 {
                out.append(simd_float3x3(x, y, simd_cross(x, y)))
            }
        }
        return out
    }
}
