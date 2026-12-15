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

    @Test func autoRangeExcludesOnlyTheBackground() throws {
        let s = scene()
        let range = try #require(s.depth.withUnsafeBufferPointer {
            DepthMask.autoRange(depth: $0, width: s.w, height: s.h, thickness: 0.3)
        })
        // O que estiver mais perto que o centro (um ombro) continua sendo objeto
        #expect(range.contains(0.25))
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

/// Modo "Só cabeça": corte em metros a partir do alto, igual de frente, de perfil e de costas.
struct HeadOnlyMaskTests {

    /// Pessoa "em pé" de 80×100 a ~0,45 m, com focal de 92 pixels (1 pixel ≈ 5 mm):
    /// cabeça de 24 × 18 cm, pescoço, tronco e parede a 1,2 m. De perfil a nuca vai longe do rosto.
    private func uprightDepth(_ x: Int, _ y: Int) -> Float {
        let dx = Float(x - 40) / 18, dy = Float(y - 32) / 24
        if dx * dx + dy * dy <= 1 { return 0.45 }        // cabeça: y 8…56
        if x >= 32, x < 48, y >= 50, y < 68 { return 0.46 } // pescoço
        if x >= 8, x < 72, y >= 68 { return 0.42 }       // tronco, mais perto que a cabeça
        return 1.2
    }

    private func mask(_ orientation: CGImagePropertyOrientation) -> UprightMask {
        let uw = 80, uh = 100
        let sensor = orientation == .right
        let w = sensor ? uh : uw, h = sensor ? uw : uh
        var depth = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                // `.right`: em pé (ux, uy) = (h - 1 - y, x)
                let ux = sensor ? h - 1 - y : x, uy = sensor ? x : y
                depth[y * w + x] = uprightDepth(ux, uy)
            }
        }
        let head = HeadCrop(orientation: orientation, focal: 0.92)
        let m = depth.withUnsafeBufferPointer {
            DepthMask.makeMask(depth: $0, width: w, height: h, range: DepthRange(near: 0.05, far: 0.8), dilation: 0, head: head)
        }
        return UprightMask(mask: m, width: w, height: h, sensor: sensor)
    }

    /// Lê a máscara pelas coordenadas da imagem em pé.
    struct UprightMask {
        var mask: [UInt8], width: Int, height: Int, sensor: Bool
        func at(_ ux: Int, _ uy: Int) -> UInt8 { sensor ? mask[(height - 1 - ux) * width + uy] : mask[uy * width + ux] }
    }

    @Test(arguments: [CGImagePropertyOrientation.up, .right]) func keepsWholeHeadAndDropsTorso(_ o: CGImagePropertyOrientation) {
        let m = mask(o)
        #expect(m.at(40, 32) == 255)  // centro da cabeça
        #expect(m.at(24, 32) == 255)  // lado esquerdo (a nuca, de perfil)
        #expect(m.at(56, 32) == 255)  // lado direito
        #expect(m.at(40, 54) == 255)  // queixo e começo do pescoço
        #expect(m.at(40, 85) == 0)    // tronco, mesmo estando mais perto que a cabeça
        #expect(m.at(3, 5) == 0)      // parede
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
        var masks = 0
        let photos = PhotogrammetryEngine.imageURLs(in: source)
        for (i, photo) in photos.enumerated() {
            let dest = images.appendingPathComponent(photo.lastPathComponent)
            try FileManager.default.copyItem(at: photo, to: dest)
            let gravity = GravityInfo.sidecarURL(forImage: photo)
            if FileManager.default.fileExists(atPath: gravity.path) {
                try FileManager.default.copyItem(at: gravity, to: GravityInfo.sidecarURL(forImage: dest))
            }
            guard let src = CGImageSourceCreateWithURL(dest as CFURL, nil),
                  let png = DepthMask.photoMaskPNG(source: src, settings: DepthFilterSettings()) else { continue }
            try png.write(to: DepthMask.sidecarURL(forImage: dest))
            masks += 1
            if i % 30 == 0 { try png.write(to: previews.appendingPathComponent(photo.deletingPathExtension().lastPathComponent + "_mask.png")) }
        }
        print("REPROCESS fotos=\(photos.count) mascaras=\(masks)")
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
