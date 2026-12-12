import Foundation
import SceneKit
import Metal
import ImageIO
import UniformTypeIdentifiers

/// Imagens da malha vista de alguns ângulos (para o relatório da pipeline), renderizadas com SceneKit
/// fora da tela.
@MainActor
enum MeshSnapshot {
    /// Grava `<prefixo>_<ângulo>.png` em `folder` para cada ângulo (graus em torno de Y; 0 = frente, +Z).
    static func write(_ mesh: ScanMesh, angles: [Float], to folder: URL, prefix: String, size: Int = 900) throws {
        let scene = ScanMeshScene.makeScene(for: mesh)
        let b = mesh.bounds
        let center = (b.min + b.max) / 2
        let radius = simd_length(b.max - b.min) / 2
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.01
        camera.camera?.zFar = 10
        camera.camera?.fieldOfView = 35
        scene.rootNode.addChildNode(camera)
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        renderer.autoenablesDefaultLighting = true
        scene.background.contents = NSColor.white
        for angle in angles {
            let a = angle * .pi / 180
            let distance = radius / tan(17.5 * .pi / 180) * 1.05
            camera.simdPosition = center + SIMD3(sin(a), 0.1, cos(a)) * distance
            camera.simdLook(at: center)
            let image = renderer.snapshot(atTime: 0, with: CGSize(width: size, height: size), antialiasingMode: .multisampling4X)
            guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let dest = CGImageDestinationCreateWithURL(folder.appendingPathComponent("\(prefix)_\(Int(angle)).png") as CFURL,
                                                             UTType.png.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, cg, nil)
            CGImageDestinationFinalize(dest)
        }
    }
}
