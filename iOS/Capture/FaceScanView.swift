import SwiftUI
import ARKit
import SceneKit

/// Escaneamento instantâneo de rosto com a câmera TrueDepth (ARKit Face Tracking).
/// Gera a malha facial (≈1.220 vértices) colorida com a imagem da câmera frontal.
struct FaceScanView: View {
    @Environment(ScanLibrary.self) private var library
    let project: ScanProject
    let onFinish: (ScanProject?) -> Void

    @State private var tracker = FaceTracker()
    @State private var errorMessage: String?

    var body: some View {
        ZStack {
            FaceARView(tracker: tracker).ignoresSafeArea()
            VStack(spacing: 12) {
                HStack {
                    Button("Cancelar") { onFinish(nil) }.buttonStyle(.bordered)
                    Spacer()
                }
                Text(tracker.faceVisible ? "Rosto detectado. Fique parado, com expressão neutra e boa luz." : "Posicione o rosto na frente da câmera")
                    .font(.callout)
                    .padding()
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
                Spacer()
                Button {
                    capture()
                } label: {
                    Label("Capturar rosto", systemImage: "faceid").font(.headline).frame(maxWidth: 320)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!tracker.faceVisible)
            }
            .padding()
        }
        .alert("Erro", isPresented: .constant(errorMessage != nil)) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func capture() {
        guard var mesh = tracker.captureMesh() else {
            errorMessage = "Não foi possível capturar o rosto. Tente novamente."
            return
        }
        mesh.name = "rosto"
        do {
            onFinish(try library.storeMesh(mesh, in: project))
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

@Observable
final class FaceTracker: NSObject, ARSCNViewDelegate {
    private(set) var faceVisible = false
    @ObservationIgnored weak var view: ARSCNView?
    @ObservationIgnored private let ciContext = CIContext()

    func run(on view: ARSCNView) {
        self.view = view
        guard ARFaceTrackingConfiguration.isSupported else { return }
        let config = ARFaceTrackingConfiguration()
        config.maximumNumberOfTrackedFaces = 1
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    /// Malha em wireframe sobre o rosto para o usuário ver o que está sendo capturado.
    nonisolated func renderer(_ renderer: any SCNSceneRenderer, nodeFor anchor: ARAnchor) -> SCNNode? {
        guard anchor is ARFaceAnchor, let device = renderer.device,
              let geometry = ARSCNFaceGeometry(device: device) else { return nil }
        geometry.firstMaterial?.fillMode = .lines
        geometry.firstMaterial?.diffuse.contents = UIColor.cyan
        return SCNNode(geometry: geometry)
    }

    nonisolated func renderer(_ renderer: any SCNSceneRenderer, didUpdate node: SCNNode, for anchor: ARAnchor) {
        guard let face = anchor as? ARFaceAnchor else { return }
        (node.geometry as? ARSCNFaceGeometry)?.update(from: face.geometry)
        let visible = face.isTracked
        Task { @MainActor in self.faceVisible = visible }
    }

    /// Converte a geometria do rosto atual em `ScanMesh` (coordenadas locais do rosto),
    /// com cores projetadas a partir da imagem atual da câmera frontal.
    func captureMesh() -> ScanMesh? {
        guard let frame = view?.session.currentFrame,
              let face = frame.anchors.compactMap({ $0 as? ARFaceAnchor }).first else { return nil }
        let g = face.geometry
        var mesh = ScanMesh(name: "rosto")
        mesh.positions = g.vertices.map { SIMD3($0.x, $0.y, $0.z) }
        mesh.uvs = g.textureCoordinates.map { SIMD2($0.x, 1 - $0.y) }
        let idx = g.triangleIndices
        for i in stride(from: 0, to: idx.count - 2, by: 3) {
            mesh.triangles.append(SIMD3(UInt32(idx[i]), UInt32(idx[i + 1]), UInt32(idx[i + 2])))
        }
        mesh.computeNormals()

        // Projeta as cores no espaço do mundo e volta para o espaço local do rosto
        if let kf = ColorProjector.keyframe(from: frame, context: ciContext, scale: 0.5) {
            var world = mesh
            world.apply(transform: face.transform)
            ColorProjector.colorize(&world, keyframes: [kf])
            mesh.colors = world.colors
        }
        return mesh
    }
}

struct FaceARView: UIViewRepresentable {
    let tracker: FaceTracker

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.delegate = tracker
        view.automaticallyUpdatesLighting = true
        tracker.run(on: view)
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {}

    static func dismantleUIView(_ uiView: ARSCNView, coordinator: ()) {
        uiView.session.pause()
    }
}
