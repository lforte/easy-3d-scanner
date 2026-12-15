import Foundation
import RealityKit
import CoreImage
import CoreVideo
import ImageIO
@preconcurrency import AVFoundation
import simd
import os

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
nonisolated struct ReconstructionRequest: Codable, Sendable, Equatable {
    var mode: ScanMode
    var quality: ReconstructionQuality = .reduced
    /// Aumenta a sensibilidade a detalhes (objetos lisos / pouca textura).
    var highFeatureSensitivity = false
    /// Motor usado no Mac. `nil` = fotogrametria da Apple (o normal). Protocolo ScanLink 5 ou mais novo:
    /// um Studio antigo ignora o campo, por isso o iPhone só pede o híbrido a Macs com a versão 5.
    var engine: ReconstructionEngine? = nil
    /// Protótipo híbrido: mantém só a parte de cima (cabeça). `nil` = sim.
    var hybridHeadOnly: Bool? = nil
    /// Protótipo híbrido: de onde vêm as poses no Mac. `nil` = COLMAP. Protocolo 6 ou mais novo.
    var hybridPoses: HybridPoseSource? = nil
    /// Gera máscaras com IA (Vision) para isolar o objeto do fundo. Obrigatório no turntable.
    var useAIMasking: Bool { mode == .turntable }
}

/// Motores de reconstrução do Studio.
nonisolated enum ReconstructionEngine: String, Codable, Sendable {
    /// Protótipo híbrido: poses pelo COLMAP + profundidade TrueDepth (TSDF em Metal) + textura nivelada.
    case hybrid
}

/// Fonte das poses do protótipo híbrido no Mac.
nonisolated enum HybridPoseSource: String, Codable, Sendable, CaseIterable, Identifiable {
    /// COLMAP (executável instalado pelo Homebrew).
    case colmap
    /// `DepthPoseSolver`: o mesmo código Swift que roda no iPhone.
    case swift
    var id: String { rawValue }
    var title: String { self == .colmap ? "COLMAP" : "Swift (igual ao iPhone)" }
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

    /// Pasta onde o `PhotogrammetrySession` grava os temporários quando recebe as fotos uma a uma
    /// (máscaras, tapete, TrueDepth). Nesse formato ele ignora o `checkpointDirectory`, cria ali uma
    /// pasta de 2 a 4 GB por sessão e nunca a apaga. Com uma pasta de fotos, o `checkpointDirectory` vale.
    static var legacyTemporaryRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("com.apple.coreoc.Photogrammetry", isDirectory: true)
    }

    /// Apaga os temporários deixados por versões antigas. Chamar só quando nenhuma reconstrução estiver rodando.
    static func removeLegacyTemporaries() {
        try? FileManager.default.removeItem(at: legacyTemporaryRoot)
    }

    /// Reconstruções em andamento neste processo e as pastas temporárias que já existiam antes da primeira.
    private static let temporaries = OSAllocatedUnfairLock(initialState: (running: 0, existing: Set<String>()))

    private static func temporaryFolders() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: legacyTemporaryRoot.path)) ?? [])
    }

    static func beginTemporaries() {
        temporaries.withLock { state in
            if state.running == 0 { state.existing = temporaryFolders() }
            state.running += 1
        }
    }

    /// Ao terminar a última reconstrução, apaga só as pastas criadas desde a primeira. Não dá para saber
    /// qual pasta é de qual sessão, então nada é apagado enquanto outra ainda estiver rodando.
    static func endTemporaries() {
        temporaries.withLock { state in
            state.running -= 1
            guard state.running == 0 else { return }
            for name in temporaryFolders().subtracting(state.existing) {
                try? FileManager.default.removeItem(at: legacyTemporaryRoot.appendingPathComponent(name))
            }
        }
    }

    /// Executa a reconstrução das imagens em `imagesFolder` e grava um USDZ em `outputURL`.
    /// - Parameter workFolder: pasta dos arquivos intermediários da fotogrametria (vários GB). Sem ela,
    ///   usa uma pasta temporária própria. Em qualquer caso, é apagada ao terminar (com sucesso, erro
    ///   ou cancelamento): o modelo USDZ final é autocontido e reprocessar começa do zero.
    static func reconstruct(imagesFolder: URL, outputURL: URL, request: ReconstructionRequest,
                            workFolder: URL? = nil) -> AsyncThrowingStream<ReconstructionEvent, Error> {
        AsyncThrowingStream { continuation in
            let work = workFolder ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("Easy3DFotogrametria/\(UUID().uuidString)", isDirectory: true)
            let task = Task.detached(priority: .userInitiated) {
                beginTemporaries()
                // Antes de avisar o fim: quem recebe o modelo já encontra o disco limpo
                func cleanUp() {
                    try? FileManager.default.removeItem(at: work)
                    endTemporaries()
                }
                do {
                    var config = PhotogrammetrySession.Configuration()
                    // Intermediários na pasta do trabalho, e não no tmp compartilhado do sistema
                    try? FileManager.default.removeItem(at: work)
                    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                    config.checkpointDirectory = work
                    config.sampleOrdering = .sequential
                    config.featureSensitivity = request.highFeatureSensitivity ? .high : .normal
                    config.isObjectMaskingEnabled = true

                    // Fotos tiradas com o tapete trazem um arquivo .mat.json com a pose da câmera.
                    let images = imageURLs(in: imagesFolder)
                    let frames = images.map { MatFrameInfo.load(forImage: $0) }
                    let usesMat = frames.contains { $0 != nil }
                    // Fotos com a gravidade medida (TrueDepth/órbita): permitem deixar o modelo em pé
                    let gravity = usesMat ? [] : images.map { GravityInfo.load(forImage: $0)?.vector }
                    let usesGravity = gravity.filter { $0 != nil }.count >= 5

                    let session: PhotogrammetrySession
                    if usesGravity {
                        // Amostras numeradas (para casar com as poses), com a profundidade embutida no HEIC
                        session = try PhotogrammetrySession(input: plainSamples(images: images, mask: request.useAIMasking),
                                                            configuration: config)
                    } else if request.useAIMasking || usesMat {
                        continuation.yield(.message(usesMat ? "Usando o tapete para isolar o objeto…" : "Separando o objeto do fundo com IA…"))
                        session = try PhotogrammetrySession(input: maskedSamples(images: images, frames: frames),
                                                            configuration: config)
                    } else {
                        session = try PhotogrammetrySession(input: imagesFolder, configuration: config)
                    }

                    try? FileManager.default.removeItem(at: outputURL)
                    try? FileManager.default.removeItem(at: MatAlignment.url(forModel: outputURL))
                    var requests: [PhotogrammetrySession.Request] = [.modelFile(url: outputURL, detail: request.quality.detail)]
                    if usesMat || usesGravity { requests.append(.poses) }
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
                            if usesMat {
                                saveAlignment(poses: poses, frames: frames, model: outputURL, continuation: continuation)
                            } else {
                                saveUpright(poses: poses, gravity: gravity, model: outputURL, continuation: continuation)
                            }
                        case .requestError(_, let error):
                            throw error
                        case .invalidSample(let id, let reason):
                            continuation.yield(.message("Foto \(id) ignorada: \(reason)"))
                        case .stitchingIncomplete:
                            continuation.yield(.message("Algumas fotos não se conectaram. Capture mais fotos com sobreposição."))
                        case .processingCancelled:
                            throw CancellationError()
                        case .processingComplete:
                            cleanUp()
                            if let finishedModel { continuation.yield(.completed(finishedModel)) }
                            continuation.finish()
                            return
                        default:
                            break
                        }
                    }
                    cleanUp()
                    continuation.finish()
                } catch {
                    cleanUp()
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

    /// Amostras sem tapete, numeradas pelo índice da foto. A imagem fica na orientação do sensor para
    /// coincidir com o mapa de profundidade (TrueDepth/LiDAR), que é anexado quando existe.
    private static func plainSamples(images: [URL], mask: Bool) -> some Sequence<PhotogrammetrySample> {
        let context = CIContext()
        return images.indices.lazy.compactMap { index -> PhotogrammetrySample? in
            guard let buffer = ObjectMasker.pixelBuffer(from: images[index], context: context, applyOrientation: false) else { return nil }
            var sample = PhotogrammetrySample(id: index, image: buffer)
            sample.depthDataMap = depthMap(from: images[index])
            if mask { sample.objectMask = ObjectMasker.mask(for: buffer) }
            return sample
        }
    }

    /// Mapa de profundidade (metros, Float32) embutido na foto, se houver.
    private static func depthMap(from url: URL) -> CVPixelBuffer? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        for type in [kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity] {
            if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, type) as? [AnyHashable: Any],
               let depth = try? AVDepthData(fromDictionaryRepresentation: info) {
                return depth.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap
            }
        }
        return nil
    }

    /// Usa a gravidade de cada foto para deixar o modelo em pé (Y para cima) e grava a correção.
    private static func saveUpright(poses: PhotogrammetrySession.Poses, gravity: [SIMD3<Float>?], model: URL,
                                    continuation: AsyncThrowingStream<ReconstructionEvent, Error>.Continuation) {
        var rotations: [simd_quatf] = []
        var translations: [SIMD3<Float>] = []
        var vectors: [SIMD3<Float>] = []
        for (id, pose) in poses.posesBySample.sorted(by: { $0.key < $1.key }) {
            guard gravity.indices.contains(id), let g = gravity[id] else { continue }
            rotations.append(pose.rotation)
            translations.append(pose.translation)
            vectors.append(g)
        }
        guard let result = UprightEstimator.estimate(rotations: rotations, translations: translations, gravity: vectors) else {
            continuation.yield(.message("Não foi possível descobrir o lado de cima pelo acelerômetro; ajuste a orientação no visualizador."))
            return
        }
        let alignment = MatAlignment(matrix: simd_float4x4(result.rotation).flat, scale: 1, rmsError: result.spread,
                                     cameraCount: result.cameraCount, removesFloor: false)
        do {
            try alignment.save(forModel: model)
            continuation.yield(.message("Modelo colocado em pé pela gravidade medida em \(result.cameraCount) fotos."))
        } catch {
            continuation.yield(.message("Falha ao gravar a orientação: \(error.localizedDescription)"))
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
