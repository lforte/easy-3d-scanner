@preconcurrency import AVFoundation
import QuartzCore
import os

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

    /// Faixa no modo manual.
    var manualRange: DepthRange { DepthRange(near: 0.1, far: manualFar) }

    /// Faixa para um mapa de profundidade (no automático, calculada nele; se falhar, usa `fallback`).
    func range(depth: UnsafeBufferPointer<Float>, width: Int, height: Int, fallback: DepthRange?) -> DepthRange? {
        guard automatic else { return manualRange }
        return DepthMask.autoRange(depth: depth, width: width, height: height, thickness: thickness) ?? fallback
    }
}

/// Recebe o mapa de profundidade ao vivo do TrueDepth (`AVCaptureDepthDataOutput`), calcula a faixa do
/// objeto e desenha a sobreposição da prévia, no estilo do 3D Scanner App:
/// fundo excluído em vermelho translúcido, objeto colorido pela distância e contorno branco na borda.
///
/// Todo o trabalho roda na fila da profundidade, em meia resolução (320×240); a prévia da câmera continua
/// no `AVCaptureVideoPreviewLayer` e a sobreposição é só um `CALayer` composto pela GPU, então a taxa de
/// quadros da câmera não cai.
nonisolated final class DepthFilterProcessor: NSObject, AVCaptureDepthDataOutputDelegate, @unchecked Sendable {

    /// Camada desenhada por cima da prévia (adicionada pelo `CameraPreview`).
    let overlayLayer: CALayer = {
        let layer = CALayer()
        layer.contentsGravity = .resizeAspectFill
        layer.magnificationFilter = .linear
        layer.isHidden = true
        return layer
    }()

    let queue = DispatchQueue(label: "easy3dscanner.depthfilter", qos: .userInitiated)

    private struct State {
        var settings = DepthFilterSettings()
        var mirrored = true
        /// Última faixa usada (suavizada no automático, para não piscar).
        var range: DepthRange?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Chamado na thread principal quando a faixa muda de forma visível (para o texto da tela).
    var onRangeChange: (@MainActor @Sendable (DepthRange?) -> Void)?
    private var reportedRange: DepthRange?

    var settings: DepthFilterSettings {
        get { state.withLock { $0.settings } }
        set {
            state.withLock { $0.settings = newValue }
            let hidden = !newValue.enabled
            DispatchQueue.main.async { [overlayLayer] in
                CATransaction.begin(); CATransaction.setDisableActions(true)
                overlayLayer.isHidden = hidden
                if hidden { overlayLayer.contents = nil }
                CATransaction.commit()
            }
        }
    }

    /// Faixa atual (a mesma mostrada na prévia).
    var currentRange: DepthRange? { state.withLock { $0.range } }

    func setMirrored(_ mirrored: Bool) { state.withLock { $0.mirrored = mirrored } }

    // MARK: - Profundidade ao vivo

    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData,
                         timestamp: CMTime, connection: AVCaptureConnection) {
        let (settings, mirrored, previous) = state.withLock { ($0.settings, $0.mirrored, $0.range) }
        guard settings.enabled else { return }
        let (depth, w, h) = Self.depthValues(depthData, step: 2)
        guard w > 2, h > 2 else { return }

        let range: DepthRange? = depth.withUnsafeBufferPointer { buf in
            guard var r = settings.range(depth: buf, width: w, height: h, fallback: previous) else { return nil }
            // Suaviza a faixa automática entre quadros (evita tremer com o ruído do sensor)
            if settings.automatic, let p = previous {
                r = DepthRange(near: p.near * 0.7 + r.near * 0.3, far: p.far * 0.7 + r.far * 0.3)
            }
            return r
        }
        state.withLock { $0.range = range }

        let image: CGImage? = range.flatMap { range in
            depth.withUnsafeBufferPointer { buf in
                let mask = DepthMask.makeMask(depth: buf, width: w, height: h, range: range, dilation: 1)
                return Self.overlayImage(depth: buf, mask: mask, width: w, height: h, range: range, mirrored: mirrored)
            }
        }
        DispatchQueue.main.async { [overlayLayer] in
            CATransaction.begin(); CATransaction.setDisableActions(true)
            overlayLayer.contents = image
            overlayLayer.isHidden = image == nil
            CATransaction.commit()
        }
        reportIfChanged(range)
    }

    /// Avisa a tela só quando a faixa muda pelo menos 1 cm (evita redesenhar o SwiftUI a cada quadro).
    private func reportIfChanged(_ range: DepthRange?) {
        let changed: Bool
        switch (reportedRange, range) {
        case (nil, nil): changed = false
        case let (a?, b?): changed = abs(a.near - b.near) >= 0.01 || abs(a.far - b.far) >= 0.01
        default: changed = true
        }
        guard changed else { return }
        reportedRange = range
        if let callback = onRangeChange {
            Task { @MainActor in callback(range) }
        }
    }

    // MARK: - Utilidades

    /// Copia o mapa de profundidade para um vetor compacto de Float (metros), pegando 1 a cada `step` pixels.
    /// Fica na orientação do sensor (paisagem), a mesma da profundidade embutida no HEIC.
    static func depthValues(_ depthData: AVDepthData, step: Int = 1) -> ([Float], Int, Int) {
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
