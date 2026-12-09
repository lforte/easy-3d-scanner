import Foundation
import RealityKit
import CoreImage

/// Qualidade da reconstrução. No iPhone/iPad só existe "reduzida"; no Mac todas.
nonisolated enum ReconstructionQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    case preview, reduced, medium, full
    var id: String { rawValue }
    var title: String {
        switch self {
        case .preview: return "Prévia (rápida)"
        case .reduced: return "Reduzida (celular/AR)"
        case .medium: return "Média"
        case .full: return "Completa (máxima)"
        }
    }

    var detail: PhotogrammetrySession.Request.Detail {
        #if os(macOS)
        switch self {
        case .preview: return .preview
        case .reduced: return .reduced
        case .medium: return .medium
        case .full: return .full
        }
        #else
        return .reduced
        #endif
    }
}

/// Parâmetros de uma reconstrução por fotogrametria.
nonisolated struct ReconstructionRequest: Codable, Sendable {
    var mode: ScanMode
    var quality: ReconstructionQuality = .reduced
    /// Aumenta a sensibilidade a detalhes (objetos lisos / pouca textura).
    var highFeatureSensitivity = false
    /// Gera máscaras com IA (Vision) para isolar o objeto do fundo. Obrigatório no turntable.
    var useAIMasking: Bool { mode == .turntable }
}

/// Eventos emitidos durante a reconstrução.
nonisolated enum ReconstructionEvent: Sendable {
    case progress(fraction: Double, stage: String?, remaining: TimeInterval?)
    case message(String)
    case completed(URL)
}

/// Encapsula o `PhotogrammetrySession` (motor de fotogrametria da Apple, que usa
/// aprendizado de máquina embarcado para alinhar fotos, gerar nuvem de pontos,
/// malha e textura, e separar o objeto do ambiente).
nonisolated enum PhotogrammetryEngine {

    static var isSupported: Bool { PhotogrammetrySession.isSupported }

    /// Executa a reconstrução das imagens em `imagesFolder` e grava um USDZ em `outputURL`.
    static func reconstruct(imagesFolder: URL, outputURL: URL,
                            request: ReconstructionRequest) -> AsyncThrowingStream<ReconstructionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    var config = PhotogrammetrySession.Configuration()
                    config.sampleOrdering = .sequential
                    config.featureSensitivity = request.highFeatureSensitivity ? .high : .normal
                    config.isObjectMaskingEnabled = true

                    let session: PhotogrammetrySession
                    if request.useAIMasking {
                        continuation.yield(.message("Separando o objeto do fundo com IA…"))
                        session = try PhotogrammetrySession(input: maskedSamples(in: imagesFolder), configuration: config)
                    } else {
                        session = try PhotogrammetrySession(input: imagesFolder, configuration: config)
                    }

                    try? FileManager.default.removeItem(at: outputURL)
                    try session.process(requests: [.modelFile(url: outputURL, detail: request.quality.detail)])

                    for try await output in session.outputs {
                        try Task.checkCancellation()
                        switch output {
                        case .requestProgress(_, let fraction):
                            continuation.yield(.progress(fraction: fraction, stage: nil, remaining: nil))
                        case .requestProgressInfo(_, let info):
                            continuation.yield(.progress(fraction: -1, stage: info.processingStage.map(stageName),
                                                         remaining: info.estimatedRemainingTime))
                        case .requestComplete(_, .modelFile(let url)):
                            continuation.yield(.completed(url))
                        case .requestError(_, let error):
                            throw error
                        case .invalidSample(let id, let reason):
                            continuation.yield(.message("Foto \(id) ignorada: \(reason)"))
                        case .stitchingIncomplete:
                            continuation.yield(.message("Algumas fotos não se conectaram. Capture mais fotos com sobreposição."))
                        case .processingCancelled:
                            throw CancellationError()
                        case .processingComplete:
                            continuation.finish()
                            return
                        default:
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Lista as imagens de uma pasta de captura, em ordem.
    static func imageURLs(in folder: URL) -> [URL] {
        let exts: Set<String> = ["heic", "jpg", "jpeg", "png"]
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items.filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Sequência preguiçosa de amostras com máscara de IA (gera uma por vez, economizando memória).
    private static func maskedSamples(in folder: URL) -> some Sequence<PhotogrammetrySample> {
        let context = CIContext()
        return imageURLs(in: folder).enumerated().lazy.compactMap { index, url -> PhotogrammetrySample? in
            guard let buffer = ObjectMasker.pixelBuffer(from: url, context: context) else { return nil }
            var sample = PhotogrammetrySample(id: index, image: buffer)
            sample.objectMask = ObjectMasker.mask(for: buffer)
            return sample
        }
    }

    private static func stageName(_ s: PhotogrammetrySession.Output.ProcessingStage) -> String {
        switch s {
        case .preProcessing: return "Pré-processando"
        case .imageAlignment: return "Alinhando fotos"
        case .pointCloudGeneration: return "Gerando nuvem de pontos"
        case .meshGeneration: return "Gerando malha"
        case .textureMapping: return "Aplicando textura"
        case .optimization: return "Otimizando"
        @unknown default: return "Processando"
        }
    }
}
