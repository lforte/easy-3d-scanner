@preconcurrency import AVFoundation
import CoreImage
import QuartzCore
import Vision
import os

/// Prévia do "Filtro de Profundidade" na câmera TrueDepth, no estilo do 3D Scanner App:
/// fundo excluído em vermelho translúcido, objeto colorido pela distância e contorno branco na borda.
///
/// Sem atraso visível: vídeo e profundidade chegam juntos (`AVCaptureDataOutputSynchronizer`) e o
/// processador desenha **o próprio vídeo** com a sobreposição por cima, no mesmo quadro (Core Image na GPU),
/// numa `AVSampleBufferDisplayLayer`. Assim a máscara nunca fica "atrás" da imagem quando a pessoa se mexe.
/// Quadros atrasados são descartados (`alwaysDiscardsLate…`) e a profundidade ao vivo vai sem o filtro
/// temporal da Apple, que suaviza entre quadros e causa arrasto.
nonisolated final class DepthFilterProcessor: NSObject, AVCaptureDataOutputSynchronizerDelegate, @unchecked Sendable {

    /// Camada com o vídeo + sobreposição (fica por cima da prévia normal da câmera).
    nonisolated(unsafe) let displayLayer: AVSampleBufferDisplayLayer
    /// Recebe os quadros prontos (pode ser usado fora da thread principal).
    nonisolated(unsafe) private let renderer: AVSampleBufferVideoRenderer

    @MainActor override init() {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspectFill
        displayLayer = layer
        renderer = layer.sampleBufferRenderer
        super.init()
    }

    let queue = DispatchQueue(label: "easy3dscanner.depthfilter", qos: .userInteractive)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolSize: CGSize = .zero
    private var synchronizer: AVCaptureDataOutputSynchronizer?
    private weak var videoOutput: AVCaptureVideoDataOutput?
    private weak var depthOutput: AVCaptureDepthDataOutput?

    private struct State {
        var settings = DepthFilterSettings()
        var mirrored = true
        /// Última faixa usada (suavizada no automático, para não piscar).
        var range: DepthRange?
        /// Último rosto encontrado na prévia (e há quantos quadros).
        var head: HeadRegion?
        var headAge = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var frameCounter = 0
    /// Última sobreposição (reaproveitada se um quadro vier sem profundidade).
    private var lastOverlay: CIImage?

    /// Chamado na thread principal quando a faixa muda de forma visível (para o texto da tela).
    var onRangeChange: (@MainActor @Sendable (DepthRange?) -> Void)?
    /// Chamado na thread principal quando o rosto aparece ou some (para o texto da tela).
    var onFaceChange: (@MainActor @Sendable (Bool) -> Void)?
    private var reportedRange: DepthRange?
    private var reportedFace = false

    var settings: DepthFilterSettings {
        get { state.withLock { $0.settings } }
        set { state.withLock { $0.settings = newValue } }
    }

    /// Faixa atual (a mesma mostrada na prévia).
    var currentRange: DepthRange? { state.withLock { $0.range } }

    func setMirrored(_ mirrored: Bool) { state.withLock { $0.mirrored = mirrored } }

    /// Liga o sincronizador às saídas (chamado na fila da sessão, depois de adicioná-las).
    func attach(video: AVCaptureVideoDataOutput, depth: AVCaptureDepthDataOutput) {
        videoOutput = video
        depthOutput = depth
        let sync = AVCaptureDataOutputSynchronizer(dataOutputs: [video, depth])
        sync.setDelegate(self, queue: queue)
        synchronizer = sync
    }

    // MARK: - Quadros sincronizados

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput collection: AVCaptureSynchronizedDataCollection) {
        guard let videoOutput, let depthOutput,
              let video = collection.synchronizedData(for: videoOutput) as? AVCaptureSynchronizedSampleBufferData,
              !video.sampleBufferWasDropped,
              let pixelBuffer = CMSampleBufferGetImageBuffer(video.sampleBuffer) else { return }
        let syncedDepth = collection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData
        let depthData = (syncedDepth?.depthDataWasDropped ?? true) ? nil : syncedDepth?.depthData

        let (settings, mirrored) = state.withLock { ($0.settings, $0.mirrored) }
        // Orientação que deixa o quadro bruto do sensor em pé, igual à prévia (a frontal é espelhada)
        let orientation: CGImagePropertyOrientation = mirrored ? .leftMirrored : .right

        var overlay: CIImage? = nil
        if settings.enabled {
            if let depthData {
                overlay = makeOverlay(depthData: depthData, video: pixelBuffer, orientation: orientation, settings: settings)
                lastOverlay = overlay
            } else {
                overlay = lastOverlay
            }
        } else {
            lastOverlay = nil
            reportIfChanged(range: nil, face: false)
        }
        present(video: pixelBuffer, overlay: overlay, orientation: orientation, time: video.timestamp)
    }

    /// Calcula a faixa, a máscara e a imagem da sobreposição (já em pé, no tamanho do mapa de profundidade).
    private func makeOverlay(depthData: AVDepthData, video: CVPixelBuffer, orientation: CGImagePropertyOrientation,
                             settings: DepthFilterSettings) -> CIImage? {
        // Rosto: a cada 3 quadros (o Vision roda no Neural Engine; o rosto quase não muda entre quadros)
        frameCounter += 1
        var head: HeadRegion? = nil
        if settings.headOnly {
            if frameCounter % 3 == 0 {
                let found = HeadRegion.detect(in: video, orientation: orientation)
                state.withLock {
                    if let found { $0.head = found; $0.headAge = 0 } else { $0.headAge += 1 }
                }
            }
            head = state.withLock { s -> HeadRegion? in
                guard s.headAge < 6, let h = s.head, h.orientation == orientation else { return nil }
                return h
            }
        }

        let (depth, w, h) = DepthMask.depthValues(depthData, step: 2)
        guard w > 2, h > 2 else { return nil }
        let previous = currentRange
        let range: DepthRange? = depth.withUnsafeBufferPointer { buf in
            guard var r = settings.range(depth: buf, width: w, height: h, fallback: previous) else { return nil }
            // Suaviza só a faixa (não a máscara) entre quadros, para o texto não tremer
            if settings.automatic, let p = previous {
                r = DepthRange(near: p.near * 0.6 + r.near * 0.4, far: p.far * 0.6 + r.far * 0.4)
            }
            return r
        }
        state.withLock { $0.range = range }
        reportIfChanged(range: range, face: head != nil)
        guard let range else { return nil }

        let image: CGImage? = depth.withUnsafeBufferPointer { buf in
            let mask = DepthMask.makeMask(depth: buf, width: w, height: h, range: range, dilation: 1, head: head)
            return Self.overlayImage(depth: buf, mask: mask, width: w, height: h, range: range,
                                     mirrored: orientation == .leftMirrored)
        }
        return image.map { CIImage(cgImage: $0) }
    }

    /// Desenha o quadro de vídeo em pé com a sobreposição e entrega à camada de exibição.
    private func present(video: CVPixelBuffer, overlay: CIImage?, orientation: CGImagePropertyOrientation, time: CMTime) {
        var frame = CIImage(cvPixelBuffer: video).oriented(orientation)
        frame = frame.transformed(by: CGAffineTransform(translationX: -frame.extent.minX, y: -frame.extent.minY))
        // Tamanho de tela basta (lado maior ≤ 1280): menos trabalho para a GPU
        let scale = min(1, 1280 / max(frame.extent.width, frame.extent.height))
        if scale < 1 { frame = frame.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
        let size = CGSize(width: frame.extent.width.rounded(.down), height: frame.extent.height.rounded(.down))
        if let overlay, overlay.extent.width > 0 {
            let fitted = overlay.transformed(by: CGAffineTransform(scaleX: size.width / overlay.extent.width,
                                                                   y: size.height / overlay.extent.height))
            frame = fitted.composited(over: frame)
        }

        guard let output = makeBuffer(size: size) else { return }
        ciContext.render(frame, to: output, bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpaceCreateDeviceRGB())

        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: output, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: output, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        // Mostra já, sem relógio de reprodução: é uma prévia ao vivo
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
    }

    private func makeBuffer(size: CGSize) -> CVPixelBuffer? {
        if pool == nil || poolSize != size {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: Int(size.width), kCVPixelBufferHeightKey: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            var newPool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary, attrs as CFDictionary, &newPool)
            pool = newPool
            poolSize = size
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }

    /// Avisa a tela só quando a faixa muda pelo menos 1 cm ou o rosto aparece/some
    /// (evita redesenhar o SwiftUI a cada quadro).
    private func reportIfChanged(range: DepthRange?, face: Bool) {
        let changed: Bool
        switch (reportedRange, range) {
        case (nil, nil): changed = false
        case let (a?, b?): changed = abs(a.near - b.near) >= 0.01 || abs(a.far - b.far) >= 0.01
        default: changed = true
        }
        if changed {
            reportedRange = range
            if let callback = onRangeChange { Task { @MainActor in callback(range) } }
        }
        if face != reportedFace {
            reportedFace = face
            if let callback = onFaceChange { Task { @MainActor in callback(face) } }
        }
    }

    // MARK: - Desenho

    /// Imagem RGBA da sobreposição, já girada para retrato (e espelhada na câmera frontal, como a prévia).
    private static func overlayImage(depth: UnsafeBufferPointer<Float>, mask: [UInt8], width w: Int, height h: Int,
                                     range: DepthRange, mirrored: Bool) -> CGImage? {
        // Retrato: largura de saída = altura do sensor
        let ow = h, oh = w
        var pixels = [UInt8](repeating: 0, count: ow * oh * 4)
        let span = max(0.01, range.far - range.near)
        mask.withUnsafeBufferPointer { m in
            pixels.withUnsafeMutableBufferPointer { px in
                for y in 0..<h {
                    for x in 0..<w {
                        let i = y * w + x
                        // Sensor → retrato: traseira gira 90° (horário); frontal gira e espelha (transposição)
                        let ox = mirrored ? y : (h - 1 - y)
                        let o = (x * ow + ox) * 4
                        var r: Float, g: Float, b: Float, a: Float
                        if m[i] == 0 {
                            r = 0.9; g = 0.1; b = 0.1; a = 0.45 // fundo excluído
                        } else {
                            let edge = (x == 0 || m[i - 1] == 0) || (x == w - 1 || m[i + 1] == 0)
                                || (y == 0 || m[i - w] == 0) || (y == h - 1 || m[i + w] == 0)
                            if edge {
                                r = 1; g = 1; b = 1; a = 0.95 // contorno
                            } else {
                                let z = depth[i]
                                let t = z.isFinite && z > 0 ? min(1, max(0, (z - range.near) / span)) : 1
                                (r, g, b) = colorMap(t)
                                a = 0.4
                            }
                        }
                        // RGBA pré-multiplicado
                        px[o] = UInt8(r * a * 255); px[o + 1] = UInt8(g * a * 255)
                        px[o + 2] = UInt8(b * a * 255); px[o + 3] = UInt8(a * 255)
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: ow, height: oh, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: ow * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Mapa de cores da distância dentro da faixa: perto = ciano, meio = verde, longe = amarelo.
    private static func colorMap(_ t: Float) -> (Float, Float, Float) {
        if t < 0.5 {
            let k = t / 0.5
            return (0, 0.85, 1 - k * 0.7) // ciano → verde
        }
        let k = (t - 0.5) / 0.5
        return (k, 0.85 + k * 0.1, 0.3 - k * 0.3) // verde → amarelo
    }
}
