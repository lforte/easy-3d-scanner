import Foundation
import RealityKit
import CoreImage
import CoreVideo
import simd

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

                    // Fotos tiradas com o tapete trazem um arquivo .mat.json com a pose da câmera.
                    let images = imageURLs(in: imagesFolder)
                    let frames = images.map { MatFrameInfo.load(forImage: $0) }
                    let usesMat = frames.contains { $0 != nil }

                    let session: PhotogrammetrySession
                    if request.useAIMasking || usesMat {
                        continuation.yield(.message(usesMat ? "Usando o tapete para isolar o objeto…" : "Separando o objeto do fundo com IA…"))
                        session = try PhotogrammetrySession(input: maskedSamples(images: images, frames: frames),
                                                            configuration: config)
                    } else {
                        session = try PhotogrammetrySession(input: imagesFolder, configuration: config)
                    }

                    try? FileManager.default.removeItem(at: outputURL)
                    try? FileManager.default.removeItem(at: MatAlignment.url(forModel: outputURL))
                    var requests: [PhotogrammetrySession.Request] = [.modelFile(url: outputURL, detail: request.quality.detail)]
                    if usesMat { requests.append(.poses) }
                    try session.process(requests: requests)
                    // O modelo só é anunciado no fim, depois de o alinhamento (se houver) estar gravado.
                    var finishedModel: URL?

                    for try await output in session.outputs {
                        try Task.checkCancellation()
                        switch output {
                        case .requestProgress(_, let fraction):
                            continuation.yield(.progress(fraction: fraction, stage: nil, remaining: nil))
                        case .requestProgressInfo(_, let info):
                            continuation.yield(.progress(fraction: -1, stage: info.processingStage.map(stageName),
                                                         remaining: info.estimatedRemainingTime))
                        case .requestComplete(_, .modelFile(let url)):
                            finishedModel = url
                        case .requestComplete(_, .poses(let poses)):
                            saveAlignment(poses: poses, frames: frames, model: outputURL, continuation: continuation)
                        case .requestError(_, let error):
                            throw error
                        case .invalidSample(let id, let reason):
                            continuation.yield(.message("Foto \(id) ignorada: \(reason)"))
                        case .stitchingIncomplete:
                            continuation.yield(.message("Algumas fotos não se conectaram. Capture mais fotos com sobreposição."))
                        case .processingCancelled:
                            throw CancellationError()
                        case .processingComplete:
                            if let finishedModel { continuation.yield(.completed(finishedModel)) }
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

    /// Sequência preguiçosa de amostras com máscara (gera uma por vez, economizando memória).
    /// Com tapete: máscara = tapete ∪ (volume acima dele ∩ Vision). Sem tapete: só o Vision.
    /// O `id` de cada amostra é o índice da foto, para casar com as poses depois.
    private static func maskedSamples(images: [URL], frames: [MatFrameInfo?]) -> some Sequence<PhotogrammetrySample> {
        let context = CIContext()
        return images.indices.lazy.compactMap { index -> PhotogrammetrySample? in
            guard let buffer = ObjectMasker.pixelBuffer(from: images[index], context: context) else { return nil }
            var sample = PhotogrammetrySample(id: index, image: buffer)
            let vision = ObjectMasker.mask(for: buffer)
            if let frame = frames[index], frame.imageWidth == CVPixelBufferGetWidth(buffer),
               frame.imageHeight == CVPixelBufferGetHeight(buffer) {
                sample.objectMask = frame.makeMask(visionMask: vision)
            } else {
                sample.objectMask = vision
            }
            return sample
        }
    }

    /// Compara as posições de câmera da fotogrametria com as medidas pelo tapete e grava o alinhamento.
    private static func saveAlignment(poses: PhotogrammetrySession.Poses, frames: [MatFrameInfo?], model: URL,
                                      continuation: AsyncThrowingStream<ReconstructionEvent, Error>.Continuation) {
        var modelPoses: [(rotation: simd_quatf, translation: SIMD3<Float>)] = []
        var matPositions: [SIMD3<Float>] = []
        for (id, pose) in poses.posesBySample.sorted(by: { $0.key < $1.key }) {
            guard frames.indices.contains(id), let frame = frames[id] else { continue }
            modelPoses.append((pose.rotation, pose.translation))
            matPositions.append(frame.cameraPosition)
        }
        guard let alignment = MatAlignment.estimate(modelPoses: modelPoses, matPositions: matPositions) else {
            continuation.yield(.message("Não foi possível calibrar a escala pelo tapete; o modelo ficará sem escala real."))
            return
        }
        do {
            try alignment.save(forModel: model)
            continuation.yield(.message(String(format: "Escala e piso calibrados pelo tapete (%d fotos, erro médio %.1f mm).",
                                               alignment.cameraCount, alignment.rmsError * 1000)))
        } catch {
            continuation.yield(.message("Falha ao gravar o alinhamento: \(error.localizedDescription)"))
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
