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

    /// Compara as poses do `DepthPoseSolver` (Swift, o mesmo código do iPhone) com as do COLMAP já em
    /// metros: para pares de fotos (i, i+k) registrados nas duas, diferença da rotação e da translação
    /// relativas (independe do referencial de cada uma).
    @Test(.enabled(if: colmapFolder != nil && HybridReconstructionTests.realFolder != nil))
    func compareSwiftWithColmap() throws {
        let images = PhotogrammetryEngine.imageURLs(in: try #require(HybridReconstructionTests.realFolder))
        let start = Date()
        var frames = [DepthFrame?](repeating: nil, count: images.count)
        frames.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: images.count) { out[$0] = CaptureFrameIO.loadFrame(from: images[$0]) }
        }
        let foreground = frames.map { frame -> DepthFrame? in
            guard var f = frame, f.isolateForeground(band: 0.25, maxDepth: 1.2) != nil else { return nil }
            f.keepTop(height: 0.28)
            return f
        }
        let read = Date().timeIntervalSince(start)
        var settings = ColmapPoseSolver.Settings()
        settings.reuseExisting = true
        let colmap = try ColmapPoseSolver.solve(images: images, frames: frames, foreground: foreground,
                                                workFolder: try #require(Self.colmapFolder), settings: settings)
        let fit = try #require(SfMScale.fit(colmap, frames: frames))
        let c = SfMScale.scaled(colmap.poses, by: fit.scale)
        var log: [String] = []
        let swiftStart = Date()
        var solverSettings = DepthPoseSolver.Settings()
        let env = ProcessInfo.processInfo.environment
        if env["EASY3D_STRATEGY"] == "icp" { solverSettings.strategy = .icp }
        // Ajustes para experimentos
        if let v = env["EASY3D_ORB_FAST"].flatMap(Float.init) { solverSettings.orb.fastThreshold = v }
        if let v = env["EASY3D_ORB_CELL"].flatMap(Int.init) { solverSettings.orb.perCell = v }
        if let v = env["EASY3D_ORB_MAX"].flatMap(Int.init) { solverSettings.orb.maxFeatures = v }
        if let v = env["EASY3D_MIN_INLIERS"].flatMap(Int.init) { solverSettings.minPairInliers = v }
        if let v = env["EASY3D_MIN_MATCHES"].flatMap(Int.init) { solverSettings.minPairMatches = v }
        if let v = env["EASY3D_RATIO"].flatMap(Float.init) { solverSettings.matcher.ratio = v }
        let s = try DepthPoseSolver.solve(foreground: foreground, settings: solverSettings, log: { log.append($0) }).poses
        let swiftTime = Date().timeIntervalSince(swiftStart)

        var lines = [String(format: "Leitura: %.1f s; poses em Swift: %.1f s", read, swiftTime)]
        lines += log
        let both = images.indices.filter { c[$0] != nil && s[$0] != nil }
        lines.append("Registradas: COLMAP \(c.compactMap { $0 }.count), Swift \(s.compactMap { $0 }.count), ambas \(both.count) de \(images.count)")
        for gap in [1, 3, 10, 30] {
            var angles: [Float] = [], shifts: [Float] = [], motions: [Float] = []
            for i in both {
                let j = i + gap
                guard j < images.count, let ci = c[i], let cj = c[j], let si = s[i], let sj = s[j] else { continue }
                let rc = ci.rigidInverse * cj, rs = si.rigidInverse * sj
                angles.append(simd_quatf(rc.upperLeft3x3.transpose * rs.upperLeft3x3).angle * 180 / .pi)
                shifts.append(simd_distance(rc.translation, rs.translation) * 1000)
                motions.append(simd_length(rc.translation) * 1000)
            }
            guard !angles.isEmpty else { continue }
            angles.sort(); shifts.sort(); motions.sort()
            func median(_ v: [Float]) -> Float { v[v.count / 2] }
            func p90(_ v: [Float]) -> Float { v[min(v.count - 1, v.count * 9 / 10)] }
            lines.append(String(format: "Pares i→i+%d (%d): rotação mediana %.2f° (p90 %.2f°), translação mediana %.1f mm (p90 %.1f mm), movimento típico %.1f mm",
                                gap, angles.count, median(angles), p90(angles), median(shifts), p90(shifts), median(motions)))
        }
        // Erro foto a foto em relação à primeira foto registrada nas duas
        if let r0 = both.first, let c0 = c[r0], let s0 = s[r0] {
            var row: [String] = []
            for i in both {
                let rc = c0.rigidInverse * c[i]!, rs = s0.rigidInverse * s[i]!
                let e = simd_quatf(rc.upperLeft3x3.transpose * rs.upperLeft3x3).angle * 180 / .pi
                let turn = simd_quatf(rc.upperLeft3x3).angle * 180 / .pi
                row.append(String(format: "%d:%.0f°/%.0f°", i, e, turn))
            }
            lines.append("Erro de rotação por foto (erro/giro desde a %d): " .replacingOccurrences(of: "%d", with: "\(r0)") + row.joined(separator: " "))
        }
        print("COMPARA-SWIFT-COLMAP\n" + lines.joined(separator: "\n"))
        #expect(both.count >= images.count / 2)
    }

    /// Diagnóstico par a par (fotos vizinhas): erro do RANSAC dos pontos de interesse, do ICP partindo
    /// da pose do COLMAP e do alinhamento completo do par, tomando o COLMAP como referência.
    @Test(.enabled(if: colmapFolder != nil && HybridReconstructionTests.realFolder != nil
                   && ProcessInfo.processInfo.environment["EASY3D_PAIRS"] == "1"))
    func diagnoseSwiftPairs() throws {
        let images = PhotogrammetryEngine.imageURLs(in: try #require(HybridReconstructionTests.realFolder))
        var frames = [DepthFrame?](repeating: nil, count: images.count)
        frames.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: images.count) { out[$0] = CaptureFrameIO.loadFrame(from: images[$0]) }
        }
        let foreground = frames.map { frame -> DepthFrame? in
            guard var f = frame, f.isolateForeground(band: 0.25, maxDepth: 1.2) != nil else { return nil }
            f.keepTop(height: 0.28)
            return f
        }
        var cs = ColmapPoseSolver.Settings()
        cs.reuseExisting = true
        let colmap = try ColmapPoseSolver.solve(images: images, frames: frames, foreground: foreground,
                                                workFolder: try #require(Self.colmapFolder), settings: cs)
        let fit = try #require(SfMScale.fit(colmap, frames: frames))
        let c = SfMScale.scaled(colmap.poses, by: fit.scale)
        let settings = DepthPoseSolver.Settings()
        let prepared = DepthPoseSolver.prepareFrames(foreground, settings: settings)
        func error(_ a: simd_float4x4, _ b: simd_float4x4) -> (Float, Float) {
            (simd_quatf(a.upperLeft3x3.transpose * b.upperLeft3x3).angle * 180 / .pi, simd_distance(a.translation, b.translation) * 1000)
        }
        var ransacE: [(Float, Float)] = [], icpTruthE: [(Float, Float)] = [], pairE: [(Float, Float)] = []
        var truthRMSE: [Float] = [], inliers: [Int] = [], matchesN: [Int] = []
        for i in 0..<(images.count - 1) {
            let j = i + 1
            guard let ci = c[i], let cj = c[j], let fi = prepared[i], let fj = prepared[j] else { continue }
            let truth = ci.rigidInverse * cj
            let target = ICPTarget(cloud: fi.cloud, distances: settings.icp.maxDistances)
            let matches = FeatureMatcher.match(fj.features, fi.features, parameters: settings.matcher)
            var src: [SIMD3<Float>] = [], dst: [SIMD3<Float>] = []
            for m in matches {
                guard let a = fj.featurePoints[m.query], let b = fi.featurePoints[m.train] else { continue }
                src.append(a); dst.append(b)
            }
            matchesN.append(src.count)
            if let r = RigidRANSAC.estimate(source: src, target: dst, parameters: settings.ransac, seed: UInt64(i)) {
                ransacE.append(error(r.transform, truth)); inliers.append(r.inliers.count)
            }
            if let r = PointToPlaneICP.align(source: fj.cloud, target: target, initial: truth, parameters: settings.icp,
                                             maxStartDistance: 0.005) {
                icpTruthE.append(error(r.transform, truth))
            }
            // Resíduo da profundidade exatamente na pose do COLMAP (só o nível mais fino, sem iterar)
            var one = settings.icp
            one.iterationsPerLevel = 0
            if let r = PointToPlaneICP.align(source: fj.cloud, target: target, initial: truth, parameters: one, maxStartDistance: 0.005) {
                truthRMSE.append(r.rmse * 1000)
            }
            let rough = [simd_float4x4?](repeating: matrix_identity_float4x4, count: images.count)
            if let r = DepthPoseSolver.alignPair(i: i, j: j, frames: prepared, target: target, rough: rough, settings: settings,
                                                 minInliers: settings.minInlierFraction, maxRMSE: settings.maxRMSE) {
                pairE.append(error(r.transform, truth))
            }
        }
        func describe(_ name: String, _ v: [(Float, Float)]) -> String {
            guard !v.isEmpty else { return "\(name): nenhum" }
            let a = v.map(\.0).sorted(), t = v.map(\.1).sorted()
            return String(format: "%@ (%d pares): rotação mediana %.2f° p90 %.2f°; translação mediana %.1f mm p90 %.1f mm",
                          name, v.count, a[a.count / 2], a[a.count * 9 / 10], t[t.count / 2], t[t.count * 9 / 10])
        }
        let rm = truthRMSE.sorted(), inl = inliers.sorted(), mn = matchesN.sorted()
        print("PARES-SWIFT\n" + [
            describe("RANSAC (pontos de interesse)", ransacE),
            describe("ICP partindo do COLMAP", icpTruthE),
            describe("Par completo (RANSAC/ICP)", pairE),
            String(format: "Resíduo ponto-a-plano na pose do COLMAP: mediana %.2f mm", rm.isEmpty ? 0 : rm[rm.count / 2]),
            "Casamentos com profundidade: mediana \(mn.isEmpty ? 0 : mn[mn.count / 2]); inliers do RANSAC: mediana \(inl.isEmpty ? 0 : inl[inl.count / 2])",
        ].joined(separator: "\n"))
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
