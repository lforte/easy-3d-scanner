import SwiftUI
import RealityKit
import ARKit

/// Escaneamento com LiDAR: o ARKit reconstrói a malha do ambiente em tempo real.
/// Ao concluir, a malha é colorida com as imagens da câmera e o piso/paredes podem ser
/// removidos usando a classificação semântica do próprio ARKit (IA embarcada da Apple).
struct LiDARScanView: View {
    @Environment(ScanLibrary.self) private var library
    let project: ScanProject
    let onFinish: (ScanProject?) -> Void

    @State private var scanner = LiDARScanner()
    @State private var isolateObject = true
    @State private var processing = false
    @State private var errorMessage: String?

    var body: some View {
        ZStack {
            LiDARARView(scanner: scanner).ignoresSafeArea()

            VStack(spacing: 12) {
                HStack {
                    Button("Cancelar") {
                        scanner.stop()
                        onFinish(nil)
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Text("\(scanner.anchorCount) blocos • \(scanner.keyframeCount) cores")
                        .font(.caption.monospacedDigit())
                        .padding(8)
                        .background(.ultraThinMaterial, in: .capsule)
                }
                Text("Mova o iPhone devagar ao redor do objeto, a 0,5–3 m de distância, até cobrir tudo com a malha.")
                    .font(.callout)
                    .padding()
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
                Spacer()
                Toggle("Isolar objeto (remover piso, paredes e teto)", isOn: $isolateObject)
                    .padding(10)
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
                Button {
                    finish()
                } label: {
                    if processing {
                        ProgressView().frame(maxWidth: 320)
                    } else {
                        Label("Concluir escaneamento", systemImage: "checkmark.circle")
                            .font(.headline).frame(maxWidth: 320)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(processing || scanner.anchorCount == 0)
            }
            .padding()
        }
        .alert("Erro", isPresented: .constant(errorMessage != nil)) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func finish() {
        processing = true
        let snapshot = scanner.snapshot(isolateObject: isolateObject)
        scanner.stop()
        Task {
            do {
                let mesh = try await snapshot.build()
                let saved = try library.storeMesh(mesh, in: project)
                onFinish(saved)
            } catch {
                processing = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Dados copiados da sessão AR para processamento em segundo plano.
nonisolated struct LiDARSnapshot: Sendable {
    let parts: [ScanMesh]
    let keyframes: [ColorKeyframe]
    let isolate: Bool
    let name: String

    @concurrent
    func build() async throws -> ScanMesh {
        var mesh = ScanMesh.merged(parts, name: name)
        guard !mesh.triangles.isEmpty else { throw ExportError.emptyMesh }
        if isolate { mesh = mesh.largestConnectedComponent() }
        mesh.computeNormals()
        ColorProjector.colorize(&mesh, keyframes: keyframes)
        return mesh
    }
}

/// Gerencia a sessão ARKit com reconstrução de cena.
@Observable
final class LiDARScanner: NSObject, ARSessionDelegate {
    private(set) var anchorCount = 0
    private(set) var keyframeCount = 0

    @ObservationIgnored weak var arView: ARView?
    @ObservationIgnored private var keyframes: [ColorKeyframe] = []
    @ObservationIgnored private var lastKeyframeTime: TimeInterval = 0
    @ObservationIgnored private var lastKeyframePosition = SIMD3<Float>(repeating: .infinity)
    @ObservationIgnored private let ciContext = CIContext()
    private let maxKeyframes = 60

    func run(on view: ARView) {
        arView = view
        let config = ARWorldTrackingConfiguration()
        config.sceneReconstruction = .meshWithClassification
        config.environmentTexturing = .none
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        view.session.delegate = self
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    func stop() { arView?.session.pause() }

    // MARK: ARSessionDelegate

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        MainActor.assumeIsolated {
            anchorCount = frame.anchors.lazy.filter { $0 is ARMeshAnchor }.count
            // Guarda um quadro de cor a cada 0,5 s quando a câmera se moveu ao menos 10 cm
            let t = frame.camera.transform.columns.3
            let pos = SIMD3<Float>(t.x, t.y, t.z)
            guard frame.timestamp - lastKeyframeTime > 0.5,
                  simd_distance(pos, lastKeyframePosition) > 0.10,
                  case .normal = frame.camera.trackingState,
                  let kf = ColorProjector.keyframe(from: frame, context: ciContext) else { return }
            lastKeyframeTime = frame.timestamp
            lastKeyframePosition = pos
            keyframes.append(kf)
            if keyframes.count > maxKeyframes { keyframes.remove(at: keyframes.count / 2) } // mantém início e fim
            keyframeCount = keyframes.count
        }
    }

    /// Copia a malha atual de todos os `ARMeshAnchor`.
    func snapshot(isolateObject: Bool) -> LiDARSnapshot {
        let anchors = arView?.session.currentFrame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? []
        let removed: Set<ARMeshClassification> = isolateObject ? [.floor, .wall, .ceiling, .window, .door] : []
        let parts = anchors.map { Self.mesh(from: $0, removing: removed) }
        return LiDARSnapshot(parts: parts, keyframes: keyframes, isolate: isolateObject, name: "lidar")
    }

    /// Converte um `ARMeshAnchor` em `ScanMesh` (coordenadas do mundo).
    private static func mesh(from anchor: ARMeshAnchor, removing removed: Set<ARMeshClassification>) -> ScanMesh {
        let g = anchor.geometry
        let m = anchor.transform
        var mesh = ScanMesh(name: "anchor")

        let vb = g.vertices
        let vPtr = vb.buffer.contents().advanced(by: vb.offset)
        mesh.positions.reserveCapacity(vb.count)
        for i in 0..<vb.count {
            let f = vPtr.advanced(by: i * vb.stride).assumingMemoryBound(to: Float.self)
            let w = m * SIMD4<Float>(f[0], f[1], f[2], 1)
            mesh.positions.append(SIMD3(w.x, w.y, w.z))
        }

        let fb = g.faces
        let fPtr = fb.buffer.contents()
        let classes = g.classification
        for i in 0..<fb.count {
            if let classes, !removed.isEmpty {
                let raw = classes.buffer.contents().advanced(by: classes.offset + i * classes.stride)
                    .assumingMemoryBound(to: UInt8.self).pointee
                if let c = ARMeshClassification(rawValue: Int(raw)), removed.contains(c) { continue }
            }
            let base = fPtr.advanced(by: i * fb.indexCountPerPrimitive * fb.bytesPerIndex)
            var idx = [UInt32](repeating: 0, count: 3)
            for k in 0..<3 {
                idx[k] = fb.bytesPerIndex == 4
                    ? base.advanced(by: k * 4).assumingMemoryBound(to: UInt32.self).pointee
                    : UInt32(base.advanced(by: k * 2).assumingMemoryBound(to: UInt16.self).pointee)
            }
            mesh.triangles.append(SIMD3(idx[0], idx[1], idx[2]))
        }
        return removed.isEmpty ? mesh : mesh.compacted(triangles: mesh.triangles)
    }
}

/// ARView do RealityKit mostrando a malha do LiDAR sendo construída.
struct LiDARARView: UIViewRepresentable {
    let scanner: LiDARScanner

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.debugOptions.insert(.showSceneUnderstanding)
        view.environment.sceneUnderstanding.options = []
        view.renderOptions.insert(.disableMotionBlur)
        scanner.run(on: view)
        return view
    }

    func updateUIView(_ uiView: ARView, context: Context) {}
}
