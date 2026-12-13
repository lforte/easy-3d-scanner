#if os(macOS)
import Foundation

/// Protótipo híbrido rodando no Studio (Mac), pedido pelo iPhone com `ReconstructionRequest.engine == .hybrid`.
///
/// Etapas: poses pelo `DepthPoseSolver` (Swift, o mesmo código do iPhone) quando o pedido escolhe
/// `.swift`; senão pelo COLMAP (se instalado; senão, ou se ele falhar, pela fotogrametria da Apple) →
/// escala pela profundidade TrueDepth → fusão TSDF em Metal → textura nivelada → USDZ. O USDZ volta
/// ao iPhone exatamente como o modelo de um trabalho normal.
nonisolated enum HybridStudioEngine {

    /// Pasta de trabalho dentro da pasta do trabalho (COLMAP, textura e relatório).
    static let workFolderName = "hibrido"

    /// - Parameters:
    ///   - imagesFolder: fotos HEIC com profundidade embutida (e arquivos `.gravity.json`).
    ///   - outputURL: USDZ final.
    ///   - workFolder: pasta para os arquivos intermediários (apagada e recriada).
    static func reconstruct(imagesFolder: URL, outputURL: URL, workFolder: URL,
                            request: ReconstructionRequest) -> AsyncThrowingStream<ReconstructionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let fm = FileManager.default
                    try? fm.removeItem(at: workFolder)
                    try fm.createDirectory(at: workFolder, withIntermediateDirectories: true)
                    let images = PhotogrammetryEngine.imageURLs(in: imagesFolder)
                    var settings = HybridSettings()
                    settings.keepTopHeight = (request.hybridHeadOnly ?? true) ? 0.28 : nil
                    let colmapFolder = workFolder.appendingPathComponent("colmap", isDirectory: true)
                    let textureFolder = workFolder.appendingPathComponent("textura", isDirectory: true)
                    continuation.yield(.message("Protótipo híbrido no Mac: \(images.count) fotos"
                                                + (settings.keepTopHeight != nil ? ", só a cabeça" : ", objeto inteiro")))

                    let result = try await HybridReconstruction.run(
                        images: images, name: "modelo", settings: settings,
                        solver: { images, frames, foreground in
                            if request.hybridPoses == .swift {
                                continuation.yield(.message("Poses em Swift (o mesmo código do iPhone)"))
                                return try DepthPoseSolver.solve(foreground: foreground,
                                                                 log: { continuation.yield(.message($0)) }) { f, s in
                                    continuation.yield(.progress(fraction: 0.08 + 0.45 * f, stage: s, remaining: nil))
                                }
                            }
                            return try await solvePoses(images: images, frames: frames, foreground: foreground,
                                                        colmapFolder: colmapFolder) { continuation.yield(.message($0)) }
                        },
                        textureFolder: textureFolder) { fraction, stage in
                            continuation.yield(.progress(fraction: fraction, stage: stage, remaining: nil))
                        }
                    try Task.checkCancellation()

                    continuation.yield(.progress(fraction: 0.99, stage: "Gravando o modelo (USDZ)", remaining: nil))
                    try HybridUSDZ.write(result.mesh, to: outputURL)

                    // Relatório para diagnóstico (fica na pasta do trabalho no Mac)
                    var text = result.report.summary
                    if !result.report.messages.isEmpty { text += "\n" + result.report.messages.joined(separator: "\n") }
                    try? text.write(to: workFolder.appendingPathComponent("relatorio.txt"), atomically: true, encoding: .utf8)
                    for line in result.report.summary.split(separator: "\n") { continuation.yield(.message(String(line))) }
                    for line in result.report.timingLines { continuation.yield(.message("Tempo – " + line)) }
                    for line in result.report.messages { continuation.yield(.message(line)) }
                    // As fotos exportadas para o COLMAP só servem durante o cálculo
                    try? fm.removeItem(at: colmapFolder.appendingPathComponent("images"))
                    try? fm.removeItem(at: colmapFolder.appendingPathComponent("masks"))

                    continuation.yield(.completed(outputURL))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// COLMAP quando disponível; a fotogrametria da Apple (`.poses`) como alternativa.
    private static func solvePoses(images: [URL], frames: [DepthFrame?], foreground: [DepthFrame?],
                                   colmapFolder: URL, log: @escaping @Sendable (String) -> Void) async throws -> SfMPoses {
        if ColmapPoseSolver.executable != nil {
            do {
                log("Poses pelo COLMAP")
                return try ColmapPoseSolver.solve(images: images, frames: frames, foreground: foreground,
                                                  workFolder: colmapFolder, log: log)
            } catch {
                log("O COLMAP falhou (\(error.localizedDescription)). Usando a fotogrametria da Apple.")
            }
        } else {
            log("COLMAP não instalado no Mac (brew install colmap). Usando a fotogrametria da Apple.")
        }
        try Task.checkCancellation()
        return try await ApplePoseSolver.solve(images: images, foreground: foreground, log: log)
    }
}
#endif
