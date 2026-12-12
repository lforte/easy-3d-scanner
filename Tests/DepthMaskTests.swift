import Testing
import Foundation
import CoreVideo

/// Testes do filtro de profundidade: faixa automática, máscara e arquivo enviado ao Mac.
struct DepthMaskTests {

    /// Cena 64×48: parede a 1,2 m, objeto (quadrado com um buraco sem medida) a 0,4 m no centro
    /// e um objeto solto a 0,45 m no canto (mesma distância, mas longe do centro).
    private func scene() -> (depth: [Float], w: Int, h: Int) {
        let w = 64, h = 48
        var d = [Float](repeating: 1.2, count: w * h)
        for y in 14..<34 { for x in 22..<42 { d[y * w + x] = 0.4 + Float(x - 22) * 0.005 } }
        d[24 * w + 32] = .nan // buraco sem medida dentro do objeto
        for y in 2..<8 { for x in 2..<8 { d[y * w + x] = 0.45 } }
        return (d, w, h)
    }

    @Test func autoRangeStartsAtNearestCenterSurface() throws {
        let s = scene()
        let range = try #require(s.depth.withUnsafeBufferPointer {
            DepthMask.autoRange(depth: $0, width: s.w, height: s.h, thickness: 0.3)
        })
        #expect(abs(range.near - 0.36) < 0.02)
        #expect(abs(range.far - 0.70) < 0.02)
    }

    @Test func maskKeepsCenterObjectOnly() {
        let s = scene()
        let mask = s.depth.withUnsafeBufferPointer {
            DepthMask.makeMask(depth: $0, width: s.w, height: s.h, range: DepthRange(near: 0.3, far: 0.7), dilation: 0)
        }
        #expect(mask[24 * s.w + 30] == 255)  // objeto
        #expect(mask[24 * s.w + 32] == 255)  // buraco interno preenchido
        #expect(mask[4 * s.w + 4] == 0)      // objeto solto do canto descartado
        #expect(mask[40 * s.w + 60] == 0)    // parede
        #expect(abs(DepthMask.coverage(mask) - 400.0 / Double(s.w * s.h)) < 0.001)
    }

    @Test func maskFileRoundTripScalesToPhotoSize() throws {
        let s = scene()
        let mask = s.depth.withUnsafeBufferPointer {
            DepthMask.makeMask(depth: $0, width: s.w, height: s.h, range: DepthRange(near: 0.3, far: 0.7), dilation: 0)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("IMG_0001.HEIC")
        let png = try #require(DepthMask.pngData(mask: mask, width: s.w, height: s.h))
        try png.write(to: DepthMask.sidecarURL(forImage: image))

        // A máscara vai para o Mac como arquivo auxiliar, sem contar como foto
        #expect(CaptureSidecars.isSidecar("IMG_0001.depthmask"))
        #expect(PhotogrammetryEngine.imageURLs(in: folder).isEmpty)
        #expect(DepthMask.hasMasks(for: [image]))

        // Foto 4× maior que o mapa de profundidade
        let buffer = try #require(DepthMask.loadPixelBuffer(forImage: image, width: s.w * 4, height: s.h * 4))
        #expect(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        let row = CVPixelBufferGetBytesPerRow(buffer)
        func value(_ x: Int, _ y: Int) -> UInt8 { base.advanced(by: y * row + x).load(as: UInt8.self) }
        #expect(value(30 * 4, 24 * 4) == 255) // objeto (linha 0 = topo, como na foto)
        #expect(value(4 * 4, 4 * 4) == 0)
        #expect(value(60 * 4, 40 * 4) == 0)

        // Trabalho antigo, sem máscara: nada muda
        let other = folder.appendingPathComponent("IMG_0002.HEIC")
        #expect(DepthMask.loadPixelBuffer(forImage: other, width: 10, height: 10) == nil)
    }
}
