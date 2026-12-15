import Foundation
import RealityKit
import CoreImage
import CoreVideo
import simd

/// Poses das fotos pela fotogrametria da Apple (`PhotogrammetrySession`, pedido `.poses`): o
/// substituto do COLMAP que existe também no iPhone (onde o sistema suportar o Object Capture).
///
/// Cada amostra leva a foto na orientação do sensor, o mapa de profundidade TrueDepth (o que deixa as
/// poses já em metros) e a máscara do objeto tirada da profundidade (a mesma do COLMAP).
nonisolated enum ApplePoseSolver {

    enum Failure: LocalizedError {
        case unsupported
        case noPoses

        var errorDescription: String? {
            switch self {
            case .unsupported: return "A fotogrametria da Apple não é suportada neste aparelho."
            case .noPoses: return "A fotogrametria da Apple não devolveu as posições da câmera."
            }
        }
    }

    static var isSupported: Bool { PhotogrammetrySession.isSupported }

    /// Converte a pose do RealityKit (câmera olhando para −Z, Y para cima) para a convenção do app
    /// (Z para a frente, Y para baixo): gira 180° em torno do X da câmera.
    static func appPose(_ transform: simd_float4x4) -> simd_float4x4 {
        transform * simd_float4x4(diagonal: SIMD4(1, -1, -1, 1))
    }

    /// Calcula as poses (já em metros, pela profundidade embutida nas amostras). As observações ficam
    /// vazias: a escala não precisa de ajuste, só de conferência (`HybridReport.depthResidual`).
    static func solve(images: [URL], foreground: [DepthFrame?],
                      log: @Sendable (String) -> Void = { _ in }) async throws -> SfMPoses {
        guard isSupported else { throw Failure.unsupported }
        var config = PhotogrammetrySession.Configuration()
        config.sampleOrdering = .sequential
        config.isObjectMaskingEnabled = false
        // Intermediários numa pasta própria, apagada ao terminar (sem acumular no tmp do sistema)
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("Easy3DFotogrametria/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        config.checkpointDirectory = work
        let session = try PhotogrammetrySession(input: samples(images: images, foreground: foreground), configuration: config)
        try session.process(requests: [.poses])
        var result: PhotogrammetrySession.Poses?
        for try await output in session.outputs {
            switch output {
            case .requestComplete(_, .poses(let poses)):
                result = poses
            case .requestError(_, let error):
                throw error
            case .invalidSample(let id, let reason):
                log("Foto \(id) ignorada pela fotogrametria da Apple: \(reason)")
            case .stitchingIncomplete:
                log("Fotogrametria da Apple: algumas fotos não se conectaram.")
            case .processingCancelled:
                throw CancellationError()
            case .processingComplete:
                break
            default:
                continue
            }
            if case .processingComplete = output { break }
        }
        guard let result else { throw Failure.noPoses }
        var poses = [simd_float4x4?](repeating: nil, count: images.count)
        for (id, pose) in result.posesBySample where poses.indices.contains(id) {
            poses[id] = appPose(pose.transform.matrix)
        }
        return SfMPoses(poses: poses, observations: Array(repeating: [], count: images.count))
    }

    /// Amostras numeradas pelo índice da foto (para casar com as poses), geradas uma por vez.
    private static func samples(images: [URL], foreground: [DepthFrame?]) -> some Sequence<PhotogrammetrySample> {
        let context = CIContext()
        return images.indices.lazy.compactMap { index -> PhotogrammetrySample? in
            guard let buffer = ObjectMasker.pixelBuffer(from: images[index], context: context, applyOrientation: false) else { return nil }
            var sample = PhotogrammetrySample(id: index, image: buffer)
            sample.depthDataMap = depthMap(from: images[index])
            if let fg = foreground[index] {
                sample.objectMask = mask(fg, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
            }
            return sample
        }
    }

    /// Profundidade original da foto (metros, Float32), como o sistema espera.
    private static func depthMap(from url: URL) -> CVPixelBuffer? {
        CaptureFrameIO.depthData(from: url)?.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap
    }

    /// Máscara do objeto (pixels com profundidade depois do recorte, dilatados) no tamanho da foto.
    private static func mask(_ fg: DepthFrame, width: Int, height: Int, dilation: Int = 4) -> CVPixelBuffer? {
        let w = fg.width, h = fg.height
        var small = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w where fg.depth[y * w + x] > 0 {
                for dy in -dilation...dilation {
                    for dx in -dilation...dilation {
                        let xx = x + dx, yy = y + dy
                        if xx >= 0, yy >= 0, xx < w, yy < h { small[yy * w + xx] = 255 }
                    }
                }
            }
        }
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_OneComponent8,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            let sy = min(h - 1, y * h / height)
            for x in 0..<width { row[x] = small[sy * w + min(w - 1, x * w / width)] }
        }
        return pb
    }
}
