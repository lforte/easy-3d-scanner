import Testing
import Foundation
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Nitidez, empilhamento de foco e seleção do objeto.
struct CaptureQualityTests {
    static let context = CIContext()

    /// Textura rica (o tapete xadrez), 1440×1920.
    static func texture() -> CIImage {
        let image = CIImage(cgImage: ScanMat().makeImage(pixels: 1440)!)
        return image.cropped(to: CGRect(x: 0, y: 0, width: 1440, height: 1920))
    }

    static func blurred(_ image: CIImage, _ sigma: Double) -> CIImage {
        image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: image.extent)
    }

    static func luma(_ image: CIImage) -> LumaImage {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(image.extent.width), Int(image.extent.height), kCVPixelFormatType_32BGRA, nil, &buffer)
        context.render(image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY)), to: buffer!)
        return LumaImage(buffer!)!
    }

    static func difference(_ a: LumaImage, _ b: LumaImage, margin: Int = 60) -> Double {
        var sum = 0, n = 0
        for y in margin..<(a.height - margin) {
            for x in margin..<(a.width - margin) { sum += abs(Int(a.pixels[y * a.width + x]) - Int(b.pixels[y * a.width + x])); n += 1 }
        }
        return Double(sum) / Double(n)
    }

    @Test func sharpnessSeparatesBlur() {
        let image = Self.texture()
        let sharp = Sharpness.score(Self.luma(image)), soft = Sharpness.score(Self.luma(Self.blurred(image, 2)))
        #expect(sharp > Sharpness.minimum && soft < Sharpness.minimum, "nítida \(sharp), borrada \(soft)")
        // Objeto liso: não dá para julgar, não pode reprovar
        let flat = LumaImage(width: 640, height: 480, pixels: [UInt8](repeating: 128, count: 640 * 480))
        #expect(Sharpness.score(flat) == 1)
    }

    /// Três fotos, cada uma nítida só numa faixa e com um tamanho um pouco diferente, como na troca de foco real.
    @Test func focusStackingRecoversTheWholePicture() throws {
        let truth = Self.texture(), e = truth.extent
        let soft = Self.blurred(truth, 7)
        let shots = (0..<3).map { i -> CIImage in
            let band = CIImage(color: .white).cropped(to: CGRect(x: 0, y: CGFloat(i) * e.height / 3, width: e.width, height: e.height / 3))
            let mask = band.composited(over: CIImage(color: .black).cropped(to: e)).clampedToExtent().applyingGaussianBlur(sigma: 40).cropped(to: e)
            let shot = truth.applyingFilter("CIBlendWithMask", parameters: ["inputBackgroundImage": soft, "inputMaskImage": mask])
            let s = 1 + CGFloat(i - 1) * 0.012 // "respiração" do foco
            return shot.clampedToExtent()
                .transformed(by: .init(translationX: -e.midX, y: -e.midY)).transformed(by: .init(scaleX: s, y: s))
                .transformed(by: .init(translationX: e.midX, y: e.midY)).cropped(to: e)
        }
        let start = Date()
        let fused = Self.luma(try FocusStacker.fuse(shots))
        let seconds = Date().timeIntervalSince(start)
        let reference = Self.luma(truth)
        let before = shots.map { Self.difference(Self.luma($0), reference) }.min()!
        let after = Self.difference(fused, reference)
        #expect(after < before * 0.35, "erro médio: melhor foto sozinha \(before), empilhada \(after), \(seconds) s")
        #expect(Sharpness.score(fused, region: 0.05...0.95) > Sharpness.minimum)
        if let folder = ProcessInfo.processInfo.environment["E3DS_EXPORT_DIR"] {
            try FocusStacker.write(FocusStacker.fuse(shots), copyingFrom: nil, to: URL(fileURLWithPath: folder).appendingPathComponent("empilhada.heic"))
        }
    }

    @Test func stackingRefusesDifferentScenes() {
        let a = Self.texture()
        let b = a.transformed(by: .init(rotationAngle: 0.3)).cropped(to: a.extent).composited(over: CIImage(color: .gray).cropped(to: a.extent))
        #expect(throws: (any Error).self) { try FocusStacker.fuse([b, a, a]) }
        // Só o foco muda: a diferença vista de longe é pequena
        let soft = FocusStacker.mismatch(Self.blurred(a, 7), a), other = FocusStacker.mismatch(b, a)
        #expect(soft < 0.2 && other > 0.5, "foco \(soft), outra cena \(other)")
    }

    @Test func selectionFollowsTheTappedObject() throws {
        // Dois objetos: 1 à esquerda, 2 à direita
        var labels = [UInt8](repeating: 0, count: 100 * 80)
        for y in 20..<50 { for x in 10..<35 { labels[y * 100 + x] = 1 }; for x in 60..<90 { labels[y * 100 + x] = 2 } }
        let map = InstanceMap(width: 100, height: 80, labels: labels)
        #expect(map.label(atX: 0.75, y: 0.4) == 2 && map.label(atX: 0.36, y: 0.4) == 1 && map.label(atX: 0.5, y: 0.9) == nil)
        let picked = try #require(map.selections()[2])
        // Na foto seguinte os números trocam e tudo anda um pouco
        var next = [UInt8](repeating: 0, count: 100 * 80)
        for y in 22..<52 { for x in 13..<38 { next[y * 100 + x] = 2 }; for x in 63..<93 { next[y * 100 + x] = 1 } }
        #expect(InstanceMap(width: 100, height: 80, labels: next).bestMatch(for: picked)?.label == 1)
        // Objeto sumiu: não escolhe outro no lugar
        #expect(InstanceMap(width: 100, height: 80, labels: labels.map { $0 == 1 ? 1 : 0 }).bestMatch(for: picked) == nil)

        // Orientação EXIF 6 (retrato): o canto de cima à esquerda do sensor vai para cima à direita
        let turned = ObjectSelection(x: 0.1, y: 0.2, box: [0, 0.1, 0.2, 0.3]).oriented(exif: 6)
        #expect(abs(turned.x - 0.8) < 1e-9 && abs(turned.y - 0.1) < 1e-9 && abs(turned.box[0] - 0.7) < 1e-9)
        #expect(CaptureSidecars.isSidecar("IMG_0001.selection.json"))
    }
}
