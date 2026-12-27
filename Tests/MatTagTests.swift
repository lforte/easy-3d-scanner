import Testing
import Foundation
import CoreGraphics
import simd

/// Testes do tapete xadrez: códigos, leitura em imagens sintéticas e memória da posição.
struct MatTagTests {

    // MARK: Imagem sintética

    /// Tapete em tons de cinza, visto de cima.
    private static let flat: [ScanMat.Size: LumaImage] = Dictionary(uniqueKeysWithValues: ScanMat.Size.allCases.map { size in
        let image = ScanMat(size: size).makeImage(pixels: 2000)!
        let w = image.width, h = image.height
        var gray = [UInt8](repeating: 0, count: w * h)
        gray.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (size, LumaImage(width: w, height: h, pixels: gray))
    })

    static let width = 1920, height = 1440
    static let k = simd_float3x3(SIMD3(1487, 0, 0), SIMD3(0, 1487, 0), SIMD3(960, 710, 1))

    /// Câmera em volta do tapete, olhando um pouco acima do centro.
    static func pose(azimuth: Float, elevation: Float, distance d: Float, roll: Float = 0, lookAt height: Float = 0.03) -> simd_float4x4 {
        let az = azimuth * .pi / 180, el = elevation * .pi / 180
        let eye = SIMD3<Float>(d * cos(el) * cos(az), d * sin(el), d * cos(el) * sin(az))
        let back = simd_normalize(eye - SIMD3(0, height, 0))
        let right0 = simd_normalize(simd_cross(SIMD3(0, 1, 0), back))
        let q = simd_quatf(angle: roll * .pi / 180, axis: back)
        let right = q.act(right0), up = simd_cross(back, right)
        return simd_float4x4(SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), SIMD4(eye, 1))
    }

    /// Foto sintética: tapete sobre mesa cinza, um cilindro no centro, sombra, desfoque leve e ruído.
    static func render(_ size: ScanMat.Size, camera: simd_float4x4, objectRadius: Float = 0, objectHeight: Float = 0,
                       noise: Double = 3, seed: UInt64 = 1) -> LumaImage {
        let flat = flat[size]!, mat = ScanMat(size: size)
        let mw = Float(mat.width), mh = Float(mat.height)
        let eye = camera.columns.3.xyz
        var px = [Float](repeating: 0, count: width * height)
        px.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width {
                    let ray = SIMD3<Float>((Float(x) + 0.5 - k.columns.2.x) / k.columns.0.x, -(Float(y) + 0.5 - k.columns.2.y) / k.columns.1.y, -1)
                    let d = (camera * SIMD4(ray, 0)).xyz
                    var value: Float = 120
                    let t = d.y < 0 ? -eye.y / d.y : .infinity
                    if t.isFinite {
                        let p = eye + d * t
                        value = 150
                        let u = p.x / mw + 0.5, v = p.z / mh + 0.5
                        if u > 0, u < 1, v > 0, v < 1 {
                            value = Float(flat.sample(SIMD2(Double(u) * Double(flat.width), Double(v) * Double(flat.height))))
                            value = 25 + value * 0.72 // preto e branco de papel de verdade
                            if p.x + p.z > 0.02 { value *= 0.62 } // sombra
                        }
                    }
                    if objectRadius > 0 {
                        // Cilindro: lateral e tampa
                        let a = d.x * d.x + d.z * d.z, b = eye.x * d.x + eye.z * d.z
                        let c = eye.x * eye.x + eye.z * eye.z - objectRadius * objectRadius
                        let disc = b * b - a * c
                        if disc > 0 {
                            let s = (-b - disc.squareRoot()) / a, y1 = eye.y + d.y * s
                            if s > 0, y1 >= 0, y1 <= objectHeight { value = 90 }
                        }
                        let s = (objectHeight - eye.y) / d.y
                        if s > 0, s < t {
                            let p = eye + d * s
                            if p.x * p.x + p.z * p.z < objectRadius * objectRadius { value = 105 }
                        }
                    }
                    out[y * width + x] = value
                }
            }
        }
        // Desfoque 3×3 e ruído
        var rng = SplitMix64(seed: seed)
        var bytes = [UInt8](repeating: 0, count: width * height)
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                let soft = (px[i] * 4 + (px[i - 1] + px[i + 1] + px[i - width] + px[i + width]) * 2
                    + px[i - width - 1] + px[i - width + 1] + px[i + width - 1] + px[i + width + 1]) / 16
                bytes[i] = UInt8(max(0, min(255, Double(soft) + (rng.unit() + rng.unit() - 1) * noise * 2)))
            }
        }
        return LumaImage(width: width, height: height, pixels: bytes)
    }

    static func error(_ a: simd_float4x4, _ b: simd_float4x4) -> (mm: Float, degrees: Float) {
        let q = (simd_quatf(a).inverse * simd_quatf(b)).angle
        return (simd_length(a.columns.3.xyz - b.columns.3.xyz) * 1000, min(q, 2 * .pi - q) * 180 / .pi)
    }

    // MARK: Testes

    @Test func codesAreUniqueInAnyRotation() {
        let codes = MatTags.codes
        #expect(codes.count == 34 && MatTags.whiteSquares.count == MatTags.tagsPerMat)
        for (i, a) in codes.enumerated() {
            let turns = MatTags.rotations(a)
            #expect(MatTags.rotations(turns[3])[1] == a)
            for (j, b) in codes.enumerated() {
                for (t, r) in turns.enumerated() where !(i == j && t == 0) {
                    #expect((r ^ b).nonzeroBitCount >= MatTags.minimumDistance)
                }
            }
            // Um bit errado ainda acha a etiqueta certa
            for t in 0..<4 {
                let found = MatTags.match(turns[t] ^ 0b100)
                #expect(found?.id == i && found?.turns == t)
            }
        }
    }

    @Test(arguments: ScanMat.Size.allCases)
    func recoversPoseAroundTheMat(size: ScanMat.Size) throws {
        let d = Float(ScanMat(size: size).width) * 2.2
        for (i, elevation) in [Float(12), 20, 40, 65, 82].enumerated() {
            let truth = Self.pose(azimuth: Float(i) * 77 + 13, elevation: elevation, distance: d, roll: Float(i) * 50)
            let found = try #require(MatTagDetector.detect(in: Self.render(size, camera: truth), intrinsics: Self.k, imageWidth: Self.width),
                                     "elevação \(elevation)")
            let e = Self.error(found.cameraInMat, truth)
            #expect(found.size == size, "o tamanho é reconhecido pelos códigos")
            #expect(e.mm < d * 1000 * 0.012 && e.degrees < 0.8, "elevação \(elevation): \(e), \(found.tags.count) etiquetas")
        }
    }

    /// Objeto de 24 cm de altura no centro, câmera baixa, em toda a volta: a situação em que o tapete redondo falhava.
    @Test func tallObjectDoesNotHideTheMat() {
        var results: [String] = []
        var found = 0, total = 0
        for elevation in [Float(10), 15, 25] {
            for step in 0..<8 {
                let truth = Self.pose(azimuth: Float(step) * 45 + 10, elevation: elevation, distance: 0.45, lookAt: 0.08)
                let image = Self.render(.a4, camera: truth, objectRadius: 0.045, objectHeight: 0.24)
                total += 1
                guard let d = MatTagDetector.detect(in: image, intrinsics: Self.k, imageWidth: Self.width) else {
                    results.append("\(elevation)°/\(step * 45 + 10)°: não achou")
                    continue
                }
                let e = Self.error(d.cameraInMat, truth)
                results.append(String(format: "%.0f°/%d°: %d etiquetas, %.1f mm, %.2f°", elevation, step * 45 + 10, d.tags.count, e.mm, e.degrees))
                if e.mm < 10, e.degrees < 1.5 { found += 1 }
            }
        }
        #expect(found >= total - 1, "\(found)/\(total)\n\(results.joined(separator: "\n"))")
    }

    @Test func ignoresImagesWithoutTheMat() {
        var rng = SplitMix64(seed: 9)
        let noise = LumaImage(width: 640, height: 480, pixels: (0..<640 * 480).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
        #expect(MatTagDetector.detect(in: noise, intrinsics: Self.k, imageWidth: 640) == nil)
    }

    @Test func rememberedPoseSurvivesOcclusion() {
        let pose = Self.pose(azimuth: 0, elevation: 30, distance: 1)
        var fixed = MatPoseTracker(isRotating: false)
        for i in 0..<10 { fixed.observe(pose, at: Double(i) * 0.1) }
        #expect(fixed.current(at: 10) != nil && !fixed.isSeen(at: 10), "parado: vale mesmo sem ver o tapete")
        #expect(fixed.current(at: 60) == nil)
        // Uma leitura maluca não muda nada; várias seguidas significam que o tapete foi movido
        var moved = pose
        moved.columns.3.x += 0.2
        fixed.observe(moved, at: 1)
        #expect(fixed.current(at: 1) == fixed.matInWorld && abs(fixed.matInWorld!.columns.3.x - pose.columns.3.x) < 1e-4)
        for i in 1..<4 { fixed.observe(moved, at: 1 + Double(i) * 0.1) }
        #expect(abs(fixed.matInWorld!.columns.3.x - moved.columns.3.x) < 1e-4)

        var rotating = MatPoseTracker(isRotating: true)
        rotating.observe(pose, at: 0)
        #expect(rotating.current(at: 0.2) != nil && rotating.current(at: 1) == nil)
    }

    @Test func oldCapturesKeepTheRingMat() throws {
        let old = try JSONDecoder().decode(ScanMat.self, from: Data(#"{"size":"a4"}"#.utf8))
        #expect(old.design == .ring && old.height == old.width)
        let new = try JSONDecoder().decode(ScanMat.self, from: JSONEncoder().encode(ScanMat(size: .a3)))
        #expect(new == ScanMat(size: .a3, design: .checker) && abs(new.height - 0.378) < 1e-9)
    }
}
