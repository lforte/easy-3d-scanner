import Foundation
import ImageIO
import CoreGraphics
import CoreVideo
@preconcurrency import AVFoundation
import simd

/// Leitura das fotos de captura TrueDepth (HEIC com profundidade embutida + `.gravity.json`).
///
/// Veio do protótipo `prototipo/truedepth-local` (via `teste/pipeline-3d-scanner`); aqui é usado pelo
/// protótipo híbrido (`HybridReconstruction`): poses por fotogrametria + profundidade TrueDepth.
nonisolated enum CaptureFrameIO {

    // MARK: - Leitura das fotos

    /// Mapa de profundidade embutido na foto (profundidade ou disparidade), se houver.
    static func depthData(from url: URL) -> AVDepthData? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return depthData(from: source)
    }

    private static func depthData(from source: CGImageSource) -> AVDepthData? {
        for type in [kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity] {
            if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as? [AnyHashable: Any],
               let depth = try? AVDepthData(fromDictionaryRepresentation: info) {
                return depth
            }
        }
        return nil
    }

    /// Grava `depth` dentro da foto (HEIC/JPEG) e devolve o arquivo novo, ou `nil` se não conseguir.
    /// Necessário para a profundidade sem filtro da TrueDepth: a câmera a entrega em `AVCapturePhoto.depthData`,
    /// mas o `fileDataRepresentation()` não a embute no arquivo (só embute a filtrada). A foto é
    /// recomprimida com qualidade alta; metadados (EXIF, orientação) e a calibração da câmera, que viaja
    /// dentro da profundidade, são mantidos.
    ///
    /// O HEIC guarda a profundidade em 256 níveis entre o mínimo e o máximo do mapa (a da câmera também:
    /// ~1,5 mm por nível a 35 cm). Um único NaN estraga essa faixa e o mapa inteiro volta errado (~0,9 m
    /// de erro no teste), por isso os buracos viram 0 antes. Grava sempre como disparidade (1/metros),
    /// como a câmera: aí 0 é "infinitamente longe" e a compressão nas bordas de um buraco só cria pontos
    /// distantes, que a reconstrução descarta; em metros, criaria pontos colados na lente.
    static func embeddingDepth(_ depth: AVDepthData, in photo: Data, quality: Double = 0.9) -> Data? {
        guard let source = CGImageSourceCreateWithData(photo as CFData, nil),
              let type = CGImageSourceGetType(source) else { return nil }
        let disparity = depth.depthDataType == kCVPixelFormatType_DisparityFloat16
            ? depth : depth.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat16)
        var auxType: NSString?
        guard var info = disparity.dictionaryRepresentation(forAuxiliaryDataType: &auxType),
              let auxType else { return nil }
        zeroHalfFloatHoles(in: &info)
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(destination, source, 0,
                                             [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        CGImageDestinationAddAuxiliaryDataInfo(destination, auxType as CFString, info as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// Troca por 0 os NaN, infinitos e negativos do mapa em meia precisão de um dicionário de
    /// `AVDepthData.dictionaryRepresentation`. Mexe só nos bytes do mapa: o resto do dicionário (os
    /// metadados com a calibração da câmera) fica intacto. `replacingDepthDataMap(with:)` não serve,
    /// porque devolve a profundidade sem calibração. Trabalha nos bits, sem o tipo `Float16` (que não
    /// existe no Mac Intel).
    static func zeroHalfFloatHoles(in info: inout [AnyHashable: Any]) {
        let dataKey = kCGImageAuxiliaryDataInfoData as String
        guard var bytes = info[dataKey] as? Data,
              let description = info[kCGImageAuxiliaryDataInfoDataDescription as String] as? [AnyHashable: Any],
              let width = (description[kCGImagePropertyWidth as String] as? NSNumber)?.intValue,
              let height = (description[kCGImagePropertyHeight as String] as? NSNumber)?.intValue,
              let rowBytes = (description[kCGImagePropertyBytesPerRow as String] as? NSNumber)?.intValue,
              let format = (description[kCGImagePropertyPixelFormat as String] as? NSNumber)?.uint32Value,
              format == kCVPixelFormatType_DisparityFloat16 || format == kCVPixelFormatType_DepthFloat16,
              rowBytes >= width * 2, bytes.count >= rowBytes * height else { return }
        var holes = 0
        bytes.withUnsafeMutableBytes { raw in
            for y in 0..<height {
                let row = raw.baseAddress!.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width {
                    let bits = row[x]
                    // Expoente todo em 1 = NaN/infinito; bit de sinal = negativo
                    if bits & 0x7C00 == 0x7C00 || (bits & 0x8000 != 0 && bits & 0x7FFF != 0) {
                        row[x] = 0
                        holes += 1
                    }
                }
            }
        }
        if holes > 0 { info[dataKey] = bytes }
    }

    /// Carrega uma foto HEIC como `DepthFrame`: profundidade em metros, cor reduzida ao tamanho do
    /// mapa de profundidade (os dois ficam na orientação do sensor, alinhados pixel a pixel),
    /// intrínsecos da calibração da câmera e gravidade do arquivo `.gravity.json`.
    static func loadFrame(from url: URL, correctingLens: Bool = true) -> DepthFrame? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let raw = depthData(from: source) else { return nil }
        let data = raw.depthDataType == kCVPixelFormatType_DepthFloat32
            ? raw : raw.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let map = data.depthDataMap
        let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
        guard width > 8, height > 8 else { return nil }

        var depth = [Float](repeating: 0, count: width * height)
        CVPixelBufferLockBaseAddress(map, .readOnly)
        if let base = CVPixelBufferGetBaseAddress(map) {
            let rowBytes = CVPixelBufferGetBytesPerRow(map)
            for y in 0..<height {
                let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
                for x in 0..<width {
                    let d = row[x]
                    depth[y * width + x] = d.isFinite && d > 0 ? d : 0
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(map, .readOnly)

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard let intrinsics = intrinsics(of: data, width: width, height: height, properties: properties) else { return nil }
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1

        let frame = DepthFrame(width: width, height: height, depth: depth,
                               rgb: colors(from: source, width: width, height: height),
                               intrinsics: intrinsics,
                               gravity: GravityInfo.load(forImage: url)?.vector,
                               imageUp: ExifOrientation.imageUp(orientation))
        // O mapa de profundidade vem distorcido como a foto: corrige antes de usar a projeção pinhole
        guard correctingLens, let lens = lensDistortion(of: data, width: width, height: height),
              lens.maxShift > 0.05 else { return frame }
        return frame.undistorted(by: lens)
    }

    /// Distorção da lente em pixels do mapa de profundidade, a partir da calibração gravada na foto.
    static func lensDistortion(of data: AVDepthData, width: Int, height: Int) -> LensDistortion? {
        guard let calibration = data.cameraCalibrationData,
              let lut = calibration.lensDistortionLookupTable else { return nil }
        let table = lut.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard table.allSatisfy({ $0.isFinite && abs($0) < 0.5 }) else { return nil }
        let reference = calibration.intrinsicMatrixReferenceDimensions
        let center = calibration.lensDistortionCenter
        return LensDistortion.fromCalibration(table: table, centerX: Float(center.x), centerY: Float(center.y),
                                              referenceWidth: Float(reference.width), referenceHeight: Float(reference.height),
                                              width: width, height: height)
    }

    /// Câmera da foto para a texturização: intrínsecos e cor na resolução do mapa de profundidade e
    /// o tamanho da foto em resolução cheia (sem aplicar a orientação EXIF, como o mapa).
    static func textureCamera(from url: URL, correctingLens: Bool = true) -> TextureCamera? {
        guard let frame = loadFrame(from: url, correctingLens: correctingLens),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0 else { return nil }
        return TextureCamera(intrinsics: frame.intrinsics, width: frame.width, height: frame.height,
                             rgb: frame.rgb, imageWidth: w, imageHeight: h, lens: frame.lens)
    }

    /// Foto em resolução cheia como RGBA, na orientação do sensor (a mesma do mapa de profundidade).
    static func loadPhoto(from url: URL) -> RGBAImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let w = image.width, h = image.height
        var out = RGBAImage(width: w, height: h)
        let ok = out.pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? out : nil
    }

    /// Intrínsecos em pixels do mapa de profundidade. Usa a calibração gravada com a foto; sem ela,
    /// estima pela distância focal equivalente a 35 mm do EXIF.
    private static func intrinsics(of data: AVDepthData, width: Int, height: Int,
                                   properties: [CFString: Any]?) -> PinholeIntrinsics? {
        if let calibration = data.cameraCalibrationData {
            let k = calibration.intrinsicMatrix
            let reference = calibration.intrinsicMatrixReferenceDimensions
            guard reference.width > 0, reference.height > 0 else { return nil }
            return PinholeIntrinsics.fromCalibration(fx: k.columns.0.x, fy: k.columns.1.y, cx: k.columns.2.x, cy: k.columns.2.y,
                                                     referenceWidth: Float(reference.width), referenceHeight: Float(reference.height),
                                                     width: width, height: height)
        }
        let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        guard let f35 = (exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.floatValue, f35 > 0 else { return nil }
        // No equivalente 35 mm o lado maior do quadro mede 36 mm
        let f = f35 / 36 * Float(max(width, height))
        return PinholeIntrinsics(fx: f, fy: f, cx: Float(width) / 2, cy: Float(height) / 2)
    }

    /// Imagem principal reduzida ao tamanho do mapa de profundidade, sem aplicar a orientação EXIF.
    private static func colors(from source: CGImageSource, width: Int, height: Int) -> [SIMD3<UInt8>] {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height)
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return [] }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return [] }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let rowBytes = context.bytesPerRow
        var out = [SIMD3<UInt8>](repeating: .zero, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let o = y * rowBytes + x * 4
                out[y * width + x] = SIMD3(bytes[o], bytes[o + 1], bytes[o + 2])
            }
        }
        return out
    }
}
