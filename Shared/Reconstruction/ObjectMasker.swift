import Foundation
import Vision
import CoreImage
import CoreVideo

/// Separa o objeto do fundo usando o modelo de segmentação de "primeiro plano" do Vision
/// (rede neural embarcada da Apple, roda no Neural Engine, 100% offline).
///
/// Essencial no modo Turntable: como a câmera fica parada, o fundo é idêntico em todas as
/// fotos e confundiria a fotogrametria. Com a máscara, só o objeto é considerado.
nonisolated enum ObjectMasker {

    /// Gera uma máscara (OneComponent8, 255 = objeto) do mesmo tamanho da imagem.
    /// - Parameter selection: objeto escolhido pelo usuário. Sem ele (ou se não for achado nesta foto), entram
    ///   todos os objetos do primeiro plano.
    static func mask(for pixelBuffer: CVPixelBuffer, selection: ObjectSelection? = nil) -> CVPixelBuffer? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        do {
            try handler.perform([request])
            guard let result = request.results?.first, !result.allInstances.isEmpty else { return nil }
            var instances = result.allInstances
            if let selection, let match = InstanceMap(result.instanceMask)?.bestMatch(for: selection),
               instances.contains(match.label) {
                instances = [match.label]
            }
            let scaled = try result.generateScaledMaskForImage(forInstances: instances, from: handler)
            return toByteMask(scaled)
        } catch {
            return nil
        }
    }

    /// Objetos do primeiro plano num quadro da câmera (mapa pequeno, rápido o bastante para a tela ao vivo).
    static func instances(in pixelBuffer: CVPixelBuffer) -> InstanceMap? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        try? VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:]).perform([request])
        return request.results?.first.flatMap { InstanceMap($0.instanceMask) }
    }

    /// Converte a máscara Float32 do Vision em 8 bits (formato esperado pelo PhotogrammetrySample).
    private static func toByteMask(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        var dst: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_OneComponent8, nil, &dst)
        guard let dst else { return nil }
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
            CVPixelBufferUnlockBaseAddress(dst, [])
        }
        guard let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst) else { return nil }
        let sRow = CVPixelBufferGetBytesPerRow(src), dRow = CVPixelBufferGetBytesPerRow(dst)
        let isFloat = CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_OneComponent32Float
        for y in 0..<h {
            let out = d.advanced(by: y * dRow).assumingMemoryBound(to: UInt8.self)
            if isFloat {
                let row = s.advanced(by: y * sRow).assumingMemoryBound(to: Float.self)
                for x in 0..<w { out[x] = row[x] > 0.5 ? 255 : 0 }
            } else {
                let row = s.advanced(by: y * sRow).assumingMemoryBound(to: UInt8.self)
                for x in 0..<w { out[x] = row[x] > 127 ? 255 : 0 }
            }
        }
        return dst
    }

    /// Carrega uma imagem (HEIC/JPG/PNG) como CVPixelBuffer BGRA.
    /// - Parameter applyOrientation: `false` mantém a imagem como o sensor gravou (mesma orientação do
    ///   mapa de profundidade embutido).
    static func pixelBuffer(from url: URL, context: CIContext, applyOrientation: Bool = true) -> CVPixelBuffer? {
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: applyOrientation]) else { return nil }
        let w = Int(image.extent.width), h = Int(image.extent.height)
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard let pb else { return nil }
        context.render(image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)), to: pb)
        return pb
    }
}
