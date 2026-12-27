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
        // Mesma malha e mesma cor 8K do `.full`, só com os mapas úteis (ver `applyFullDetail`)
        case .full: return .custom
        }
        #else
        return .reduced
        #endif
    }

    /// Equivalente ao nível `.full` da Apple (até 100 mil triângulos e textura 8K), mas sem os mapas de
    /// deslocamento, rugosidade e oclusão. O app não os usa, e eles ocupam a maior parte do arquivo
    /// que volta para o iPhone.
    static func applyFullDetail(to config: inout PhotogrammetrySession.Configuration) {
        #if os(macOS)
        config.customDetailSpecification.maximumPolygonCount = 100_000
        config.customDetailSpecification.maximumTextureDimension = .eightK
        config.customDetailSpecification.outputTextureMaps = [.diffuseColor, .normal]
        config.customDetailSpecification.textureFormat = .png
        #endif
    }
}

/// Parâmetros de uma reconstrução por fotogrametria.
nonisolated struct ReconstructionRequest: Codable, Sendable, Equatable {
    var mode: ScanMode
    var quality: ReconstructionQuality = .reduced
    /// Aumenta a sensibilidade a detalhes (objetos lisos / pouca textura).
    var highFeatureSensitivity = false
    /// TrueDepth no Mac: usa só a cabeça de cada foto (ver `HeadMask`). Opcional porque os pedidos de
    /// versões antigas do app e os trabalhos já gravados no Mac não trazem este campo.
    var headOnly: Bool?
    /// A máscara da cabeça vale para este pedido?
    var usesHeadMask: Bool { mode == .trueDepth && headOnly == true }
    /// Gera máscaras com IA (Vision) para isolar o objeto do fundo. Obrigatório no turntable.
    var useAIMasking: Bool { mode == .turntable }
}

/// Eventos emitidos durante a reconstrução.
nonisolated enum ReconstructionEvent: Sendable {
    /// Fração negativa ou campos nulos significam "sem novidade" (ver `ProgressTracker`).
    case progress(fraction: Double, stage: String?, remaining: TimeInterval?)
    /// Começou uma fase com barra própria (ex.: enviar as fotos, depois reconstruir).
    case phase(String)
    case message(String)
    case completed(URL)
}

nonisolated enum PhotogrammetryError: LocalizedError {
    case headNotAligned
    var errorDescription: String? {
        "As fotos não se alinharam usando só a cabeça. Desligue \"Só a cabeça\" ou tire mais fotos, girando devagar."
    }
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
                    if request.quality == .full { ReconstructionQuality.applyFullDetail(to: &config) }

                    // Fotos tiradas com o tapete trazem um arquivo .mat.json com a pose da câmera.
                    let images = imageURLs(in: imagesFolder)
                    let frames = images.map { MatFrameInfo.load(forImage: $0) }
                    let usesMat = frames.contains { $0 != nil }
                    // Fotos com a gravidade medida (TrueDepth/órbita): permitem deixar o modelo em pé
                    let gravity = usesMat ? [] : images.map { GravityInfo.load(forImage: $0)?.vector }
                    let usesGravity = gravity.filter { $0 != nil }.count >= 5
                    // Objeto escolhido com um toque na captura: vale mesmo com a separação por IA desligada
                    let selections = images.map { ObjectSelection.load(forImage: $0) }
                    let useMask = request.useAIMasking || selections.contains { $0 != nil }

                    let session: PhotogrammetrySession
                    // Parte da barra de progresso já usada pelo alinhamento antecipado da cabeça
                    var progressStart = 0.0
                    if request.usesHeadMask, images.contains(where: { CaptureFrameIO.depthData(from: $0) != nil }) {
                        session = try await alignedHeadSession(images: images, config: config, continuation: continuation)
                        progressStart = headAlignmentShare
                    } else if usesGravity {
                        // Amostras numeradas (para casar com as poses), com a profundidade embutida no HEIC
                        session = try PhotogrammetrySession(input: plainSamples(images: images, mask: useMask, selections: selections),
                                                            configuration: config)
                    } else if useMask || usesMat {
                        continuation.yield(.message(usesMat ? "Usando o tapete para isolar o objeto…" : "Separando o objeto do fundo com IA…"))
                        session = try PhotogrammetrySession(input: maskedSamples(images: images, frames: frames, selections: selections),
                                                            configuration: config)
                    } else {
                        session = try PhotogrammetrySession(input: imagesFolder, configuration: config)
                    }

                    try? FileManager.default.removeItem(at: outputURL)
                    try? FileManager.default.removeItem(at: MatAlignment.url(forModel: outputURL))
                    var requests: [PhotogrammetrySession.Request] = [.modelFile(url: outputURL, detail: request.quality.detail)]
                    if usesMat || usesGravity || progressStart > 0 { requests.append(.poses) }
                    try session.process(requests: requests)
                    // O modelo só é anunciado no fim, depois de o alinhamento (se houver) estar gravado.
                    var finishedModel: URL?
                    // Cada aviso sai completo (fração, etapa e tempo), para a tela não piscar
                    var tracker = ProgressTracker(stage: stageName(.preProcessing))
                    tracker.update(fraction: progressStart, stage: nil, remaining: nil)
                    func report() {
                        continuation.yield(.progress(fraction: tracker.fraction, stage: tracker.stage, remaining: tracker.remaining()))
                    }

                    for try await output in session.outputs {
                        try Task.checkCancellation()
                        switch output {
                        // Só o pedido do modelo conta: o das poses tem barra própria e faria a etapa alternar
                        case .requestProgress(.modelFile, let fraction):
                            tracker.update(fraction: progressStart + fraction * (1 - progressStart), stage: nil, remaining: nil)
                            report()
                        case .requestProgressInfo(.modelFile, let info):
                            tracker.update(fraction: -1, stage: info.processingStage.map(stageName),
                                           remaining: info.estimatedRemainingTime)
                            report()
                        case .requestComplete(_, .modelFile(let url)):
                            finishedModel = url
                        case .requestComplete(_, .poses(let poses)):
                            if usesMat {
                                saveAlignment(poses: poses, frames: frames, model: outputURL, continuation: continuation)
                            } else {
                                saveUpright(poses: poses, gravity: gravity, images: images, model: outputURL, continuation: continuation)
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
    private static func maskedSamples(images: [URL], frames: [MatFrameInfo?],
                                      selections: [ObjectSelection?]) -> some Sequence<PhotogrammetrySample> {
        let context = CIContext()
        return images.indices.lazy.compactMap { index -> PhotogrammetrySample? in
            guard let buffer = ObjectMasker.pixelBuffer(from: images[index], context: context) else { return nil }
            var sample = PhotogrammetrySample(id: index, image: buffer)
            // A imagem já vem girada pelo EXIF; a seleção foi gravada como o sensor vê
            let selection = selections[index].map { $0.oriented(exif: ExifOrientation.value(of: images[index])) }
            let vision = ObjectMasker.mask(for: buffer, selection: selection)
            if let frame = frames[index], frame.imageWidth == CVPixelBufferGetWidth(buffer),
               frame.imageHeight == CVPixelBufferGetHeight(buffer) {
                sample.objectMask = frame.makeMask(visionMask: vision)
            } else {
                sample.objectMask = vision
            }
            return sample
        }
    }

    // MARK: - Só a cabeça (TrueDepth)

    /// Parte da barra de progresso reservada ao alinhamento antecipado da cabeça.
    private static let headAlignmentShare = 0.3
    /// Com esta fração das fotos alinhada, o primeiro recorte já serve.
    private static let enoughAligned = 0.9

    /// Sessão com a máscara da cabeça e as fotos já alinhadas (a malha aproveita o alinhamento).
    ///
    /// Só a cabeça é o melhor recorte, porque o tronco se mexe em relação a ela. Mas as fotos de costas
    /// mostram quase só cabelo e podem não se ligar às outras: a nuca fica sem foto boa e sai manchada.
    /// Nesse caso, tenta de novo com o pescoço e os ombros, que dão pontos de apoio, e fica com o recorte
    /// que alinhar mais fotos.
    private static func alignedHeadSession(images: [URL], config: PhotogrammetrySession.Configuration,
                                           continuation: AsyncThrowingStream<ReconstructionEvent, Error>.Continuation)
    async throws -> PhotogrammetrySession {
        continuation.yield(.message("Isolando a cabeça pela profundidade de cada foto…"))
        func attempt(_ height: Float) async throws -> (session: PhotogrammetrySession, aligned: Int) {
            let session = try PhotogrammetrySession(input: plainSamples(images: images, headHeight: height), configuration: config)
            return (session, try await alignedCount(session, continuation: continuation))
        }
        let head = try await attempt(HeadMask.headHeight)
        if Double(head.aligned) >= Double(images.count) * enoughAligned {
            continuation.yield(.message("\(head.aligned) de \(images.count) fotos alinhadas só com a cabeça."))
            return head.session
        }
        continuation.yield(.message("Só \(head.aligned) de \(images.count) fotos alinharam com a cabeça. Tentando com o pescoço e os ombros…"))
        let bust = try await attempt(HeadMask.bustHeight)
        let best = bust.aligned > head.aligned ? bust : head
        guard best.aligned > 0 else { throw PhotogrammetryError.headNotAligned }
        continuation.yield(.message(bust.aligned > head.aligned
            ? "\(bust.aligned) de \(images.count) fotos alinhadas com a cabeça e os ombros."
            : "Os ombros não ajudaram; usando só a cabeça."))
        return best.session
    }

    /// Alinha as fotos da sessão e devolve quantas ganharam posição (0 se o alinhamento falhar).
    private static func alignedCount(_ session: PhotogrammetrySession,
                                     continuation: AsyncThrowingStream<ReconstructionEvent, Error>.Continuation) async throws -> Int {
        try session.process(requests: [.poses])
        var count = 0
        for try await output in session.outputs {
            try Task.checkCancellation()
            switch output {
            case .requestProgress(_, let fraction):
                continuation.yield(.progress(fraction: fraction * headAlignmentShare, stage: stageName(.imageAlignment), remaining: nil))
            case .requestComplete(_, .poses(let poses)): count = poses.posesBySample.count
            case .processingCancelled: throw CancellationError()
            case .processingComplete: return count
            default: break // um erro de alinhamento vale como nenhuma foto alinhada
            }
        }
        return count
    }

    /// Amostras sem tapete, numeradas pelo índice da foto. A imagem fica na orientação do sensor para
    /// coincidir com o mapa de profundidade (TrueDepth/LiDAR), que é anexado quando existe.
    /// Com `headHeight`, só os metros de cima da pessoa entram (ver `HeadMask`).
    private static func plainSamples(images: [URL], mask: Bool = false, selections: [ObjectSelection?] = [],
                                     headHeight: Float? = nil) -> some Sequence<PhotogrammetrySample> {
        let context = CIContext()
        return images.indices.lazy.compactMap { index -> PhotogrammetrySample? in
            guard let buffer = ObjectMasker.pixelBuffer(from: images[index], context: context, applyOrientation: false) else { return nil }
            var sample = PhotogrammetrySample(id: index, image: buffer)
            sample.depthDataMap = depthMap(from: images[index])
            if let headHeight {
                sample.objectMask = HeadMask.pixelBuffer(forImage: images[index], width: CVPixelBufferGetWidth(buffer),
                                                         height: CVPixelBufferGetHeight(buffer), keeping: headHeight)
            } else if mask {
                sample.objectMask = ObjectMasker.mask(for: buffer, selection: selections.isEmpty ? nil : selections[index])
            }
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
    private static func saveUpright(poses: PhotogrammetrySession.Poses, gravity: [SIMD3<Float>?], images: [URL], model: URL,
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
        let alignment: MatAlignment
        let message: String
        if let result = UprightEstimator.estimate(rotations: rotations, translations: translations, gravity: vectors) {
            alignment = MatAlignment(matrix: simd_float4x4(result.rotation).flat, scale: 1, rmsError: result.spread,
                                     cameraCount: result.cameraCount, removesFloor: false)
            message = "Modelo colocado em pé pela gravidade medida em \(result.cameraCount) fotos."
        } else if let rotation = uprightFromPhotos(poses: poses, images: images) {
            alignment = MatAlignment(matrix: simd_float4x4(rotation).flat, scale: 1, rmsError: 0,
                                     cameraCount: poses.posesBySample.count, removesFloor: false)
            message = "Modelo colocado em pé pela orientação das fotos."
        } else {
            continuation.yield(.message("Não foi possível descobrir o lado de cima; ajuste a orientação no visualizador."))
            return
        }
        do {
            try alignment.save(forModel: model)
            continuation.yield(.message(message))
        } catch {
            continuation.yield(.message("Falha ao gravar a orientação: \(error.localizedDescription)"))
        }
    }

    /// Plano B da gravidade: a média do "para cima" das fotos. Serve quando quem se mexe é a pessoa (baixa e
    /// levanta a cabeça) e a gravidade deixa de apontar sempre para o mesmo lado do modelo.
    private static func uprightFromPhotos(poses: PhotogrammetrySession.Poses, images: [URL]) -> simd_quatf? {
        var sum = SIMD3<Float>.zero
        for (id, pose) in poses.posesBySample where images.indices.contains(id) {
            let source = CGImageSourceCreateWithURL(images[id] as CFURL, nil)
            let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
            let up = ExifOrientation.imageUp((properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1)
            // A câmera da fotogrametria tem o Y para cima; `imageUp` usa o Y da imagem, para baixo
            sum += pose.rotation.act(SIMD3(up.x, -up.y, 0))
        }
        let mean = sum / Float(max(1, poses.posesBySample.count))
        // Direções espalhadas (celular girado de vários jeitos): melhor não mexer
        guard simd_length(mean) > 0.7 else { return nil }
        return simd_quatf(from: simd_normalize(mean), to: SIMD3(0, 1, 0))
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
