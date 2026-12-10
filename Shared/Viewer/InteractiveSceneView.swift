import SwiftUI
import SceneKit
import simd

/// Visualização 3D do modelo com controle de câmera, seleção de partes por toque (iPhone) ou clique (Mac)
/// e indicador de eixos no canto (como no Blender).
///
/// No Mac também trata o Command + rolagem do mouse para mover a vista na horizontal
/// (a rolagem sozinha já move na vertical; Shift/Option + rolagem fazem zoom).
struct InteractiveSceneView: View {
    let editor: MeshEditor

    var body: some View {
        SceneCanvas(editor: editor)
            .overlay(alignment: .topTrailing) {
                AxisGizmo(editor: editor)
                    .padding(10)
            }
    }
}

// MARK: - Indicador de eixos

/// Mostra para onde apontam os eixos X (vermelho), Y (verde) e Z (azul). Segue a convenção do Blender e
/// das impressoras 3D: Z é a vertical. Tocar/clicar num círculo olha o modelo a partir daquele eixo.
private struct AxisGizmo: View {
    let editor: MeshEditor
    private let size: CGFloat = 96

    /// Eixo exibido → direção na cena (a cena usa Y para cima; o rótulo segue Z para cima).
    private struct Axis {
        let label: String
        let color: Color
        let direction: SIMD3<Float>
        let positive: Bool
    }

    private static let axes: [Axis] = [
        Axis(label: "X", color: .red, direction: SIMD3(1, 0, 0), positive: true),
        Axis(label: "Y", color: .green, direction: SIMD3(0, 0, -1), positive: true),
        Axis(label: "Z", color: .blue, direction: SIMD3(0, 1, 0), positive: true),
        Axis(label: "-X", color: .red, direction: SIMD3(-1, 0, 0), positive: false),
        Axis(label: "-Y", color: .green, direction: SIMD3(0, 0, 1), positive: false),
        Axis(label: "-Z", color: .blue, direction: SIMD3(0, -1, 0), positive: false),
    ]

    private func layout() -> [(axis: Axis, point: CGPoint, depth: Float)] {
        let inverse = editor.cameraOrientation.inverse
        let r = size / 2 - 13
        let c = CGPoint(x: size / 2, y: size / 2)
        return Self.axes.map { axis in
            let v = inverse.act(axis.direction) // no referencial da câmera
            return (axis, CGPoint(x: c.x + CGFloat(v.x) * r, y: c.y - CGFloat(v.y) * r), v.z)
        }
        .sorted { $0.depth < $1.depth } // os de trás primeiro
    }

    var body: some View {
        let items = layout()
        ZStack {
            Circle().fill(.ultraThinMaterial).opacity(0.6)
            Canvas { ctx, canvasSize in
                let c = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
                for item in items {
                    if item.axis.positive {
                        var line = Path()
                        line.move(to: c)
                        line.addLine(to: item.point)
                        ctx.stroke(line, with: .color(item.axis.color), lineWidth: 2)
                    }
                    let d: CGFloat = item.axis.positive ? 20 : 15
                    let rect = CGRect(x: item.point.x - d / 2, y: item.point.y - d / 2, width: d, height: d)
                    if item.axis.positive {
                        ctx.fill(Circle().path(in: rect), with: .color(item.axis.color))
                        ctx.draw(Text(item.axis.label).font(.system(size: 11, weight: .bold)).foregroundStyle(.white),
                                 at: item.point)
                    } else {
                        ctx.fill(Circle().path(in: rect), with: .color(item.axis.color.opacity(0.3)))
                        ctx.stroke(Circle().path(in: rect), with: .color(item.axis.color), lineWidth: 1)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .gesture(SpatialTapGesture().onEnded { value in
            // Círculo mais próximo do toque (os da frente têm prioridade)
            let hit = items.reversed().min { a, b in
                hypot(a.point.x - value.location.x, a.point.y - value.location.y)
                    < hypot(b.point.x - value.location.x, b.point.y - value.location.y)
            }
            if let hit, hypot(hit.point.x - value.location.x, hit.point.y - value.location.y) < 16 {
                editor.lookAlong(hit.axis.direction)
            }
        })
        .help("Eixos: X vermelho, Y verde, Z azul (vertical). Clique num círculo para olhar daquele lado.")
        .accessibilityLabel("Indicador de eixos")
    }
}

// MARK: - Vista SceneKit

/// Recebe toques/cliques e acompanha a câmera para o indicador de eixos.
final class SceneCoordinator: NSObject, SCNSceneRendererDelegate {
    var editor: MeshEditor
    /// Última orientação enviada ao indicador (lida/escrita só na thread de desenho).
    nonisolated(unsafe) private var lastOrientation = simd_quatf(vector: .zero)

    init(editor: MeshEditor) { self.editor = editor }

    nonisolated func renderer(_ renderer: any SCNSceneRenderer, updateAtTime time: TimeInterval) {
        guard let q = renderer.pointOfView?.presentation.simdWorldOrientation else { return }
        guard simd_length(q.vector - lastOrientation.vector) > 0.002 else { return }
        lastOrientation = q
        Task { @MainActor [weak self] in self?.editor.cameraMoved(to: q) }
    }

    @MainActor func select(at point: CGPoint, in view: SCNView) {
        guard editor.isSelecting else { return }
        let hits = view.hitTest(point, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue,
                                                 .ignoreHiddenNodes: true])
        guard let hit = hits.first(where: { $0.node === editor.modelNode }) else { return }
        editor.toggleSelection(group: hit.geometryIndex, face: hit.faceIndex)
    }

    #if os(iOS)
    @objc func tapped(_ gesture: UITapGestureRecognizer) {
        guard let view = gesture.view as? SCNView else { return }
        select(at: gesture.location(in: view), in: view)
    }
    #else
    @objc func clicked(_ gesture: NSClickGestureRecognizer) {
        guard let view = gesture.view as? SCNView else { return }
        select(at: gesture.location(in: view), in: view)
    }
    #endif
}

@MainActor
private func configure(_ view: SCNView, editor: MeshEditor, coordinator: SceneCoordinator) {
    view.scene = editor.scene
    view.pointOfView = editor.cameraNode
    view.allowsCameraControl = true
    view.autoenablesDefaultLighting = true
    view.antialiasingMode = .multisampling4X
    view.delegate = coordinator
    editor.attach(to: view)
}

#if os(iOS)
private struct SceneCanvas: UIViewRepresentable {
    let editor: MeshEditor

    func makeCoordinator() -> SceneCoordinator { SceneCoordinator(editor: editor) }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        configure(view, editor: editor, coordinator: context.coordinator)
        view.backgroundColor = .secondarySystemBackground
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(SceneCoordinator.tapped(_:)))
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.editor = editor
        if view.scene !== editor.scene { configure(view, editor: editor, coordinator: context.coordinator) }
    }
}

#else
import AppKit

private struct SceneCanvas: NSViewRepresentable {
    let editor: MeshEditor

    func makeCoordinator() -> SceneCoordinator { SceneCoordinator(editor: editor) }

    func makeNSView(context: Context) -> ModelSCNView {
        let view = ModelSCNView()
        configure(view, editor: editor, coordinator: context.coordinator)
        view.editor = editor
        view.backgroundColor = .windowBackgroundColor
        let click = NSClickGestureRecognizer(target: context.coordinator, action: #selector(SceneCoordinator.clicked(_:)))
        view.addGestureRecognizer(click)
        return view
    }

    func updateNSView(_ view: ModelSCNView, context: Context) {
        context.coordinator.editor = editor
        view.editor = editor
        if view.scene !== editor.scene { configure(view, editor: editor, coordinator: context.coordinator) }
    }
}

/// SCNView com Command + rolagem para deslocamento horizontal.
final class ModelSCNView: SCNView {
    weak var editor: MeshEditor?

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else {
            super.scrollWheel(with: event)
            return
        }
        // Mouse comum: só há rolagem vertical; usamos ela para mover na horizontal.
        let delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.scrollingDeltaX
        let scale = editor?.radius ?? 0.1
        let step = scale * (event.hasPreciseScrollingDeltas ? 0.004 : 0.06)
        defaultCameraController.translateInCameraSpaceBy(x: Float(delta) * step, y: 0, z: 0)
    }
}
#endif
