import Foundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import Vision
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
    /// "Só cabeça": acha o rosto (Vision), corta um pouco abaixo do queixo e estende até o alto do cabelo.
    /// Evita o pescoço aberto (o tronco se mexe em relação à cabeça e o queixo esconde o pescoço).
    var headOnly = true

    /// Faixa no modo manual.
    var manualRange: DepthRange { DepthRange(near: 0.1, far: manualFar) }

    /// Faixa para um mapa de profundidade (no automático, calculada nele; se falhar, usa `fallback`).
    func range(depth: UnsafeBufferPointer<Float>, width: Int, height: Int, fallback: DepthRange?) -> DepthRange? {
        guard automatic else { return manualRange }
        return DepthMask.autoRange(depth: depth, width: width, height: height, thickness: thickness) ?? fallback
    }
}

/// Região da cabeça, a partir do retângulo do rosto encontrado pelo Vision.
///
/// O mapa de profundidade fica na orientação do sensor ("bruta"); o rosto é detectado com a orientação
/// que deixa a imagem em pé. Para cada pixel bruto, calculamos onde ele cai na imagem em pé e
/// comparamos com o rosto: assim "abaixo do queixo" e "alto da cabeça" funcionam em qualquer orientação.
nonisolated struct HeadRegion: Sendable, Equatable {
    /// Retângulo do rosto, normalizado na imagem em pé, origem embaixo à esquerda (como o Vision devolve).
    var faceBox: CGRect
    /// Orientação EXIF que deixa a imagem bruta em pé (a mesma passada ao Vision).
    var orientation: CGImagePropertyOrientation
    /// Inclinação da cabeça no plano da imagem (radianos, como o Vision devolve; 0 = reta).
    var roll: Float = 0

    /// Sinal da inclinação do Vision na imagem em pé com y para baixo (conferido com fotos reais).
    static let rollSign: Float = 1

    /// A orientação troca largura e altura?
    var transposes: Bool { [.left, .right, .leftMirrored, .rightMirrored].contains(orientation) }

    /// Ponto bruto normalizado (origem em cima à esquerda) → ponto em pé normalizado (origem em cima à esquerda).
    func upright(_ rx: Float, _ ry: Float) -> (Float, Float) {
        switch orientation {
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

    /// Geometria da cabeça em pixels da imagem em pé.
    struct Geometry {
        var uprightWidth: Float, uprightHeight: Float
        var centerX: Float, faceTop: Float, faceBottom: Float, faceWidth: Float, faceHeight: Float
        var cosRoll: Float = 1, sinRoll: Float = 0

        /// Linha de corte: um pouco abaixo do queixo.
        var cutY: Float { faceBottom + 0.1 * faceHeight }

        /// Desfaz a inclinação da cabeça: gira o ponto em torno do centro do rosto,
        /// para que "abaixo do queixo" siga o eixo da cabeça e não o da imagem.
        func straight(_ x: Float, _ y: Float) -> (Float, Float) {
            let cy = (faceTop + faceBottom) / 2
            let px = x - centerX, py = y - cy
            return (centerX + px * cosRoll + py * sinRoll, cy - px * sinRoll + py * cosRoll)
        }

        /// Pixel dentro da região da cabeça? Sem limite para cima (o fundo já sai pela distância, e olhando
        /// para baixo o alto da cabeça fica bem acima do rosto); da altura dos olhos até o queixo a largura
        /// estreita (olhando para baixo, os ombros ficam na altura do queixo); abaixo do queixo, só o pescoço.
        func allowed(_ x0: Float, _ y0: Float) -> Bool {
            let (x, y) = straight(x0, y0)
            guard y <= cutY else { return false }
            let eyes = faceTop + 0.5 * faceHeight
            let half: Float
            if y <= eyes {
                half = 0.85 * faceWidth
            } else if y <= faceBottom {
                let t = (y - eyes) / max(1, faceBottom - eyes)
                half = (0.85 - 0.35 * t) * faceWidth
            } else {
                half = 0.35 * faceWidth
            }
            return abs(x - centerX) <= half
        }

        /// Calota do alto da cabeça (cabelo, que o TrueDepth mede mal): metade de cima de uma elipse
        /// que vai de ~0,55 rosto acima do topo do retângulo até a altura dos olhos.
        func hair(_ x0: Float, _ y0: Float) -> Bool {
            let (x, y) = straight(x0, y0)
            guard y < faceTop + 0.35 * faceHeight else { return false }
            let cy = faceTop + 0.2 * faceHeight
            let dx = (x - centerX) / (0.56 * faceWidth), dy = (y - cy) / (0.7 * faceHeight)
            return dx * dx + dy * dy <= 1
        }

        /// Miolo do rosto: semente para escolher a parte conectada que é a cabeça.
        func seed(_ x0: Float, _ y0: Float) -> Bool {
            let (x, y) = straight(x0, y0)
            return abs(x - centerX) < 0.25 * faceWidth && y > faceTop + 0.2 * faceHeight && y < faceBottom - 0.2 * faceHeight
        }
    }

    func geometry(width: Int, height: Int) -> Geometry {
        let uw = Float(transposes ? height : width), uh = Float(transposes ? width : height)
        let x0 = Float(faceBox.minX) * uw, x1 = Float(faceBox.maxX) * uw
        let top = (1 - Float(faceBox.maxY)) * uh, bottom = (1 - Float(faceBox.minY)) * uh
        return Geometry(uprightWidth: uw, uprightHeight: uh, centerX: (x0 + x1) / 2, faceTop: top, faceBottom: bottom,
                        faceWidth: x1 - x0, faceHeight: bottom - top,
                        cosRoll: cos(roll * Self.rollSign), sinRoll: sin(roll * Self.rollSign))
    }

    /// Detecta o maior rosto da imagem (Vision, no aparelho, sem rede).
    static func detect(handler: VNImageRequestHandler, orientation: CGImagePropertyOrientation) -> HeadRegion? {
        let request = VNDetectFaceRectanglesRequest()
        request.revision = VNDetectFaceRectanglesRequestRevision3 // traz a inclinação (roll)
        guard (try? handler.perform([request])) != nil,
              let face = request.results?.max(by: { $0.boundingBox.width * $0.boundingBox.height
                                                    < $1.boundingBox.width * $1.boundingBox.height }),
              face.confidence > 0.5 else { return nil }
        return HeadRegion(faceBox: face.boundingBox, orientation: orientation, roll: face.roll?.floatValue ?? 0)
    }

    static func detect(in image: CGImage, orientation: CGImagePropertyOrientation) -> HeadRegion? {
        detect(handler: VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:]), orientation: orientation)
    }

    static func detect(in buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> HeadRegion? {
        detect(handler: VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation, options: [:]), orientation: orientation)
    }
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
    ///
    /// Com `head` ("Só cabeça"): corta um pouco abaixo do queixo, acrescenta a calota do cabelo
    /// e a semente passa a ser o miolo do rosto, então a cabeça sai como uma peça única.
    /// - Returns: máscara de `width × height` bytes (255 = objeto, 0 = fundo).
    static func makeMask(depth: UnsafeBufferPointer<Float>, width: Int, height: Int,
                         range: DepthRange, dilation: Int = 2, head: HeadRegion? = nil) -> [UInt8] {
        let count = width * height
        var mask = [UInt8](repeating: 0, count: count)
        guard count > 0, depth.count >= count else { return mask }
        for i in 0..<count where range.contains(depth[i]) { mask[i] = 1 }

        // Só cabeça: posição de cada pixel na imagem em pé (calculada uma vez)
        var seed: [Bool]? = nil
        if let head {
            let g = head.geometry(width: width, height: height)
            var seeds = [Bool](repeating: false, count: count)
            let invW = 1 / Float(width), invH = 1 / Float(height)
            for y in 0..<height {
                for x in 0..<width {
                    let (nx, ny) = head.upright((Float(x) + 0.5) * invW, (Float(y) + 0.5) * invH)
                    let ux = nx * g.uprightWidth, uy = ny * g.uprightHeight
                    let i = y * width + x
                    if !g.allowed(ux, uy) { mask[i] = 0; continue }
                    if g.hair(ux, uy) { mask[i] = 1 }
                    if mask[i] == 1, g.seed(ux, uy) { seeds[i] = true }
                }
            }
            seed = seeds
        }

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

        // Partes que tocam a janela central (o objeto que o usuário enquadrou) ou, no "Só cabeça",
        // o miolo do rosto. Vetor indexado pelo rótulo (mais rápido que um Set, mesmo sem otimização).
        var keep = [Bool](repeating: false, count: sizes.count)
        let minSize = max(16, count / 2000) // descarta partes minúsculas do centro (ruído)
        var keptAny = false
        if let seed {
            // Só a maior parte que toca o rosto: a cabeça sai como uma peça única
            var best = 0
            for i in 0..<count where seed[i] {
                let l = Int(labels[i])
                if l != 0, sizes[l] > sizes[best] { best = l }
            }
            if best != 0 { keep[best] = true; keptAny = true }
        } else {
            let cw = max(1, width / 4), ch = max(1, height / 4)
            for y in (height - ch) / 2..<((height - ch) / 2 + ch) {
                for x in (width - cw) / 2..<((width - cw) / 2 + cw) {
                    let l = Int(labels[y * width + x])
                    if l != 0, !keep[l], sizes[l] >= minSize { keep[l] = true; keptAny = true }
                }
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

    // MARK: - Máscara de uma foto (iPhone na captura; Mac para regerar)

    /// Mapa de profundidade embutido numa foto HEIC/JPEG, em metros, na orientação do sensor.
    static func embeddedDepth(_ source: CGImageSource) -> (values: [Float], width: Int, height: Int)? {
        for type in [kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity] {
            guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as? [AnyHashable: Any],
                  let depth = try? AVDepthData(fromDictionaryRepresentation: info) else { continue }
            return depthValues(depth)
        }
        return nil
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

    /// Procura o rosto numa foto (miniatura na orientação do sensor + orientação EXIF para o Vision).
    static func detectHead(in source: CGImageSource) -> HeadRegion? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let exif = (props?[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 1024,
                                        kCGImageSourceCreateThumbnailWithTransform: false]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return HeadRegion.detect(in: thumb, orientation: exif)
    }

    /// Gera a máscara (PNG) de uma foto com profundidade embutida. No automático, a faixa é calculada
    /// na própria foto; `fallback` é usada se não der. Devolve `nil` se a foto não tem profundidade
    /// ou se a máscara sairia vazia (então a foto vai inteira).
    /// - Parameter fallbackHead: rosto de uma foto vizinha, usado se o Vision não achar o rosto nesta
    ///   (perfil, rosto virado): sem ele, o tronco voltaria para a máscara.
    static func photoMaskPNG(source: CGImageSource, settings: DepthFilterSettings, fallback: DepthRange? = nil,
                             head detected: HeadRegion?? = nil, fallbackHead: HeadRegion? = nil) -> Data? {
        guard let depth = embeddedDepth(source) else { return nil }
        let head = settings.headOnly ? ((detected ?? detectHead(in: source)) ?? fallbackHead) : nil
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
