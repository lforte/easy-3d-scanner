import Foundation

/// Métodos de reconstrução TrueDepth que rodam no próprio iPhone/iPad, sem LiDAR e sem Mac.
/// O nome mostrado na tela é o dos algoritmos de cada um.
nonisolated enum DepthReconstructionMethod: String, CaseIterable, Identifiable, Sendable {
    /// Todos os pares de fotos por pontos de interesse + ajuste global por reprojeção.
    case reprojection
    /// Fotos vizinhas por ICP + fechamentos de laço + grafo de poses.
    case poseGraph

    var id: String { rawValue }

    var title: String {
        switch self {
        case .reprojection: return "ORB + RANSAC + TSDF"
        case .poseGraph: return "ORB + ICP + Grafo de poses + TSDF"
        }
    }

    var explanation: String {
        switch self {
        case .reprojection:
            return "Mais rápido. Compara todas as fotos entre si pelos detalhes da imagem. Recomendado para rostos e cabeças."
        case .poseGraph:
            return "Mais lento. Usa também a forma do objeto para alinhar, o que ajuda em áreas com poucos detalhes, como a nuca."
        }
    }

    /// Resultado comum aos dois métodos.
    struct Output: Sendable {
        /// Malha final: em pé, base na origem, em metros, texturizada quando possível.
        var mesh: ScanMesh
        /// Tempo total, tempo de cada etapa e números da reconstrução, uma linha cada.
        var report: [String]
    }

    /// Reconstrói a partir das fotos HEIC com profundidade TrueDepth embutida. Roda fora da thread principal.
    /// - Parameters:
    ///   - headOnly: mantém só os 28 cm de cima (o tronco se mexe em relação à cabeça); `false` = objeto inteiro.
    ///   - textureFolder: pasta onde a imagem da textura é gravada.
    func reconstruct(images: [URL], headOnly: Bool, textureFolder: URL,
                     progress: (Double, String) -> Void) throws -> Output {
        let top: Float? = headOnly ? 0.28 : nil
        switch self {
        case .reprojection:
            var settings = ReprojectionSettings()
            settings.keepTopHeight = top
            settings.texture.maxAtlasSide = 4096
            let r = try ReprojectionReconstruction.run(images: images, name: "modelo", settings: settings,
                                                       textureFolder: textureFolder, progress: progress)
            return Output(mesh: r.mesh, report: r.report.timingLines + [""]
                          + r.report.summary.split(separator: "\n").filter { !$0.hasPrefix("Tempo total") }.map(String.init)
                          + r.report.messages)
        case .poseGraph:
            var settings = PoseGraphSettings()
            settings.keepTopHeight = top
            settings.texture.maxAtlasSide = 4096
            let r = try PoseGraphReconstruction.run(images: images, name: "modelo", settings: settings,
                                                    textureFolder: textureFolder, progress: progress)
            let times = [String(format: "Total: %.1f s", r.report.totalSeconds)]
                + r.report.stageTimes.map { String(format: "%@: %.1f s", $0.stage, $0.seconds) }
            return Output(mesh: r.mesh, report: times + [""]
                          + r.report.summary.split(separator: "\n").filter { !$0.hasPrefix("  ") && !$0.hasPrefix("Total") }.map(String.init)
                          + r.report.messages)
        }
    }
}
