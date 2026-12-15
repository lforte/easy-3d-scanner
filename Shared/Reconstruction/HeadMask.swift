import Foundation
import CoreGraphics
import CoreVideo
import ImageIO
@preconcurrency import AVFoundation

nonisolated extension CGImagePropertyOrientation {
    /// Altura (0 = alto, 1 = baixo) na imagem em pé de um ponto bruto normalizado (origem em cima à esquerda).
    func uprightY(_ rx: Float, _ ry: Float) -> Float {
        switch self {
        case .up, .upMirrored: return ry
        case .down, .downMirrored: return 1 - ry
        case .right, .leftMirrored: return rx
        case .left, .rightMirrored: return 1 - rx
        @unknown default: return ry
        }
    }

    /// A orientação troca largura e altura?
    var transposes: Bool { [.left, .right, .leftMirrored, .rightMirrored].contains(self) }
}

/// Máscara "Só a cabeça" das fotos TrueDepth processadas no Mac.
///
/// O tronco se mexe em relação à cabeça entre as fotos. Com os dois na mesma reconstrução, o nariz e a
/// nuca podem sair deformados ou em pedaços. A máscara usa a profundidade embutida em cada foto para
/// separar a pessoa do fundo e fica só com os `headHeight` metros de cima. A altura é medida em metros, e não
/// pelo rosto, para valer igual de frente, de perfil e de costas.
///
/// Roda no Mac, a partir da própria foto: vale também para capturas antigas e não aumenta o envio.
nonisolated enum HeadMask {
    /// Altura mantida a partir do ponto mais alto, em metros: cabeça e começo do pescoço.
    static let headHeight: Float = 0.26
    /// Recorte maior, até os ombros, para quando as fotos de costas não se alinham só pela cabeça.
    static let bustHeight: Float = 0.40
    /// Quanto atrás da superfície mais próxima do centro ainda é objeto, em metros.
    static let thickness: Float = 0.35
    /// Distância focal dividida pelo lado maior do mapa, usada quando a foto vem sem calibração.
    static let defaultFocal: Float = 0.92
    /// Abaixo disso a máscara é descartada e a foto vai inteira.
    static let minimumCoverage = 0.005

    // MARK: - Máscara de uma foto

    /// Máscara (OneComponent8, 255 = cabeça) no tamanho `width` × `height` da foto, na orientação do sensor.
    /// Devolve `nil` se a foto não tem profundidade ou se a máscara sairia quase vazia.
    static func pixelBuffer(forImage url: URL, width: Int, height: Int, keeping keptHeight: Float = headHeight) -> CVPixelBuffer? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let depthData = CaptureFrameIO.depthData(from: source) else { return nil }
        let depth = values(of: depthData)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)
            .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) } ?? .up
        guard let mask = make(depth: depth.values, width: depth.width, height: depth.height,
                              orientation: orientation, focal: focal(of: depthData) ?? defaultFocal,
                              keeping: keptHeight) else { return nil }
        return scaled(mask, width: depth.width, height: depth.height, toWidth: width, toHeight: height)
    }

    /// Distância focal dividida pelo lado maior da imagem, pela calibração gravada com a profundidade.
    private static func focal(of depthData: AVDepthData) -> Float? {
        guard let calibration = depthData.cameraCalibrationData else { return nil }
        let size = calibration.intrinsicMatrixReferenceDimensions
        let side = Float(max(size.width, size.height)), f = calibration.intrinsicMatrix.columns.0.x
        return side > 0 && f > 0 ? f / side : nil
    }

    /// Mapa de profundidade em metros, linha a linha (0 ou NaN = sem medida).
    private static func values(of depthData: AVDepthData) -> (values: [Float], width: Int, height: Int) {
        let map = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), rowBytes = CVPixelBufferGetBytesPerRow(map)
        guard let base = CVPixelBufferGetBaseAddress(map) else { return ([], 0, 0) }
        var out: [Float] = []
        out.reserveCapacity(w * h)
        for y in 0..<h {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float.self)
            out.append(contentsOf: UnsafeBufferPointer(start: row, count: w))
        }
        return (out, w, h)
    }

    // MARK: - Cálculo

    /// Máscara da cabeça sobre o mapa de profundidade (255 = cabeça, 0 = resto), ou `nil` se não der para isolar.
    static func make(depth: [Float], width: Int, height: Int, orientation: CGImagePropertyOrientation,
                     focal: Float = defaultFocal, keeping keptHeight: Float = headHeight, dilation: Int = 2) -> [UInt8]? {
        guard width > 0, height > 0, depth.count == width * height,
              let far = farLimit(depth: depth, width: width, height: height) else { return nil }
        var mask = depth.map { $0.isFinite && $0 > 0.05 && $0 <= far ? UInt8(1) : 0 }
        keepCentralPart(&mask, width: width, height: height)
        keepTop(&mask, depth: depth, width: width, height: height, orientation: orientation, focal: focal, keeping: keptHeight)
        // O corte pode soltar pedaços (um ombro mais alto): fica a cabeça, como peça única
        keepBiggestPart(&mask, width: width, height: height)
        fillHoles(&mask, width: width, height: height)
        for _ in 0..<dilation { dilate(&mask, width: width, height: height) }
        let covered = mask.reduce(0) { $0 + Int($1) }
        guard Double(covered) >= Double(mask.count) * minimumCoverage else { return nil }
        return mask.map { $0 * 255 }
    }

    /// Limite do fundo: `thickness` atrás da superfície mais próxima no centro da imagem. O que estiver
    /// mais perto que ela (um ombro, o nariz fora do centro) também é objeto.
    private static func farLimit(depth: [Float], width: Int, height: Int) -> Float? {
        let cw = max(1, width * 35 / 100), ch = max(1, height * 35 / 100)
        let x0 = (width - cw) / 2, y0 = (height - ch) / 2
        var center: [Float] = []
        for y in stride(from: y0, to: y0 + ch, by: 2) {
            for x in stride(from: x0, to: x0 + cw, by: 2) {
                let z = depth[y * width + x]
                if z.isFinite, z > 0.05, z < 5 { center.append(z) }
            }
        }
        // Precisa de medidas suficientes para não reagir a poucos pixels de ruído
        guard center.count >= 20 else { return nil }
        center.sort()
        return center[center.count * 5 / 100] + thickness
    }

    /// Zera o que fica mais de `keptHeight` metros abaixo do ponto mais alto da pessoa.
    private static func keepTop(_ mask: inout [UInt8], depth: [Float], width: Int, height: Int,
                                orientation: CGImagePropertyOrientation, focal: Float, keeping keptHeight: Float) {
        let uprightHeight = Float(orientation.transposes ? width : height)
        let focalPixels = focal * Float(max(width, height))
        // Altura de cada pixel em metros, com o zero no centro da imagem (para cima = positivo)
        var heights = [Float](repeating: 0, count: mask.count)
        var values: [Float] = []
        for y in 0..<height {
            for x in 0..<width where mask[y * width + x] != 0 {
                let i = y * width + x
                let uy = orientation.uprightY((Float(x) + 0.5) / Float(width), (Float(y) + 0.5) / Float(height))
                heights[i] = (0.5 - uy) * uprightHeight * depth[i] / focalPixels
                values.append(heights[i])
            }
        }
        guard values.count > 50 else { return }
        values.sort()
        let top = values[values.count - 1 - values.count / 200] // ignora 0,5% de ruído no alto
        for i in mask.indices where mask[i] != 0 && heights[i] < top - keptHeight { mask[i] = 0 }
    }

    // MARK: - Partes, buracos e borda

    /// Partes conectadas da máscara (vizinhança 4): rótulo de cada pixel (0 = fundo) e tamanho de cada parte.
    private static func parts(_ mask: [UInt8], width: Int, height: Int) -> (labels: [Int32], sizes: [Int]) {
        var labels = [Int32](repeating: 0, count: mask.count)
        var sizes = [0]
        var stack: [Int] = []
        for start in mask.indices where mask[start] != 0 && labels[start] == 0 {
            let label = Int32(sizes.count)
            var size = 0
            labels[start] = label
            stack.append(start)
            while let p = stack.popLast() {
                size += 1
                forEachNeighbor(of: p, width: width, height: height) { q in
                    if mask[q] != 0, labels[q] == 0 { labels[q] = label; stack.append(q) }
                }
            }
            sizes.append(size)
        }
        return (labels, sizes)
    }

    private static func forEachNeighbor(of p: Int, width: Int, height: Int, _ body: (Int) -> Void) {
        let x = p % width, y = p / width
        if x > 0 { body(p - 1) }
        if x < width - 1 { body(p + 1) }
        if y > 0 { body(p - width) }
        if y < height - 1 { body(p + width) }
    }

    /// Fica só com a maior parte conectada.
    private static func keepBiggestPart(_ mask: inout [UInt8], width: Int, height: Int) {
        let (labels, sizes) = parts(mask, width: width, height: height)
        guard let best = sizes.indices.dropFirst().max(by: { sizes[$0] < sizes[$1] }) else { return }
        for i in mask.indices { mask[i] = labels[i] == Int32(best) ? 1 : 0 }
    }

    /// Fica com a maior parte que toca o quarto central da imagem (a pessoa enquadrada) ou, se nenhuma
    /// tocar, com a maior de todas.
    private static func keepCentralPart(_ mask: inout [UInt8], width: Int, height: Int) {
        let (labels, sizes) = parts(mask, width: width, height: height)
        var central = Set<Int>()
        for y in height * 3 / 8...height * 5 / 8 where y < height {
            for x in width * 3 / 8...width * 5 / 8 where x < width { central.insert(Int(labels[y * width + x])) }
        }
        central.remove(0)
        let candidates = central.isEmpty ? Array(sizes.indices.dropFirst()) : Array(central)
        guard let best = candidates.max(by: { sizes[$0] < sizes[$1] }) else { return }
        for i in mask.indices { mask[i] = labels[i] == Int32(best) ? 1 : 0 }
    }

    /// O fundo alcançável a partir da borda continua fundo; os buracos internos viram objeto.
    private static func fillHoles(_ mask: inout [UInt8], width: Int, height: Int) {
        var outside = [Bool](repeating: false, count: mask.count)
        var stack: [Int] = []
        let border = (0..<width).flatMap { [$0, (height - 1) * width + $0] }
            + (0..<height).flatMap { [$0 * width, $0 * width + width - 1] }
        for p in border where mask[p] == 0 && !outside[p] { outside[p] = true; stack.append(p) }
        while let p = stack.popLast() {
            forEachNeighbor(of: p, width: width, height: height) { q in
                if mask[q] == 0, !outside[q] { outside[q] = true; stack.append(q) }
            }
        }
        for i in mask.indices where !outside[i] { mask[i] = 1 }
    }

    /// Dilatação de 1 pixel (cruz): uma pequena margem ao redor da cabeça.
    private static func dilate(_ mask: inout [UInt8], width: Int, height: Int) {
        let source = mask
        for p in source.indices where source[p] == 0 {
            forEachNeighbor(of: p, width: width, height: height) { if source[$0] != 0 { mask[p] = 1 } }
        }
    }

    /// Amplia a máscara para o tamanho da foto, com a borda suavizada em vez dos "degraus" do mapa.
    private static func scaled(_ mask: [UInt8], width: Int, height: Int, toWidth: Int, toHeight: Int) -> CVPixelBuffer? {
        guard let provider = CGDataProvider(data: Data(mask) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, toWidth, toHeight, kCVPixelFormatType_OneComponent8, nil, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: base, width: toWidth, height: toHeight, bitsPerComponent: 8, bytesPerRow: rowBytes,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: toWidth, height: toHeight))
        for y in 0..<toHeight {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in 0..<toWidth { row[x] = row[x] >= 128 ? 255 : 0 }
        }
        return buffer
    }
}
