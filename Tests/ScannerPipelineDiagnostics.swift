import Testing
import Foundation
import simd

/// Diagnóstico de pares de fotos reais (só roda com `TEST_RUNNER_EASY3D_DIAG_PAIRS=28-29,29-30`).
nonisolated struct ScannerPipelineDiagnostics {
    static var pairs: [(Int, Int)]? {
        ProcessInfo.processInfo.environment["EASY3D_DIAG_PAIRS"].map { s in
            s.split(separator: ",").compactMap { p -> (Int, Int)? in
                let v = p.split(separator: "-").compactMap { Int($0) }
                return v.count == 2 ? (v[0], v[1]) : nil
            }
        }
    }

    @Test(.enabled(if: pairs != nil && ScannerPipelineTests.realFolder != nil)) func pairDiagnostics() throws {
        let images = PhotogrammetryEngine.imageURLs(in: try #require(ScannerPipelineTests.realFolder))
        let settings = ScannerPipelineSettings()
        for (a, b) in try #require(Self.pairs) {
            for k in [a, b] {
                guard var f = CaptureFrameIO.loadFrame(from: images[k]) else { print("DIAG \(k): sem quadro"); continue }
                let total = f.validPixelCount
                let near = f.isolateForeground(band: settings.depth.foregroundBand, maxDepth: settings.depth.maxDepth)
                let cloud = f.pointCloud(stride: 2)
                let zs = cloud.points.map(\.z).sorted()
                print(String(format: "DIAG %d: %dx%d validos=%d perto=%.3f pts=%d z[5%%]=%.3f z[50%%]=%.3f z[95%%]=%.3f fx=%.1f cx=%.1f cy=%.1f lente=%@ grav=%@",
                             k, f.width, f.height, total, near ?? -1, cloud.count, zs[zs.count / 20], zs[zs.count / 2], zs[zs.count * 19 / 20],
                             f.intrinsics.fx, f.intrinsics.cx, f.intrinsics.cy, f.lens.map { String(format: "%.2f", $0.maxShift) } ?? "-",
                             f.gravity.map { "\($0)" } ?? "-"))
            }
            guard let fa = CaptureFrameIO.loadFrame(from: images[a]).flatMap({ ScannerPipeline.prepare($0, settings: settings) }),
                  let fb = CaptureFrameIO.loadFrame(from: images[b]).flatMap({ ScannerPipeline.prepare($0, settings: settings) }) else { continue }
            let matches = FeatureMatcher.match(fb.features, fa.features)
            var src: [SIMD3<Float>] = [], dst: [SIMD3<Float>] = []
            for m in matches { if let p = fb.featurePoints[m.query], let q = fa.featurePoints[m.train] { src.append(p); dst.append(q) } }
            guard let r = RigidRANSAC.estimate(source: src, target: dst) else { print("DIAG \(a)-\(b): sem RANSAC"); continue }
            let rot = simd_quatf(r.transform.upperLeft3x3).angle * 180 / .pi
            // Escala entre as nuvens de pontos casados (distâncias ao centroide)
            let ci = r.inliers.map { src[$0] }.reduce(.zero, +) / Float(r.inliers.count)
            let cj = r.inliers.map { dst[$0] }.reduce(.zero, +) / Float(r.inliers.count)
            let ss = r.inliers.map { simd_distance(src[$0], ci) }.reduce(0, +), sd = r.inliers.map { simd_distance(dst[$0], cj) }.reduce(0, +)
            let grid = SpatialHashGrid(points: fa.cloud.points, cellSize: 0.02)
            var within: [Float: Int] = [0.005: 0, 0.01: 0, 0.02: 0]
            for p in fb.cloud.points {
                let q = r.transform.transformPoint(p)
                for t in within.keys where grid.nearest(to: q, within: t) != nil { within[t]! += 1 }
            }
            for radii in [[Float(0.04), 0.02, 0.01, 0.005], [0.01, 0.005], [0.005], [0.01], [0.02]] {
                var prm = settings.depth.icp
                prm.maxDistances = radii
                let t = ICPTarget(cloud: fa.cloud, distances: radii)
                for nb in [false, true] {
                    var src2 = fb.cloud
                    if nb { src2.isBoundary = [] }
                    var tgtCloud = fa.cloud
                    if nb { tgtCloud.isBoundary = [] }
                    let t2 = nb ? ICPTarget(cloud: tgtCloud, distances: radii) : t
                    if let res = PointToPlaneICP.align(source: src2, target: t2, initial: r.transform, parameters: prm) {
                        let d = r.transform.rigidInverse * res.transform
                        print(String(format: "DIAG   icp %@ semBorda=%d: in=%.2f rmse=%.2fmm corr=%d mudou rot=%.2f° trans=%.1fmm", "\(radii)", nb ? 1 : 0,
                                     res.inlierFraction, res.rmse * 1000, res.correspondences, simd_quatf(d.upperLeft3x3).angle * 180 / .pi,
                                     simd_length(d.translation) * 1000))
                    } else { print("DIAG   icp \(radii) falhou") }
                }
            }
            let boundaryFrac = Float(fa.cloud.isBoundary.filter { $0 }.count) / Float(fa.cloud.count)
            print(String(format: "DIAG   bordas no alvo: %.2f", boundaryFrac))
            print(String(format: "DIAG %d-%d: ransac=%d rmse=%.2fmm rot=%.1f° trans=%.1fmm escala=%.4f  perto: 5mm=%.2f 10mm=%.2f 20mm=%.2f",
                         a, b, r.inliers.count, r.rmse * 1000, rot, simd_length(r.transform.translation) * 1000, sd / ss,
                         Float(within[0.005]!) / Float(fb.cloud.count), Float(within[0.01]!) / Float(fb.cloud.count),
                         Float(within[0.02]!) / Float(fb.cloud.count)))
        }
    }
}
