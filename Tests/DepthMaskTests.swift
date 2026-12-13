import Testing
import Foundation
import CoreVideo
import CoreGraphics
import ImageIO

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

/// Modo "Só cabeça": corte abaixo do queixo, calota do cabelo e cabeça como peça única.
struct HeadOnlyMaskTests {

    /// Pessoa "em pé" de 80×100: cabeça a 0,40 m, pescoço a 0,42 m, tronco a 0,45 m, parede a 1,2 m.
    /// O alto do cabelo não tem medida (NaN), como acontece com o TrueDepth.
    private func uprightDepth(_ x: Int, _ y: Int) -> Float {
        let dx = Float(x - 40), dy = Float(y - 35)
        if y >= 20, dx * dx + dy * dy <= 15 * 15 { return 0.40 }
        if y >= 12, y < 20, dx * dx + dy * dy <= 23 * 23, abs(dx) < 14 { return .nan } // cabelo
        if x >= 35, x < 45, y >= 48, y < 60 { return 0.42 }
        if x >= 10, x < 70, y >= 60 { return 0.45 }
        return 1.2
    }

    /// Rosto de x 28…52 e y 25…50 (em pé, origem em cima), no formato do Vision (origem embaixo).
    private let face = CGRect(x: 28.0 / 80, y: 1 - 50.0 / 100, width: 24.0 / 80, height: 25.0 / 100)

    @Test func cutsBelowChinAndAddsHair() {
        let w = 80, h = 100
        var depth = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w { depth[y * w + x] = uprightDepth(x, y) } }
        let range = DepthRange(near: 0.3, far: 0.7)
        let head = HeadRegion(faceBox: face, orientation: .up)
        let mask = depth.withUnsafeBufferPointer {
            DepthMask.makeMask(depth: $0, width: w, height: h, range: range, dilation: 0, head: head)
        }
        func at(_ x: Int, _ y: Int) -> UInt8 { mask[y * w + x] }
        #expect(at(40, 35) == 255) // rosto
        #expect(at(40, 15) == 255) // alto do cabelo, sem medida
        #expect(at(40, 58) == 0)   // pescoço abaixo do corte
        #expect(at(40, 80) == 0)   // tronco
        #expect(at(5, 5) == 0)     // parede

        // Sem o modo "Só cabeça", pescoço e tronco entram
        let full = depth.withUnsafeBufferPointer {
            DepthMask.makeMask(depth: $0, width: w, height: h, range: range, dilation: 0)
        }
        #expect(full[80 * w + 40] == 255)
    }

    /// Mesma cena gravada pelo sensor deitado (EXIF 6 = `.right`, como o TrueDepth em retrato).
    @Test func worksInSensorOrientation() {
        let uw = 80, uh = 100
        let w = uh, h = uw // bruto: paisagem
        var depth = [Float](repeating: 0, count: w * h)
        // `.right`: em pé (ux, uy) = (h - 1 - y, x)
        for y in 0..<h { for x in 0..<w { depth[y * w + x] = uprightDepth(h - 1 - y, x) } }
        let head = HeadRegion(faceBox: face, orientation: .right)
        let mask = depth.withUnsafeBufferPointer {
            DepthMask.makeMask(depth: $0, width: w, height: h, range: DepthRange(near: 0.3, far: 0.7), dilation: 0, head: head)
        }
        // Ponto em pé (ux, uy) → bruto (x = uy, y = h - 1 - ux)
        func at(_ ux: Int, _ uy: Int) -> UInt8 { mask[(h - 1 - ux) * w + uy] }
        #expect(at(40, 35) == 255)
        #expect(at(40, 15) == 255)
        #expect(at(40, 58) == 0)
        #expect(at(40, 80) == 0)
    }
}

/// Reprocessa uma captura real com as máscaras novas, sem a interface. Só roda com
/// `TEST_RUNNER_EASY3D_REPROCESS_IMAGES=<pasta com HEIC>` e `TEST_RUNNER_EASY3D_REPROCESS_OUT=<pasta de saída>`.
struct ReprocessCaptureTests {

    @Test func reprocessWithHeadOnlyMasks() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let input = env["EASY3D_REPROCESS_IMAGES"], let output = env["EASY3D_REPROCESS_OUT"] else { return }
        let source = URL(fileURLWithPath: input), out = URL(fileURLWithPath: output)
        let images = out.appendingPathComponent("Images")
        try? FileManager.default.removeItem(at: images)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        let previews = out.appendingPathComponent("previas")
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)

        // Copia fotos e gravidade (a máscara antiga fica de fora) e gera as máscaras novas
        var faces = 0, masks = 0
        var lastHead: HeadRegion?
        let photos = PhotogrammetryEngine.imageURLs(in: source)
        for (i, photo) in photos.enumerated() {
            let dest = images.appendingPathComponent(photo.lastPathComponent)
            try FileManager.default.copyItem(at: photo, to: dest)
            let gravity = GravityInfo.sidecarURL(forImage: photo)
            if FileManager.default.fileExists(atPath: gravity.path) {
                try FileManager.default.copyItem(at: gravity, to: GravityInfo.sidecarURL(forImage: dest))
            }
            guard let src = CGImageSourceCreateWithURL(dest as CFURL, nil) else { continue }
            // Como no iPhone: sem rosto nesta foto, vale o da foto anterior
            let detected = DepthMask.detectHead(in: src)
            if detected != nil { faces += 1 }
            if let png = DepthMask.photoMaskPNG(source: src, settings: DepthFilterSettings(), head: .some(detected),
                                                fallbackHead: lastHead) {
                try png.write(to: DepthMask.sidecarURL(forImage: dest))
                masks += 1
                if i % 30 == 0 || i == 121 || i == 61 { try png.write(to: previews.appendingPathComponent(photo.deletingPathExtension().lastPathComponent + "_mask.png")) }
            }
            if let detected { lastHead = detected }
        }
        print("REPROCESS fotos=\(photos.count) rostos=\(faces) mascaras=\(masks)")
        if env["EASY3D_MASKS_ONLY"] != nil { return }

        let model = out.appendingPathComponent("modelo.usdz")
        var request = ReconstructionRequest(mode: .trueDepth)
        request.quality = .full
        let start = Date()
        for try await event in PhotogrammetryEngine.reconstruct(imagesFolder: images, outputURL: model, request: request) {
            if case .message(let m) = event { print("REPROCESS msg: \(m)") }
        }
        print("REPROCESS tempo=\(Int(Date().timeIntervalSince(start))) s")
        for (label, url) in [("depois", model)] + (env["EASY3D_REPROCESS_BEFORE"].map { [("antes", URL(fileURLWithPath: $0))] } ?? []) {
            let mesh = try MeshLoader.load(url: url)
            let b = mesh.bounds
            let size = (b.max - b.min) * 100
            let parts = mesh.connectedComponents().map(\.count).sorted(by: >)
            print(String(format: "REPROCESS %@: %.1f × %.1f × %.1f cm, %d triângulos, partes (triângulos): %@",
                         label, size.x, size.y, size.z, mesh.triangles.count, "\(parts.prefix(5))"))
        }
    }
}
