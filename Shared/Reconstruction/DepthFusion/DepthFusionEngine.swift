import Foundation
import ImageIO
import CoreGraphics
import CoreVideo
@preconcurrency import AVFoundation
import simd

/// Eventos da reconstrução local por profundidade.
nonisolated enum DepthFusionEvent: Sendable {
    case progress(fraction: Double, stage: String)
    case message(String)
    case completed(ScanMesh)
}

/// Reconstrução no próprio aparelho para iPhones/iPads sem LiDAR (onde a `PhotogrammetrySession`
/// não roda): lê as fotos HEIC com o mapa de profundidade embutido (TrueDepth ou câmera dupla)
/// e executa o `DepthFusionPipeline`.
nonisolated enum DepthFusionEngine {

    /// `false` quando o app foi compilado sem otimização (-Onone, o padrão do Debug no Xcode):
    /// nesse caso a reconstrução fica centenas de vezes mais lenta.
    static var isOptimizedBuild: Bool { !_isDebugAssertConfiguration() }

    static let unoptimizedWarning = "Este app foi compilado sem otimização (Debug -Onone): a reconstrução no aparelho fica centenas de vezes mais lenta. Use a configuração Release ou SWIFT_OPTIMIZATION_LEVEL = -O."

    /// Se as fotos da pasta trazem mapa de profundidade (verifica as primeiras).
    static func hasDepthPhotos(in folder: URL) -> Bool {
        let images = PhotogrammetryEngine.imageURLs(in: folder)
        guard images.count >= 3 else { return false }
        return images.prefix(3).contains { depthData(from: $0) != nil }
    }

    /// Reconstrói as fotos de `imagesFolder` e devolve a malha (o chamador decide onde salvá-la).
    static func reconstruct(imagesFolder: URL, name: String, algorithm: DepthFusionAlgorithm = .easy3D,
                            settings: DepthFusionSettings = DepthFusionSettings()) -> AsyncThrowingStream<DepthFusionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let images = PhotogrammetryEngine.imageURLs(in: imagesFolder)
                    guard images.contains(where: { depthData(from: $0) != nil }) else { throw DepthFusionError.noDepthPhotos }
                    if !isOptimizedBuild { continuation.yield(.message(unoptimizedWarning)) }
                    continuation.yield(.message("Reconstruindo neste aparelho com a profundidade TrueDepth de \(images.count) fotos (\(algorithm.title))."))
                    let result = try run(images: images, name: name, algorithm: algorithm, settings: settings) { fraction, stage in
                        continuation.yield(.progress(fraction: fraction, stage: stage))
                    }
                    for m in result.messages { continuation.yield(.message(m)) }
                    continuation.yield(.completed(result.mesh))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Executa o algoritmo escolhido de forma síncrona (também usado pelos testes).
    static func run(images: [URL], name: String, algorithm: DepthFusionAlgorithm,
                    settings: DepthFusionSettings = DepthFusionSettings(),
                    progress: (Double, String) -> Void = { _, _ in }) throws -> DepthFusionResult {
        switch algorithm {
        case .easy3D:
            return try DepthFusionPipeline.run(frameCount: images.count, name: name, settings: settings,
                                               load: { loadFrame(from: images[$0]) }, progress: progress)
        case .standardCyborg:
            #if canImport(StandardCyborgFusion)
            return try StandardCyborgFusionEngine.run(images: images, name: name, settings: settings,
                                                      load: loadFrame(from:), progress: progress)
            #else
            return try DepthFusionPipeline.run(frameCount: images.count, name: name, settings: settings,
                                               load: { loadFrame(from: images[$0]) }, progress: progress)
            #endif
        }
    }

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

    /// Carrega uma foto HEIC como `DepthFrame`: profundidade em metros, cor reduzida ao tamanho do
    /// mapa de profundidade (os dois ficam na orientação do sensor, alinhados pixel a pixel),
    /// intrínsecos da calibração da câmera e gravidade do arquivo `.gravity.json`.
    static func loadFrame(from url: URL) -> DepthFrame? {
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

        return DepthFrame(width: width, height: height, depth: depth,
                          rgb: colors(from: source, width: width, height: height),
                          intrinsics: intrinsics,
                          gravity: GravityInfo.load(forImage: url)?.vector,
                          imageUp: ExifOrientation.imageUp(orientation))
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
