import Foundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
@preconcurrency import AVFoundation

/// Faixa de distância (em metros, a partir da câmera) que contém o objeto de interesse.
nonisolated struct DepthRange: Codable, Sendable, Equatable {
    var near: Float
    var far: Float

    func contains(_ z: Float) -> Bool { z.isFinite && z > 0 && z >= near && z <= far }
}

/// Ajustes do filtro de profundidade escolhidos na tela de captura.
nonisolated struct DepthFilterSettings: Sendable, Equatable {
    /// Filtro ligado: mostra a sobreposição e grava a máscara de cada foto.
    var enabled = true
    /// Faixa automática: começa no objeto mais próximo no centro da imagem.
    var automatic = true
    /// No automático: quanto atrás da superfície mais próxima ainda é objeto (metros).
    var thickness: Float = 0.35
    /// No manual: distância máxima até a câmera (metros).
    var manualFar: Float = 0.8
    /// "Só cabeça": mantém só os `HeadCrop.height` de cima (cabeça e começo do pescoço), medidos em metros.
    /// O tronco fica de fora porque se mexe em relação à cabeça entre as fotos.
    var headOnly = true

    /// Faixa no modo manual.
    var manualRange: DepthRange { DepthRange(near: 0.1, far: manualFar) }

    /// Faixa para um mapa de profundidade (no automático, calculada nele; se falhar, usa `fallback`).
    func range(depth: UnsafeBufferPointer<Float>, width: Int, height: Int, fallback: DepthRange?) -> DepthRange? {
        guard automatic else { return manualRange }
        return DepthMask.autoRange(depth: depth, width: width, height: height, thickness: thickness) ?? fallback
    }
}

nonisolated extension CGImagePropertyOrientation {
    /// A orientação troca largura e altura?
    var transposes: Bool { [.left, .right, .leftMirrored, .rightMirrored].contains(self) }

    /// Ponto bruto normalizado (origem em cima à esquerda) → ponto em pé normalizado (origem em cima à esquerda).
    func upright(_ rx: Float, _ ry: Float) -> (Float, Float) {
        switch self {
        case .up: return (rx, ry)
        case .upMirrored: return (1 - rx, ry)
        case .down: return (1 - rx, 1 - ry)
        case .downMirrored: return (rx, 1 - ry)
        case .leftMirrored: return (ry, rx)          // transposição
        case .right: return (1 - ry, rx)             // gira 90° no sentido horário
        case .rightMirrored: return (1 - ry, 1 - rx) // transposição pela outra diagonal
        case .left: return (ry, 1 - rx)              // gira 90° no sentido anti-horário
        @unknown default: return (rx, ry)
        }
    }
}

/// Recorte do "Só cabeça": uma altura **em metros** a partir do ponto mais alto do objeto.
///
/// Vale para qualquer vista (frente, perfil e costas), porque não depende de achar o rosto. A versão
/// anterior limitava a largura pelo retângulo do rosto (Vision) e completava o cabelo com uma elipse: de
/// perfil a nuca ficava de fora da máscara e um pedaço da parede entrava, e o Mac reconstruía a cabeça
/// sem a parte de trás, com o nariz torto e manchas do fundo na testa.
nonisolated struct HeadCrop: Sendable, Equatable {
    /// Altura mantida: cabeça (~24 cm) e começo do pescoço.
    static let height: Float = 0.26

    /// Orientação EXIF que deixa o mapa de profundidade em pé.
    var orientation: CGImagePropertyOrientation
    /// Distância focal dividida pelo lado maior do mapa (converte pixels em metros).
    var focal: Float = HeadCrop.defaultFocal
    /// Câmera TrueDepth no formato de foto, usada quando o mapa vem sem calibração.
    static let defaultFocal: Float = 0.92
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
        // Só o fundo é excluído. O que estiver mais perto que o centro (um ombro, o nariz fora do centro)
        // também é objeto: cortar ali abria buracos na máscara.
        return DepthRange(near: 0.05, far: nearest + thickness)
    }

    // MARK: - Máscara

    /// Classifica cada pixel: dentro da faixa, mantém só as partes ligadas ao centro da imagem
    /// (ou a maior parte, se nada tocar o centro), preenche os buracos internos e dilata a borda.
    ///
    /// Com `head` ("Só cabeça"): fica só com os `HeadCrop.height` metros de cima da parte escolhida.
    /// - Returns: máscara de `width × height` bytes (255 = objeto, 0 = fundo).
    static func makeMask(depth: UnsafeBufferPointer<Float>, width: Int, height: Int,
                         range: DepthRange, dilation: Int = 2, head: HeadCrop? = nil) -> [UInt8] {
        let count = width * height
        var mask = [UInt8](repeating: 0, count: count)
        guard count > 0, depth.count >= count else { return mask }
        for i in 0..<count where range.contains(depth[i]) { mask[i] = 1 }

        keepCentralParts(&mask, width: width, height: height, onlyBiggest: head != nil)
        if let head {
            keepTop(&mask, depth: depth, width: width, height: height, crop: head)
            // O corte pode soltar pedaços (um ombro mais alto): fica a cabeça, como peça única
            keepBiggestPart(&mask, width: width, height: height)
        }
        guard mask.contains(1) else { return mask }

        fillHoles(&mask, width: width, height: height)
        for _ in 0..<max(0, dilation) { dilate(&mask, width: width, height: height) }
        for i in 0..<count where mask[i] != 0 { mask[i] = 255 }
        return mask
    }

    /// Zera o que fica mais de `HeadCrop.height` abaixo do ponto mais alto do objeto.
    private static func keepTop(_ mask: inout [UInt8], depth: UnsafeBufferPointer<Float>, width: Int, height: Int,
                                crop: HeadCrop) {
        let transposes = crop.orientation.transposes
        let uprightHeight = Float(transposes ? width : height)
        let focal = crop.focal * Float(max(width, height))
        let invW = 1 / Float(width), invH = 1 / Float(height)
        // Altura de cada pixel do objeto em metros, com o zero no centro da imagem (para cima = positivo)
        var heights = [Float](repeating: 0, count: mask.count)
        var values: [Float] = []
        for y in 0..<height {
            for x in 0..<width where mask[y * width + x] == 1 {
                let i = y * width + x
                let (_, uy) = crop.orientation.upright((Float(x) + 0.5) * invW, (Float(y) + 0.5) * invH)
                heights[i] = (0.5 - uy) * uprightHeight * depth[i] / focal
                values.append(heights[i])
            }
        }
        guard values.count > 50 else { return }
        values.sort()
        let top = values[values.count - 1 - values.count / 200] // ignora 0,5% de ruído no alto
        for i in mask.indices where mask[i] == 1 && heights[i] < top - HeadCrop.height { mask[i] = 0 }

    }

    /// Partes conectadas da máscara (vizinhança 4): rótulo de cada pixel (0 = fundo) e tamanho de cada parte.
    private static func parts(_ mask: [UInt8], width: Int, height: Int) -> (labels: [Int32], sizes: [Int]) {
        let count = mask.count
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
        return (labels, sizes)
    }

    /// Fica só com a maior parte conectada.
    private static func keepBiggestPart(_ mask: inout [UInt8], width: Int, height: Int) {
        let (labels, sizes) = parts(mask, width: width, height: height)
        guard let biggest = sizes.indices.dropFirst().max(by: { sizes[$0] < sizes[$1] }) else { return }
        for i in mask.indices { mask[i] = labels[i] == Int32(biggest) ? 1 : 0 }
    }

    /// Fica com as partes que tocam a janela central (o objeto que o usuário enquadrou); com
    /// `onlyBiggest`, só com a maior delas.
    private static func keepCentralParts(_ mask: inout [UInt8], width: Int, height: Int, onlyBiggest: Bool) {
        let count = mask.count
        let (labels, sizes) = parts(mask, width: width, height: height)
        guard sizes.count > 1 else { return }
        // Vetor indexado pelo rótulo (mais rápido que um Set, mesmo sem otimização)
        var keep = [Bool](repeating: false, count: sizes.count)
        let minSize = max(16, count / 2000) // descarta partes minúsculas do centro (ruído)
        let cw = max(1, width / 4), ch = max(1, height / 4)
        for y in (height - ch) / 2..<((height - ch) / 2 + ch) {
            for x in (width - cw) / 2..<((width - cw) / 2 + cw) {
                let l = Int(labels[y * width + x])
                if l != 0, sizes[l] >= minSize { keep[l] = true }
            }
        }
        let keptAny = keep.contains(true)
        if onlyBiggest, keptAny, let best = keep.indices.filter({ keep[$0] }).max(by: { sizes[$0] < sizes[$1] }) {
            keep = keep.indices.map { $0 == best }
        }
        // Se nada tocar o centro, fica a maior parte
        if !keptAny, let biggest = sizes.indices.dropFirst().max(by: { sizes[$0] < sizes[$1] }) {
            keep[biggest] = true
        }
        for i in 0..<count { mask[i] = keep[Int(labels[i])] ? 1 : 0 }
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

    // MARK: - Máscara de uma foto (iPhone na captura; Mac para regerar)

    /// Mapa de profundidade embutido numa foto HEIC/JPEG, em metros, na orientação do sensor.
    static func embeddedDepth(_ source: CGImageSource) -> (values: [Float], width: Int, height: Int, focal: Float?)? {
        for type in [kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity] {
            guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as? [AnyHashable: Any],
                  let depth = try? AVDepthData(fromDictionaryRepresentation: info) else { continue }
            let map = depthValues(depth)
            return (map.values, map.width, map.height, focal(of: depth))
        }
        return nil
    }

    /// Distância focal dividida pelo lado maior da imagem, pela calibração gravada com a profundidade.
    static func focal(of depthData: AVDepthData) -> Float? {
        guard let calibration = depthData.cameraCalibrationData else { return nil }
        let size = calibration.intrinsicMatrixReferenceDimensions
        let side = Float(max(size.width, size.height))
        let f = calibration.intrinsicMatrix.columns.0.x
        return side > 0 && f > 0 ? f / side : nil
    }

    /// Orientação EXIF da foto.
    static func orientation(of source: CGImageSource) -> CGImagePropertyOrientation {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return (props?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
    }

    /// Copia um `AVDepthData` para um vetor compacto de Float (metros), pegando 1 a cada `step` pixels.
    static func depthValues(_ depthData: AVDepthData, step: Int = 1) -> (values: [Float], width: Int, height: Int) {
        let map = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let fw = CVPixelBufferGetWidth(map), fh = CVPixelBufferGetHeight(map)
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        guard let base = CVPixelBufferGetBaseAddress(map), step >= 1 else { return ([], 0, 0) }
        let w = fw / step, h = fh / step
        var out = [Float](repeating: 0, count: w * h)
        out.withUnsafeMutableBufferPointer { dst in
            for y in 0..<h {
                let row = base.advanced(by: y * step * rowBytes).assumingMemoryBound(to: Float.self)
                for x in 0..<w { dst[y * w + x] = row[x * step] }
            }
        }
        return (out, w, h)
    }

    /// Gera a máscara (PNG) de uma foto com profundidade embutida. No automático, a faixa é calculada
    /// na própria foto; `fallback` é usada se não der. Devolve `nil` se a foto não tem profundidade
    /// ou se a máscara sairia vazia (então a foto vai inteira).
    static func photoMaskPNG(source: CGImageSource, settings: DepthFilterSettings, fallback: DepthRange? = nil) -> Data? {
        guard let depth = embeddedDepth(source) else { return nil }
        let head = settings.headOnly ? HeadCrop(orientation: orientation(of: source), focal: depth.focal ?? HeadCrop.defaultFocal) : nil
        return depth.values.withUnsafeBufferPointer { buf -> Data? in
            guard let range = settings.range(depth: buf, width: depth.width, height: depth.height, fallback: fallback) else { return nil }
            let mask = makeMask(depth: buf, width: depth.width, height: depth.height, range: range, head: head)
            guard coverage(mask) >= 0.005 else { return nil }
            return pngData(mask: mask, width: depth.width, height: depth.height)
        }
    }

    /// Há pelo menos uma máscara de profundidade na pasta?
    static func hasMasks(for images: [URL]) -> Bool {
        images.contains { FileManager.default.fileExists(atPath: sidecarURL(forImage: $0).path) }
    }
}
