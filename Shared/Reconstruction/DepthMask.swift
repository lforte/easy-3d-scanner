import Foundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

/// Faixa de distância (em metros, a partir da câmera) que contém o objeto de interesse.
nonisolated struct DepthRange: Codable, Sendable, Equatable {
    var near: Float
    var far: Float

    func contains(_ z: Float) -> Bool { z.isFinite && z > 0 && z >= near && z <= far }
}

/// "Filtro de Profundidade": isola o objeto pela distância até a câmera (TrueDepth/LiDAR).
///
/// No iPhone, gera a máscara de cada foto a partir do mapa de profundidade e grava ao lado da foto
/// (`IMG_0001.depthmask`, conteúdo PNG em tons de cinza, 255 = objeto). A máscara fica na mesma
/// orientação do mapa de profundidade embutido no HEIC (a do sensor), que é a orientação em que o Mac
/// lê a foto. No Mac, ela vira o `PhotogrammetrySample.objectMask`.
///
/// A extensão própria (e não `.png`) garante que versões antigas do Studio não a confundam com uma foto.
nonisolated enum DepthMask {

    static let sidecarSuffix = ".depthmask"

    static func sidecarURL(forImage image: URL) -> URL {
        image.deletingPathExtension().appendingPathExtension("depthmask")
    }

    // MARK: - Faixa automática

    /// Estima a faixa do objeto: a superfície mais próxima na região central da imagem
    /// (percentil baixo, para ignorar ruído) até `thickness` metros atrás dela.
    /// - Parameters:
    ///   - depth: profundidades em metros (0/NaN = sem medida), linha a linha.
    ///   - centerFraction: lado da janela central, como fração da imagem.
    static func autoRange(depth: UnsafeBufferPointer<Float>, width: Int, height: Int,
                          thickness: Float, centerFraction: Float = 0.35) -> DepthRange? {
        let cw = max(1, Int(Float(width) * centerFraction)), ch = max(1, Int(Float(height) * centerFraction))
        let x0 = (width - cw) / 2, y0 = (height - ch) / 2
        var values: [Float] = []
        values.reserveCapacity(cw * ch / 4 + 1)
        // Amostra 1 a cada 2 pixels em cada direção: suficiente e 4× mais barato
        for y in stride(from: y0, to: y0 + ch, by: 2) {
            for x in stride(from: x0, to: x0 + cw, by: 2) {
                let z = depth[y * width + x]
                if z.isFinite, z > 0.05, z < 5 { values.append(z) }
            }
        }
        // Precisa de medidas suficientes para não reagir a poucos pixels de ruído
        guard values.count >= 20 else { return nil }
        values.sort()
        let nearest = values[values.count * 5 / 100]
        return DepthRange(near: max(0.05, nearest - 0.04), far: nearest + thickness)
    }

    // MARK: - Máscara

    /// Classifica cada pixel: dentro da faixa, mantém só as partes ligadas ao centro da imagem
    /// (ou a maior parte, se nada tocar o centro), preenche os buracos internos e dilata a borda.
    /// - Returns: máscara de `width × height` bytes (255 = objeto, 0 = fundo).
    static func makeMask(depth: UnsafeBufferPointer<Float>, width: Int, height: Int,
                         range: DepthRange, dilation: Int = 2) -> [UInt8] {
        let count = width * height
        var mask = [UInt8](repeating: 0, count: count)
        guard count > 0, depth.count >= count else { return mask }
        for i in 0..<count where range.contains(depth[i]) { mask[i] = 1 }

        // Rótulos das partes conectadas (vizinhança 4)
        var labels = [Int32](repeating: 0, count: count)
        var sizes: [Int] = [0]
        var stack: [Int] = []
        stack.reserveCapacity(1024)
        for start in 0..<count where mask[start] == 1 && labels[start] == 0 {
            let label = Int32(sizes.count)
            var size = 0
            labels[start] = label
            stack.append(start)
            while let p = stack.popLast() {
                size += 1
                let x = p % width, y = p / width
                if x > 0, mask[p - 1] == 1, labels[p - 1] == 0 { labels[p - 1] = label; stack.append(p - 1) }
                if x < width - 1, mask[p + 1] == 1, labels[p + 1] == 0 { labels[p + 1] = label; stack.append(p + 1) }
                if y > 0, mask[p - width] == 1, labels[p - width] == 0 { labels[p - width] = label; stack.append(p - width) }
                if y < height - 1, mask[p + width] == 1, labels[p + width] == 0 { labels[p + width] = label; stack.append(p + width) }
            }
            sizes.append(size)
        }
        guard sizes.count > 1 else { return mask }

        // Partes que tocam a janela central (o objeto que o usuário enquadrou).
        // Vetor indexado pelo rótulo (mais rápido que um Set, mesmo sem otimização do compilador).
        var keep = [Bool](repeating: false, count: sizes.count)
        let minSize = max(16, count / 2000) // descarta partes minúsculas do centro (ruído)
        let cw = max(1, width / 4), ch = max(1, height / 4)
        var keptAny = false
        for y in (height - ch) / 2..<((height - ch) / 2 + ch) {
            for x in (width - cw) / 2..<((width - cw) / 2 + cw) {
                let l = Int(labels[y * width + x])
                if l != 0, !keep[l], sizes[l] >= minSize { keep[l] = true; keptAny = true }
            }
        }
        // Se nada tocar o centro, fica a maior parte
        if !keptAny, let biggest = sizes.indices.dropFirst().max(by: { sizes[$0] < sizes[$1] }) {
            keep[biggest] = true
        }
        for i in 0..<count { mask[i] = keep[Int(labels[i])] ? 1 : 0 }

        fillHoles(&mask, width: width, height: height)
        for _ in 0..<max(0, dilation) { dilate(&mask, width: width, height: height) }
        for i in 0..<count where mask[i] != 0 { mask[i] = 255 }
        return mask
    }

    /// Fundo alcançável a partir da borda continua fundo; o resto (buracos internos) vira objeto.
    private static func fillHoles(_ mask: inout [UInt8], width: Int, height: Int) {
        var outside = [Bool](repeating: false, count: mask.count)
        var stack: [Int] = []
        func push(_ p: Int) {
            if mask[p] == 0, !outside[p] { outside[p] = true; stack.append(p) }
        }
        for x in 0..<width { push(x); push((height - 1) * width + x) }
        for y in 0..<height { push(y * width); push(y * width + width - 1) }
        while let p = stack.popLast() {
            let x = p % width, y = p / width
            if x > 0 { push(p - 1) }
            if x < width - 1 { push(p + 1) }
            if y > 0 { push(p - width) }
            if y < height - 1 { push(p + width) }
        }
        for i in 0..<mask.count where !outside[i] { mask[i] = 1 }
    }

    /// Dilatação de 1 pixel (cruz): dá uma pequena margem ao redor do objeto.
    private static func dilate(_ mask: inout [UInt8], width: Int, height: Int) {
        let src = mask
        for y in 0..<height {
            for x in 0..<width where src[y * width + x] == 0 {
                let p = y * width + x
                if (x > 0 && src[p - 1] != 0) || (x < width - 1 && src[p + 1] != 0)
                    || (y > 0 && src[p - width] != 0) || (y < height - 1 && src[p + width] != 0) {
                    mask[p] = 1
                }
            }
        }
    }

    /// Fração da imagem coberta pelo objeto (0…1).
    static func coverage(_ mask: [UInt8]) -> Double {
        guard !mask.isEmpty else { return 0 }
        return Double(mask.reduce(0) { $0 + ($1 != 0 ? 1 : 0) }) / Double(mask.count)
    }

    // MARK: - Arquivo

    /// Codifica a máscara como PNG em tons de cinza (8 bits).
    static func pngData(mask: [UInt8], width: Int, height: Int) -> Data? {
        guard mask.count == width * height,
              let provider = CGDataProvider(data: Data(mask) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Carrega a máscara de uma foto (se existir), redimensionada para `width × height`,
    /// no formato que o `PhotogrammetrySample.objectMask` espera (OneComponent8, 255 = objeto).
    /// Máscaras quase vazias são ignoradas (`nil`), para não descartar a foto inteira.
    static func loadPixelBuffer(forImage image: URL, width: Int, height: Int, minCoverage: Double = 0.005) -> CVPixelBuffer? {
        let url = sidecarURL(forImage: image)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgMask = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_OneComponent8, nil, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        // Ampliação suave e depois limiar: borda sem "degraus" do mapa de 640×480
        ctx.interpolationQuality = .medium
        ctx.draw(cgMask, in: CGRect(x: 0, y: 0, width: width, height: height))
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        var inside = 0
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let on = row[x] >= 128
                row[x] = on ? 255 : 0
                if on { inside += 1 }
            }
        }
        guard Double(inside) / Double(width * height) >= minCoverage else { return nil }
        return buffer
    }

    /// Há pelo menos uma máscara de profundidade na pasta?
    static func hasMasks(for images: [URL]) -> Bool {
        images.contains { FileManager.default.fileExists(atPath: sidecarURL(forImage: $0).path) }
    }
}
