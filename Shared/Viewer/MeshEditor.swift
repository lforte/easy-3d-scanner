import Foundation
import SceneKit
import Observation
import simd

/// Estado de edição de um modelo (iPhone e Mac): corte da base, remoção de fragmentos,
/// seleção de partes soltas, orientação, desfazer e salvar.
@Observable
final class MeshEditor {
    /// Malha atual (já editada). É a que deve ser exportada e salva.
    private(set) var mesh: ScanMesh
    /// Partes selecionadas (índices em `components`).
    private(set) var selectedParts: Set<Int> = []
    /// Quando ligado, tocar/clicar no modelo seleciona a parte tocada.
    var isSelecting = false
    /// Altura do corte da base, em milímetros (a partir do ponto mais baixo).
    var floorCutMM: Double = 0
    private(set) var canUndo = false
    private(set) var partCount = 0
    /// Há alterações que ainda não foram salvas.
    var isDirty: Bool { currentVersion != savedVersion || cutBase != nil }
    /// Existe uma versão editada salva em disco (permite "Restaurar original").
    private(set) var hasSavedEdits: Bool
    /// Orientação da câmera, para o indicador de eixos (atualizada enquanto a vista gira).
    private(set) var cameraOrientation = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
    /// Mostra os anéis de rotação em volta do modelo (como no Blender).
    var showsRotationRings = true
    /// Centro do modelo na tela (pontos da vista) e raio dos anéis de rotação; `nil` = fora da tela.
    private(set) var screenCenter: CGPoint?
    private(set) var screenRadius: CGFloat = 100

    /// Cena exibida. O nó do modelo é mantido; só a geometria é trocada a cada edição.
    @ObservationIgnored let scene: SCNScene
    @ObservationIgnored let modelNode: SCNNode
    @ObservationIgnored let cameraNode: SCNNode
    /// Raio aproximado do modelo (m), usado para calibrar o deslocamento da câmera.
    @ObservationIgnored private(set) var radius: Float
    /// Vista 3D que mostra a cena (para centralizar o pivô de rotação).
    @ObservationIgnored weak var view: SCNView?
    /// Pasta onde a versão editada é salva (`nil` = não salva).
    @ObservationIgnored let saveFolder: URL?

    @ObservationIgnored private var history: [(mesh: ScanMesh, version: Int)] = []
    @ObservationIgnored private var currentVersion = 0
    @ObservationIgnored private var savedVersion = 0
    @ObservationIgnored private var nextVersion = 1
    @ObservationIgnored private var components: [[Int]] = []
    @ObservationIgnored private var partOfTriangle: [Int32] = []
    @ObservationIgnored private var geometryGroups: [[Int]] = []
    /// Malha antes do corte em andamento (o controle refaz o corte sempre a partir dela).
    private var cutBase: ScanMesh?
    @ObservationIgnored private var cutPreviewing = false

    init(mesh: ScanMesh, saveFolder: URL? = nil, isEdited: Bool = false) {
        self.mesh = mesh
        self.saveFolder = saveFolder
        hasSavedEdits = isEdited
        scene = ScanMeshScene.makeScene(for: mesh)
        modelNode = scene.rootNode.childNode(withName: ScanMeshScene.modelNodeName, recursively: false) ?? SCNNode()
        cameraNode = scene.rootNode.childNode(withName: "camera", recursively: false) ?? SCNNode()
        radius = max(simd_length(mesh.size) / 2, 0.01)
        pivotNode = Self.makePivotMarker()
        scene.rootNode.addChildNode(pivotNode)
        recomputeParts()
        refreshGeometry()
    }

    /// Ponto em volta do qual a câmera gira: o centro do modelo (que fica com a base em Y = 0).
    var pivot: SIMD3<Float> { SIMD3(0, mesh.size.y / 2, 0) }

    /// Marcador do pivô (ponto laranja com anel branco), sempre desenhado por cima do modelo.
    @ObservationIgnored let pivotNode: SCNNode

    private static func makePivotMarker() -> SCNNode {
        func material(_ color: CGColor) -> SCNMaterial {
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = color
            m.readsFromDepthBuffer = false
            m.writesToDepthBuffer = false
            return m
        }
        let root = SCNNode()
        root.name = "pivo"
        let dot = SCNNode(geometry: SCNSphere(radius: 0.35))
        dot.geometry?.materials = [material(CGColor(red: 1, green: 0.55, blue: 0.1, alpha: 1))]
        dot.renderingOrder = 1001
        let ring = SCNNode(geometry: SCNTorus(ringRadius: 0.8, pipeRadius: 0.07))
        ring.geometry?.materials = [material(CGColor(red: 1, green: 1, blue: 1, alpha: 0.9))]
        ring.simdEulerAngles = SIMD3(.pi / 2, 0, 0) // de frente para a câmera
        ring.renderingOrder = 1000
        root.addChildNode(ring)
        root.addChildNode(dot)
        // O anel sempre de frente para quem olha
        root.constraints = [SCNBillboardConstraint()]
        return root
    }

    var canSelectParts: Bool { !mesh.isPointCloud && !mesh.triangles.isEmpty }
    var selectedTriangleCount: Int { selectedParts.reduce(0) { $0 + components[$1].count } }

    // MARK: Seleção

    /// Chamado pelo toque/clique: `group` e `face` vêm do hit test do SceneKit.
    func toggleSelection(group: Int, face: Int) {
        guard isSelecting, geometryGroups.indices.contains(group), geometryGroups[group].indices.contains(face) else { return }
        let triangle = geometryGroups[group][face]
        let part = Int(partOfTriangle[triangle])
        if selectedParts.contains(part) { selectedParts.remove(part) } else { selectedParts.insert(part) }
        refreshGeometry()
    }

    /// Seleciona todas as partes menos a maior (o objeto principal).
    func selectLooseParts() {
        isSelecting = true
        selectedParts = Set(components.indices.dropFirst())
        refreshGeometry()
    }

    func clearSelection() {
        selectedParts = []
        refreshGeometry()
    }

    // MARK: Edições

    func deleteSelected() {
        guard !selectedParts.isEmpty else { return }
        commit(mesh.removingTriangles(Set(selectedParts.flatMap { components[$0] })))
    }

    func keepOnlySelected() {
        guard !selectedParts.isEmpty else { return }
        commit(mesh.keepingTriangles(selectedParts.flatMap { components[$0] }))
    }

    /// Mantém só a maior parte conectada.
    func removeFragments() {
        guard let biggest = components.first, components.count > 1 else { return }
        commit(mesh.keepingTriangles(biggest))
    }

    /// Gira o modelo 90° em torno de um eixo da cena (0 = X, 1 = Y vertical, 2 = Z).
    /// Serve para corrigir modelos que ficaram deitados ou de cabeça para baixo.
    func rotate90(axis: Int, clockwise: Bool = false) {
        var direction = SIMD3<Float>.zero
        direction[axis] = 1
        let angle: Float = clockwise ? -.pi / 2 : .pi / 2
        var rotated = mesh
        rotated.apply(transform: simd_float4x4(simd_quatf(angle: angle, axis: direction)))
        commit(rotated)
    }

    // MARK: Rotação livre (anéis)

    /// Posição do nó antes da rotação em andamento.
    @ObservationIgnored private var rotationBase: SIMD3<Float>?

    /// Mostra o modelo girado `angle` radianos em torno de `axis` (direção na cena), pelo centro do modelo,
    /// sem recalcular a malha. Usado enquanto o anel é arrastado.
    func previewRotation(axis: SIMD3<Float>, angle: Float) {
        if rotationBase == nil { rotationBase = modelNode.simdPosition }
        guard let base = rotationBase else { return }
        let center = SIMD3<Float>(0, mesh.size.y / 2, 0)
        let r = simd_float4x4(simd_quatf(angle: angle, axis: simd_normalize(axis)))
        modelNode.simdTransform = Self.translation(center) * r * Self.translation(base - center)
    }

    /// Aplica de verdade a rotação mostrada (uma única edição para "desfazer").
    /// A câmera fica onde está; o modelo volta a apoiar a base no chão.
    func commitRotation(axis: SIMD3<Float>, angle: Float) {
        guard let base = rotationBase else { return }
        rotationBase = nil
        modelNode.simdTransform = Self.translation(base)
        guard abs(angle) > 0.0005 else { return }
        var rotated = mesh
        rotated.apply(transform: simd_float4x4(simd_quatf(angle: angle, axis: simd_normalize(axis))))
        commit(rotated, recenterCamera: false)
    }

    private static func translation(_ t: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4(t, 1)
        return m
    }

    /// Chamado a cada movimento do controle "Cortar base": mostra o corte na hora, sem recalcular a malha
    /// (a parte de baixo é escondida pela placa de vídeo). O corte de verdade é feito ao soltar.
    func previewFloorCut() {
        if cutBase == nil {
            guard floorCutMM > 0 else { return }
            cutBase = mesh
        }
        if !cutPreviewing, let base = cutBase {
            // Volta a mostrar a malha inteira (o novo corte pode ser mais baixo que o anterior)
            cutPreviewing = true
            selectedParts = []
            show(base, selected: [])
        }
        setCutPlane(Float(floorCutMM / 1000))
    }

    /// Aplica o corte com o valor atual. Ajustes seguidos valem como uma única edição ("desfazer").
    func applyFloorCut() {
        if cutBase == nil {
            guard floorCutMM > 0 else { return }
            cutBase = mesh
        }
        guard let base = cutBase else { return }
        cutPreviewing = false
        setCutPlane(nil)
        if !cutInHistory {
            history.append((base, currentVersion))
            cutInHistory = true
            canUndo = true
            currentVersion = nextVersion
            nextVersion += 1
        }
        let height = base.bounds.min.y + Float(floorCutMM / 1000)
        let cut = floorCutMM > 0 ? base.removingGeometry(below: height) : base
        mesh = cut.positions.isEmpty ? base : cut
        selectedParts = []
        recomputeParts()
        refreshGeometry(recenterCamera: false)
    }
    /// Se o corte em andamento já ocupa uma entrada no histórico.
    @ObservationIgnored private var cutInHistory = false

    func undo() {
        endCutSession()
        guard let previous = history.popLast() else { return }
        mesh = previous.mesh
        currentVersion = previous.version
        canUndo = !history.isEmpty
        afterEdit()
    }

    private func commit(_ new: ScanMesh, recenterCamera: Bool = true) {
        guard !new.positions.isEmpty else { return }
        endCutSession()
        history.append((mesh, currentVersion))
        canUndo = true
        mesh = new
        currentVersion = nextVersion
        nextVersion += 1
        afterEdit(recenterCamera: recenterCamera)
    }

    private func endCutSession() {
        cutBase = nil
        cutInHistory = false
        cutPreviewing = false
        floorCutMM = 0
        setCutPlane(nil)
    }

    private func afterEdit(recenterCamera: Bool = true) {
        selectedParts = []
        recomputeParts()
        refreshGeometry(recenterCamera: recenterCamera)
    }

    // MARK: Salvar

    /// Grava a versão editada ao lado do original.
    func save() throws {
        guard let saveFolder else { return }
        try MeshArchive.save(mesh, in: saveFolder)
        endCutSession()
        savedVersion = currentVersion
        hasSavedEdits = true
    }

    /// Descarta as alterações ainda não salvas (volta ao último estado salvo).
    func discardUnsaved() {
        endCutSession()
        while currentVersion != savedVersion, let previous = history.popLast() {
            mesh = previous.mesh
            currentVersion = previous.version
        }
        canUndo = !history.isEmpty
        afterEdit()
    }

    // MARK: Câmera

    /// Chamado pela vista a cada quadro (já na thread principal) quando a câmera se move.
    func cameraMoved(to orientation: simd_quatf) {
        cameraOrientation = orientation
        updateScreenProjection()
    }

    /// Recalcula onde o centro do modelo aparece na tela e o tamanho dos anéis de rotação
    /// (envolvem o modelo, mas sem passar do tamanho da vista).
    func updateScreenProjection() {
        guard let view, let pov = view.pointOfView else { return }
        let target = SIMD3<Float>(0, mesh.size.y / 2, 0)
        let p = view.projectPoint(SCNVector3(target))
        let edge = view.projectPoint(SCNVector3(target + pov.simdWorldRight * radius))
        guard p.z > 0, p.z < 1 else {
            if screenCenter != nil { screenCenter = nil }
            return
        }
        var center = CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
        #if os(macOS)
        center.y = view.bounds.height - center.y // no Mac a origem da vista é embaixo
        #endif
        let projected = hypot(CGFloat(edge.x) - CGFloat(p.x), CGFloat(edge.y) - CGFloat(p.y))
        let limit = max(min(view.bounds.width, view.bounds.height) * 0.4, 50)
        let r = min(max(projected * 1.05, 50), limit)
        if let old = screenCenter, hypot(old.x - center.x, old.y - center.y) < 0.5, abs(screenRadius - r) < 0.5 { return }
        screenCenter = center
        screenRadius = r
    }

    // MARK: Controles de câmera (mouse no Mac, como no Bambu Studio)

    /// Gira a câmera em volta do pivô. `dx`/`dy` em pontos de tela.
    func orbit(dx: CGFloat, dy: CGFloat) {
        guard let pov = view?.pointOfView else { return }
        // Rotação vertical livre: dá para passar por cima e por baixo do modelo (como no Blender/Bambu).
        // Com a câmera de cabeça para baixo, o giro horizontal é invertido para continuar seguindo o mouse.
        let upsideDown = pov.simdWorldUp.y < 0
        let yaw = simd_quatf(angle: -Float(dx) * 0.008 * (upsideDown ? -1 : 1), axis: SIMD3(0, 1, 0))
        let pitch = simd_quatf(angle: -Float(dy) * 0.008, axis: pov.simdWorldRight)
        let rotation = pitch * yaw
        pov.simdWorldPosition = pivot + rotation.act(pov.simdWorldPosition - pivot)
        pov.simdWorldOrientation = rotation * pov.simdWorldOrientation
        cameraMoved(to: pov.simdWorldOrientation)
    }

    /// Desloca a vista no plano da tela: o modelo (e o pivô junto) acompanha o mouse.
    func pan(dx: CGFloat, dy: CGFloat, viewHeight: CGFloat) {
        guard let pov = view?.pointOfView, viewHeight > 0 else { return }
        let depth = max(simd_dot(pivot - pov.simdWorldPosition, pov.simdWorldFront), radius * 0.05)
        let fov = Float(pov.camera?.fieldOfView ?? 60) * .pi / 180
        let perPoint = 2 * depth * tan(fov / 2) / Float(viewHeight)
        pov.simdWorldPosition += -pov.simdWorldRight * Float(dx) * perPoint + pov.simdWorldUp * Float(dy) * perPoint
        cameraMoved(to: pov.simdWorldOrientation)
    }

    /// Aproxima (`amount` > 0) ou afasta (< 0) a câmera, na direção para onde ela olha.
    func zoom(_ amount: CGFloat) {
        guard let pov = view?.pointOfView, amount != 0 else { return }
        // Distância medida ao longo da direção em que a câmera olha (não em linha reta até o pivô):
        // depois de deslocar a vista o pivô fica fora do centro, e a distância em linha reta não diminui
        // como esperado, o que fazia o zoom travar ou inverter.
        let front = pov.simdWorldFront
        let depth = simd_dot(pivot - pov.simdWorldPosition, front)
        let minDepth = radius * 0.05, maxDepth = radius * 80
        let factor = Float(exp(-Double(amount)))
        let step: Float
        if depth <= minDepth {
            // Pivô muito perto ou atrás da câmera: anda um passo fixo (para afastar ou atravessar)
            step = amount > 0 ? radius * 0.05 * Float(min(amount, 1)) : -radius * 0.2 * Float(min(-amount, 1))
        } else if amount > 0 {
            step = depth - max(depth * factor, minDepth)
        } else {
            step = depth - min(depth * factor, max(depth, maxDepth))
        }
        pov.simdWorldPosition += front * step
        cameraMoved(to: pov.simdWorldOrientation)
    }

    /// Vira a câmera para olhar o modelo de um eixo (indicador de eixos).
    func lookAlong(_ direction: SIMD3<Float>) {
        guard let view, let pov = view.pointOfView else { return }
        let target = SIMD3<Float>(0, mesh.size.y / 2, 0)
        let distance = max(simd_length(pov.simdWorldPosition - target), radius * 1.5)
        let up: SIMD3<Float> = abs(direction.y) > 0.9 ? SIMD3(0, 0, direction.y > 0 ? -1 : 1) : SIMD3(0, 1, 0)
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.3
        pov.simdWorldPosition = target + simd_normalize(direction) * distance
        pov.simdLook(at: target, up: up, localFront: SIMD3(0, 0, -1))
        SCNTransaction.commit()
        view.defaultCameraController.target = SCNVector3(target)
        cameraOrientation = pov.simdWorldOrientation
    }

    /// Prepara a vista recém-criada: pivô de rotação no centro do modelo.
    func attach(to view: SCNView) {
        self.view = view
        recenter(moveCamera: true)
    }

    // MARK: Internos

    private func recomputeParts() {
        components = canSelectParts ? mesh.connectedComponents() : []
        partCount = components.count
        partOfTriangle = [Int32](repeating: 0, count: mesh.triangles.count)
        for (part, tris) in components.enumerated() {
            for t in tris { partOfTriangle[t] = Int32(part) }
        }
    }

    private func refreshGeometry(recenterCamera: Bool = false) {
        show(mesh, selected: Set(selectedParts.flatMap { components[$0] }))
        recenter(moveCamera: recenterCamera)
    }

    private func show(_ shown: ScanMesh, selected: Set<Int>) {
        let (geometry, groups) = ScanMeshScene.geometry(for: shown, selected: selected)
        for material in geometry.materials {
            material.shaderModifiers = [.fragment: Self.cutShader]
            material.setValue(NSNumber(value: currentCutY), forKey: "cutY")
        }
        modelNode.geometry = geometry
        geometryGroups = groups
        // Base do modelo exibido em Y = 0, centro em X/Z = 0
        let b = shown.bounds
        modelNode.simdPosition = SIMD3(-(b.min.x + b.max.x) / 2, -b.min.y, -(b.min.z + b.max.z) / 2)
    }

    /// Coloca o pivô de rotação da câmera no centro do modelo atual.
    private func recenter(moveCamera: Bool) {
        radius = max(simd_length(mesh.size) / 2, 0.01)
        let target = SIMD3<Float>(0, mesh.size.y / 2, 0)
        pivotNode.simdPosition = target
        guard let view else { return }
        view.defaultCameraController.automaticTarget = false
        view.defaultCameraController.target = SCNVector3(target)
        if moveCamera, let pov = view.pointOfView {
            // Mantém a direção de onde se olha, mas aponta para o novo centro e reenquadra
            var dir = pov.simdWorldPosition - target
            if simd_length(dir) < 1e-5 { dir = SIMD3(0, 0.3, 1) }
            pov.simdWorldPosition = target + simd_normalize(dir) * radius * 2.6
            pov.simdLook(at: target, up: SIMD3(0, 1, 0), localFront: SIMD3(0, 0, -1))
            pov.camera?.zNear = Double(radius) * 0.01
            pov.camera?.zFar = Double(radius) * 100
        }
        cameraOrientation = view.pointOfView?.simdWorldOrientation ?? cameraOrientation
        updateScreenProjection()
    }

    // MARK: Corte ao vivo (shader)

    @ObservationIgnored private var currentCutY: Float = -1e6

    private func setCutPlane(_ height: Float?) {
        currentCutY = height ?? -1e6
        for material in modelNode.geometry?.materials ?? [] {
            material.setValue(NSNumber(value: currentCutY), forKey: "cutY")
        }
    }

    /// Descarta os pixels abaixo da altura `cutY` (no referencial da cena, com a base em Y = 0).
    private static let cutShader = """
    #pragma arguments
    float cutY;
    #pragma body
    float4 worldPos = scn_frame.inverseViewTransform * float4(_surface.position, 1.0);
    if (worldPos.y < cutY) { discard_fragment(); }
    """
}
