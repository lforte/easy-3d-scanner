#if os(macOS)
import Foundation
import simd

/// Poses das fotos pela fotogrametria do COLMAP (licença BSD), chamando o executável `colmap`
/// (Homebrew: `brew install colmap`). Só existe no Mac: o iOS não deixa executar outros programas.
///
/// Etapas: fotos sem distorção + máscara do objeto → extração SIFT → casamento de todos os pares
/// (`SiftMatcher`) + verificação geométrica → mapper incremental com os intrínsecos do TrueDepth fixos → texto.
nonisolated enum ColmapPoseSolver {

    struct Settings: Sendable {
        /// Imagem exportada = mapa de profundidade × `scale` (640×480 → 1920×1440).
        var scale = 3
        /// Usa só os pontos de interesse sobre o objeto (máscara pela profundidade). Necessário quando o
        /// fundo e o objeto se movem de jeitos diferentes (ex.: a pessoa gira a cabeça para olhar a tela).
        var useMask = true
        var maxFeatures = 4096
        /// Linhas de execução (`-1` = todas).
        var threads = -1
        /// Reaproveita o modelo em texto de uma execução anterior na mesma pasta (para experimentos).
        var reuseExisting = false
    }

    enum Failure: LocalizedError {
        case notInstalled
        case command(String, String)
        case noModel

        var errorDescription: String? {
            switch self {
            case .notInstalled: return "COLMAP não encontrado. Instale com: brew install colmap"
            case .command(let step, let log): return "COLMAP falhou em \(step): \(log.suffix(600))"
            case .noModel: return "O COLMAP não conseguiu registrar as fotos."
            }
        }
    }

    /// Caminho do executável, se instalado.
    static var executable: URL? {
        let env = ProcessInfo.processInfo.environment
        var candidates = ["/opt/homebrew/bin/colmap", "/usr/local/bin/colmap"]
        if let custom = env["EASY3D_COLMAP"] { candidates.insert(custom, at: 0) }
        for dir in (env["PATH"] ?? "").split(separator: ":") { candidates.append("\(dir)/colmap") }
        return candidates.lazy.map { URL(fileURLWithPath: $0) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Calcula as poses. `frames[i]` é o quadro de profundidade da foto `images[i]` (sem distorção);
    /// `foreground[i]` é o mesmo quadro já recortado ao objeto (para a máscara).
    static func solve(images: [URL], frames: [DepthFrame?], foreground: [DepthFrame?], workFolder: URL,
                      settings: Settings = Settings(), log: (String) -> Void = { _ in }) throws -> SfMPoses {
        guard let colmap = executable else { throw Failure.notInstalled }
        guard let reference = frames.compactMap({ $0 }).first else { throw Failure.noModel }
        let fm = FileManager.default
        if settings.reuseExisting, let previous = loadExisting(workFolder: workFolder, count: images.count, scale: settings.scale) {
            log("Modelo do COLMAP reaproveitado de \(workFolder.path)")
            return previous
        }
        try? fm.removeItem(at: workFolder)
        let imageDir = workFolder.appendingPathComponent("images", isDirectory: true)
        let maskDir = workFolder.appendingPathComponent("masks", isDirectory: true)
        let sparseDir = workFolder.appendingPathComponent("sparse", isDirectory: true)
        for dir in [imageDir, maskDir, sparseDir] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }

        // 1. Fotos e máscaras (em paralelo: cada foto é independente)
        var names = [String](repeating: "", count: images.count)
        for i in images.indices { names[i] = String(format: "%04d.jpg", i) }
        let scale = settings.scale
        let useMask = settings.useMask
        DispatchQueue.concurrentPerform(iterations: images.count) { i in
            guard let frame = frames[i] else { return }
            if let jpeg = SfMImageExport.undistortedJPEG(photo: images[i], frame: frame, scale: scale) {
                try? jpeg.write(to: imageDir.appendingPathComponent(names[i]))
            }
            if useMask, let fg = foreground[i], let png = SfMImageExport.maskPNG(foreground: fg, scale: scale) {
                try? png.write(to: maskDir.appendingPathComponent(names[i] + ".png"))
            }
        }

        // 2. COLMAP
        let database = workFolder.appendingPathComponent("database.db").path
        let k = SfMImageExport.colmapIntrinsics(reference.intrinsics, scale: scale)
        var extract = ["feature_extractor", "--database_path", database, "--image_path", imageDir.path,
                       "--ImageReader.camera_model", "PINHOLE", "--ImageReader.single_camera", "1",
                       "--ImageReader.camera_params", k.map { String($0) }.joined(separator: ","),
                       "--FeatureExtraction.use_gpu", "0", "--FeatureExtraction.num_threads", "\(settings.threads)",
                       "--SiftExtraction.max_num_features", "\(settings.maxFeatures)"]
        if useMask { extract += ["--ImageReader.mask_path", maskDir.path] }
        try run(colmap, extract, step: "extração de pontos", log: log)
        // Casamento de todos os pares com Accelerate (veja `SiftMatcher`); o COLMAP só faz a verificação geométrica
        let matchStart = Date()
        guard let features = SiftMatcher.readDatabase(database) else { throw Failure.command("leitura do banco", "") }
        let matchList = workFolder.appendingPathComponent("matches.txt")
        try SiftMatcher.rawMatches(features).write(to: matchList, atomically: true, encoding: .utf8)
        log(String(format: "Casamento SIFT (Accelerate, %d fotos): %.1f s", features.names.count, Date().timeIntervalSince(matchStart)))
        try run(colmap, ["matches_importer", "--database_path", database, "--match_list_path", matchList.path,
                         "--match_type", "raw", "--FeatureMatching.use_gpu", "0",
                         "--FeatureMatching.num_threads", "\(settings.threads)"],
                step: "verificação geométrica", log: log)
        try run(colmap, ["mapper", "--database_path", database, "--image_path", imageDir.path,
                         "--output_path", sparseDir.path,
                         "--Mapper.ba_refine_focal_length", "0", "--Mapper.ba_refine_principal_point", "0",
                         "--Mapper.ba_refine_extra_params", "0", "--Mapper.num_threads", "\(settings.threads)"],
                step: "mapper", log: log)

        // 3. Maior modelo (o mapper pode gerar vários pedaços desconexos)
        var best: SfMPoses?
        let models = (try? fm.contentsOfDirectory(at: sparseDir, includingPropertiesForKeys: nil)) ?? []
        for model in models.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let text = workFolder.appendingPathComponent("txt_\(model.lastPathComponent)", isDirectory: true)
            try fm.createDirectory(at: text, withIntermediateDirectories: true)
            try run(colmap, ["model_converter", "--input_path", model.path, "--output_path", text.path,
                             "--output_type", "TXT"], step: "conversão do modelo", log: log)
            guard let imagesText = try? String(contentsOf: text.appendingPathComponent("images.txt"), encoding: .utf8),
                  let pointsText = try? String(contentsOf: text.appendingPathComponent("points3D.txt"), encoding: .utf8) else { continue }
            let result = ColmapTextModel.sfmPoses(images: ColmapTextModel.parseImages(imagesText),
                                                  points: ColmapTextModel.parsePoints(pointsText),
                                                  names: names, pixelScale: Float(scale))
            let count = result.poses.compactMap { $0 }.count
            log("Modelo \(model.lastPathComponent): \(count) fotos, \(result.pointCount) pontos")
            if count > (best?.poses.compactMap { $0 }.count ?? 0) { best = result }
        }
        guard let best else { throw Failure.noModel }
        return best
    }

    /// Melhor modelo em texto já convertido numa execução anterior.
    private static func loadExisting(workFolder: URL, count: Int, scale: Int) -> SfMPoses? {
        let names = (0..<count).map { String(format: "%04d.jpg", $0) }
        let folders = (try? FileManager.default.contentsOfDirectory(at: workFolder, includingPropertiesForKeys: nil)) ?? []
        var best: SfMPoses?
        for folder in folders where folder.lastPathComponent.hasPrefix("txt_") {
            guard let imagesText = try? String(contentsOf: folder.appendingPathComponent("images.txt"), encoding: .utf8),
                  let pointsText = try? String(contentsOf: folder.appendingPathComponent("points3D.txt"), encoding: .utf8) else { continue }
            let result = ColmapTextModel.sfmPoses(images: ColmapTextModel.parseImages(imagesText),
                                                  points: ColmapTextModel.parsePoints(pointsText),
                                                  names: names, pixelScale: Float(scale))
            if result.poses.compactMap({ $0 }).count > (best?.poses.compactMap { $0 }.count ?? 0) { best = result }
        }
        return best
    }

    private static func run(_ executable: URL, _ arguments: [String], step: String, log: (String) -> Void) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        // Lê enquanto roda (o COLMAP escreve muito; um pipe cheio travaria o processo)
        let buffer = OutputBuffer()
        pipe.fileHandleForReading.readabilityHandler = { handle in buffer.append(handle.availableData) }
        let start = Date()
        try process.run()
        process.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        buffer.append(pipe.fileHandleForReading.readDataToEndOfFile())
        log(String(format: "COLMAP %@: %.1f s", step, Date().timeIntervalSince(start)))
        guard process.terminationStatus == 0 else { throw Failure.command(step, buffer.text) }
    }

    private final class OutputBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
    }
}
#endif
