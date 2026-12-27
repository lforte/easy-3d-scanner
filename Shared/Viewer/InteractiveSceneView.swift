import SwiftUI
import SceneKit
import simd

/// Visualização 3D do modelo com controle de câmera, seleção de partes por toque (iPhone) ou clique (Mac)
/// anéis de rotação em volta do modelo e indicador de eixos no canto (como no Blender).
///
/// No Mac os controles de mouse seguem o Bambu Studio (ver `ModelSCNView`).
struct InteractiveSceneView: View {
    let editor: MeshEditor

    var body: some View {
        SceneCanvas(editor: editor)
            .overlay {
                if editor.showsRotationRings, !editor.isMeasuring { RotationRings(editor: editor) }
            }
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

// MARK: - Anéis de rotação

/// Anéis em volta do modelo, como o giro do Blender: arrastar o anel vermelho gira em torno de X, o verde
/// em torno de Y, o azul em torno de Z (vertical) e o branco, de fora, em torno da direção de onde se olha.
/// O modelo gira ao vivo; ao soltar a rotação é aplicada (uma edição para "desfazer").
/// Perto de múltiplos de 15° o ângulo "gruda", para facilitar ângulos exatos.
/// Só os anéis recebem o arrasto; no resto da vista o arrasto continua girando a câmera.
private struct RotationRings: View {
    let editor: MeshEditor
    @State private var drag: RingDrag?

    private struct Ring {
        let color: Color
        /// Direção do eixo na cena (Y para cima). `nil` = anel da vista (branco).
        let axis: SIMD3<Float>?
    }

    /// Arrasto em andamento.
    private struct RingDrag {
        let ring: Int
        let axis: SIMD3<Float>
        /// Eixo quase de lado para a câmera: o ângulo vem do deslocamento ao longo da tangente do anel.
        let tangent: CGVector?
        /// +1 se o eixo aponta para a câmera (giro anti-horário na tela = positivo), -1 se aponta para longe.
        let sign: Double
        var lastTheta: Double
        var angle: Double = 0
        var location: CGPoint
    }

    private static let rings: [Ring] = [
        Ring(color: .red, axis: SIMD3(1, 0, 0)),
        Ring(color: .green, axis: SIMD3(0, 0, -1)),
        Ring(color: .blue, axis: SIMD3(0, 1, 0)),
        Ring(color: .black, axis: nil),
    ]
    private static let segments = 96
    /// O anel preto (vista) fica um pouco por fora dos outros.
    private static let viewRingScale: CGFloat = 1.18

    /// Pontos do anel de um eixo na tela, com a profundidade (positiva = metade da frente) e o ponto na cena.
    private func samples(_ axis: SIMD3<Float>, center: CGPoint, radius: CGFloat)
        -> [(point: CGPoint, depth: Float, world: SIMD3<Float>)] {
        let helper: SIMD3<Float> = abs(axis.y) < 0.9 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
        let u = simd_normalize(simd_cross(axis, helper))
        let v = simd_cross(axis, u)
        let inverse = editor.cameraOrientation.inverse
        return (0...Self.segments).map { i in
            let t = Float(i) / Float(Self.segments) * 2 * .pi
            let w = u * cos(t) + v * sin(t)
            let c = inverse.act(w)
            return (CGPoint(x: center.x + CGFloat(c.x) * radius, y: center.y - CGFloat(c.y) * radius), c.z, w)
        }
    }

    /// Ângulo de um ponto em volta do centro, anti-horário na tela.
    private func theta(_ p: CGPoint, _ c: CGPoint) -> Double { atan2(Double(c.y - p.y), Double(p.x - c.x)) }

    var body: some View {
        if let center = editor.screenCenter {
            let radius = editor.screenRadius
            let outer = radius * Self.viewRingScale
            let ringSamples = Self.rings.map { ring in ring.axis.map { samples($0, center: center, radius: radius) } }
            let hitPaths = ringSamples.compactMap { s in s.map { Self.frontPath($0) } }
                + [Path(ellipseIn: CGRect(x: center.x - outer, y: center.y - outer, width: outer * 2, height: outer * 2))]

            Canvas { ctx, _ in
                // Esfera clara de fundo, como no Blender
                ctx.fill(Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)),
                         with: .color(.white.opacity(0.06)))
                for (index, ring) in Self.rings.enumerated() {
                    let active = drag?.ring == index
                    let faded = drag != nil && !active
                    if let s = ringSamples[index] {
                        ctx.stroke(Self.backPath(s), with: .color(ring.color.opacity(faded ? 0.08 : 0.22)), lineWidth: 1.5)
                        ctx.stroke(Self.frontPath(s), with: .color(ring.color.opacity(faded ? 0.25 : 0.95)),
                                   style: StrokeStyle(lineWidth: active ? 5 : 3, lineCap: .round))
                    } else {
                        ctx.stroke(Path(ellipseIn: CGRect(x: center.x - outer, y: center.y - outer, width: outer * 2, height: outer * 2)),
                                   with: .color(.black.opacity(faded ? 0.25 : 0.85)), lineWidth: active ? 4 : 2)
                    }
                }
                if let drag {
                    // Linha do centro até o dedo e o ângulo atual
                    var line = Path()
                    line.move(to: center)
                    line.addLine(to: drag.location)
                    ctx.stroke(line, with: .color(.black.opacity(0.6)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    let degrees = Self.snapped(drag.angle) * 180 / .pi
                    ctx.draw(Text(String(format: "%.0f°", degrees))
                                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.black),
                             at: CGPoint(x: drag.location.x, y: drag.location.y - 28))
                }
            }
            .allowsHitTesting(false)
            .overlay {
                // Área de toque: só uma faixa em volta de cada anel
                Color.clear
                    .contentShape(RingHitShape(paths: hitPaths))
                    .gesture(dragGesture(center: center, radius: radius, samples: ringSamples))
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
                Task { @MainActor in editor.updateScreenProjection() }
            }
            .accessibilityLabel("Anéis de rotação")
        } else {
            Color.clear.allowsHitTesting(false)
        }
    }

    private func dragGesture(center: CGPoint, radius: CGFloat,
                             samples: [[(point: CGPoint, depth: Float, world: SIMD3<Float>)]?]) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                if drag == nil {
                    drag = begin(at: value.startLocation, center: center, radius: radius, samples: samples)
                }
                guard var current = drag else { return }
                if let t = current.tangent {
                    let d = value.translation
                    current.angle = Double((d.width * t.dx + d.height * t.dy) / radius)
                } else {
                    let th = theta(value.location, center)
                    var delta = th - current.lastTheta
                    if delta > .pi { delta -= 2 * .pi }
                    if delta < -.pi { delta += 2 * .pi }
                    current.angle += delta * current.sign
                    current.lastTheta = th
                }
                current.location = value.location
                drag = current
                editor.previewRotation(axis: current.axis, angle: Float(Self.snapped(current.angle)))
            }
            .onEnded { _ in
                if let drag { editor.commitRotation(axis: drag.axis, angle: Float(Self.snapped(drag.angle))) }
                drag = nil
            }
    }

    /// Escolhe o anel mais perto do ponto onde o arrasto começou.
    private func begin(at start: CGPoint, center: CGPoint, radius: CGFloat,
                       samples: [[(point: CGPoint, depth: Float, world: SIMD3<Float>)]?]) -> RingDrag? {
        var best: (ring: Int, distance: CGFloat, world: SIMD3<Float>?)?
        for (index, s) in samples.enumerated() {
            if let s {
                for sample in s where sample.depth > -0.05 {
                    let d = hypot(sample.point.x - start.x, sample.point.y - start.y)
                    if d < (best?.distance ?? .infinity) { best = (index, d, sample.world) }
                }
            } else {
                let d = abs(hypot(start.x - center.x, start.y - center.y) - radius * Self.viewRingScale)
                if d < (best?.distance ?? .infinity) { best = (index, d, nil) }
            }
        }
        guard let best, best.distance < 22 else { return nil }
        let inverse = editor.cameraOrientation.inverse
        let axis = Self.rings[best.ring].axis ?? editor.cameraOrientation.act(SIMD3(0, 0, 1))
        let facing = inverse.act(axis).z
        var tangent: CGVector?
        if let w = best.world, abs(facing) < 0.3 {
            // Eixo quase de lado: o anel vira quase uma reta e o ângulo em volta do centro fica instável
            let t = inverse.act(simd_cross(axis, w))
            let length = hypot(CGFloat(t.x), CGFloat(t.y))
            if length > 0.05 { tangent = CGVector(dx: CGFloat(t.x) / length, dy: -CGFloat(t.y) / length) }
        }
        return RingDrag(ring: best.ring, axis: axis, tangent: tangent, sign: facing >= 0 ? 1 : -1,
                        lastTheta: theta(start, center), location: start)
    }

    /// Ângulo com "ímã" de 3° nos múltiplos de 15°.
    private static func snapped(_ angle: Double) -> Double {
        let step = Double.pi / 12
        let nearest = (angle / step).rounded() * step
        return abs(angle - nearest) < 3 * .pi / 180 ? nearest : angle
    }

    private static func frontPath(_ s: [(point: CGPoint, depth: Float, world: SIMD3<Float>)]) -> Path {
        segmentsPath(s) { $0 >= -0.02 }
    }

    private static func backPath(_ s: [(point: CGPoint, depth: Float, world: SIMD3<Float>)]) -> Path {
        segmentsPath(s) { $0 < -0.02 }
    }

    private static func segmentsPath(_ s: [(point: CGPoint, depth: Float, world: SIMD3<Float>)],
                                     include: (Float) -> Bool) -> Path {
        var path = Path()
        var drawing = false
        for i in 0..<(s.count - 1) {
            if include((s[i].depth + s[i + 1].depth) / 2) {
                if !drawing { path.move(to: s[i].point) }
                path.addLine(to: s[i + 1].point)
                drawing = true
            } else {
                drawing = false
            }
        }
        return path
    }
}

/// Faixa de toque em volta dos anéis.
private nonisolated struct RingHitShape: Shape {
    let paths: [Path]

    func path(in rect: CGRect) -> Path {
        var result = Path()
        for p in paths { result.addPath(p.strokedPath(StrokeStyle(lineWidth: 28, lineCap: .round))) }
        return result
    }
}

// MARK: - Vista SceneKit

/// Recebe toques/cliques e acompanha a câmera para o indicador de eixos.
final class SceneCoordinator: NSObject, SCNSceneRendererDelegate {
    var editor: MeshEditor { didSet { pivotNode = editor.pivotNode } }
    /// Última posição/orientação da câmera enviada (lida/escrita só na thread de desenho).
    nonisolated(unsafe) private var lastTransform = simd_float4x4()
    /// Marcador do pivô (o tamanho é ajustado a cada quadro para parecer sempre igual na tela).
    nonisolated(unsafe) private var pivotNode: SCNNode?

    init(editor: MeshEditor) {
        self.editor = editor
        pivotNode = editor.pivotNode
    }

    nonisolated func renderer(_ renderer: any SCNSceneRenderer, updateAtTime time: TimeInterval) {
        guard let pov = renderer.pointOfView?.presentation else { return }
        if let pivotNode {
            let distance = simd_length(pov.simdWorldPosition - pivotNode.simdWorldPosition)
            let fov = Float(pov.camera?.fieldOfView ?? 60) * .pi / 180
            pivotNode.simdScale = SIMD3(repeating: max(distance * tan(fov / 2) * 0.045, 1e-5))
        }
        // Também acompanha deslocamento e zoom (os anéis de rotação seguem o modelo na tela)
        let m = pov.simdWorldTransform
        guard m != lastTransform else { return }
        lastTransform = m
        let q = pov.simdWorldOrientation
        Task { @MainActor [weak self] in self?.editor.cameraMoved(to: q) }
    }

    @MainActor func select(at point: CGPoint, in view: SCNView) {
        guard editor.isSelecting || editor.isMeasuring else { return }
        let hits = view.hitTest(point, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue,
                                                 .ignoreHiddenNodes: true])
        guard let hit = hits.first(where: { $0.node === editor.modelNode }) else { return }
        if editor.isMeasuring {
            editor.addMeasurePoint(hit.simdLocalCoordinates)
        } else {
            editor.toggleSelection(group: hit.geometryIndex, face: hit.faceIndex)
        }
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
    #if os(macOS)
    // No Mac os controles de mouse são próprios (padrão Bambu Studio), ver `ModelSCNView`
    view.allowsCameraControl = false
    #else
    view.allowsCameraControl = true
    #endif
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
        if context.coordinator.editor !== editor { context.coordinator.editor = editor }
        view.editor = editor
        if view.scene !== editor.scene { configure(view, editor: editor, coordinator: context.coordinator) }
    }
}

/// Controles de mouse iguais aos do Bambu Studio:
/// - rolagem: para cima aproxima, para baixo afasta;
/// - botão do meio (ou direito) arrastando: desloca a vista, levando o modelo e o pivô junto;
/// - botão esquerdo arrastando: gira em volta do pivô (ponto laranja);
/// - ⌘ + rolagem: desloca para os lados; ⌥ + rolagem: desloca para cima/baixo;
/// - trackpad: pinça para zoom.
final class ModelSCNView: SCNView {
    weak var editor: MeshEditor?
    /// Os anéis de rotação e o indicador de eixos são desenhados por cima da vista e "engoliam" a
    /// rolagem e o botão do meio quando o cursor passava sobre eles (o zoom parava de funcionar).
    /// Por isso esses eventos são capturados na janela e tratados aqui sempre que o cursor está na vista.
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Ao sair da janela (vista fechada) o monitor é removido
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        let mask: NSEvent.EventTypeMask = [.scrollWheel, .magnify, .otherMouseDragged, .rightMouseDragged]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, self.owns(event) else { return event }
            self.handle(event)
            return nil
        }
    }

    /// O evento é desta janela e o cursor está dentro da vista 3D (visível).
    private func owns(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, !isHiddenOrHasHiddenAncestor else { return false }
        let point = convert(event.locationInWindow, from: nil)
        // Menus, alertas e popovers são outras janelas, então não entram aqui
        return bounds.contains(point)
    }

    private func handle(_ event: NSEvent) {
        guard let editor else { return }
        switch event.type {
        case .scrollWheel:
            let precise = event.hasPreciseScrollingDeltas
            if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
                let delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.scrollingDeltaX
                let points = delta * (precise ? 1 : 12)
                if event.modifierFlags.contains(.command) {
                    editor.pan(dx: points, dy: 0, viewHeight: bounds.height)
                } else {
                    editor.pan(dx: 0, dy: points, viewHeight: bounds.height)
                }
            } else {
                // Valor "físico" da roda: para cima = positivo, independente da rolagem natural
                let wheel = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
                editor.zoom(wheel * (precise ? 0.01 : 0.12))
            }
        case .magnify:
            editor.zoom(event.magnification)
        case .otherMouseDragged, .rightMouseDragged:
            editor.pan(dx: event.deltaX, dy: event.deltaY, viewHeight: bounds.height)
        default:
            break
        }
    }

    // Caminho normal (quando nada está por cima); o monitor acima já trata quase tudo.
    override func scrollWheel(with event: NSEvent) { handle(event) }
    override func magnify(with event: NSEvent) { handle(event) }
    override func otherMouseDragged(with event: NSEvent) { handle(event) }
    override func rightMouseDragged(with event: NSEvent) { handle(event) }

    override func mouseDragged(with event: NSEvent) {
        editor?.orbit(dx: event.deltaX, dy: event.deltaY)
    }

    override func otherMouseDown(with event: NSEvent) { NSCursor.closedHand.push() }
    override func otherMouseUp(with event: NSEvent) { NSCursor.pop() }
}
#endif
