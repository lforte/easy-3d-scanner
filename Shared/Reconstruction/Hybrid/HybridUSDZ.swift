import Foundation
import SceneKit

/// Grava a malha texturizada do protótipo híbrido em USDZ (o mesmo formato que a fotogrametria da Apple
/// devolve). Assim o trabalho híbrido do Mac volta ao iPhone pelo mesmo caminho dos trabalhos normais:
/// visualizador, edição e exportação funcionam sem mudança.
nonisolated enum HybridUSDZ {

    enum Failure: LocalizedError {
        case write(URL)
        var errorDescription: String? {
            switch self {
            case .write(let url): return "Não foi possível gravar o modelo em \(url.lastPathComponent)."
            }
        }
    }

    /// Grava `mesh` (com a textura de `mesh.textureURL` embutida) em `url`.
    static func write(_ mesh: ScanMesh, to url: URL) throws {
        let scene = SCNScene()
        let node = SCNNode(geometry: ScanMeshScene.geometry(for: mesh))
        node.name = ScanMeshScene.modelNodeName
        scene.rootNode.addChildNode(node)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard scene.write(to: url, options: nil, delegate: nil, progressHandler: nil),
              FileManager.default.fileExists(atPath: url.path) else { throw Failure.write(url) }
    }
}
