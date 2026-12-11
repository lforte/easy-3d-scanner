import Testing
import Foundation
import simd

/// Testes da limpeza de modelos: partes conectadas, remoção de fragmentos e editor.
struct MeshEditingTests {

    /// Cubo com vértices repetidos em cada triângulo (como nas emendas de textura da fotogrametria).
    private func unweldedCube(size: Float, offset: SIMD3<Float>) -> ScanMesh {
        let cube = ScanMesh.sampleCube(size: size)
        var out = ScanMesh(name: "cubo")
        for t in cube.triangles {
            let base = UInt32(out.positions.count)
            for i in [t.x, t.y, t.z] { out.positions.append(cube.positions[Int(i)] + offset) }
            out.triangles.append(SIMD3(base, base + 1, base + 2))
        }
        return out
    }

    /// Objeto principal (cubo grande subdividido em 2) + fragmento solto pequeno.
    private func sceneWithFragment() -> ScanMesh {
        let big = unweldedCube(size: 0.1, offset: .zero)
        let big2 = unweldedCube(size: 0.1, offset: SIMD3(0.1, 0, 0)) // encosta no primeiro (face comum)
        let small = unweldedCube(size: 0.01, offset: SIMD3(0.5, 0.3, 0))
        return ScanMesh.merged([big, big2, small], name: "cena")
    }

    @Test func weldedComponentsIgnoreSeams() {
        let mesh = unweldedCube(size: 0.1, offset: .zero)
        // Sem soldar, seriam 12 "partes" (uma por triângulo)
        #expect(mesh.connectedComponents().count == 1)
        let scene = sceneWithFragment()
        let parts = scene.connectedComponents()
        #expect(parts.count == 2)
        #expect(parts[0].count == 24 && parts[1].count == 12)
    }

    @Test func removeFragmentsKeepsMainObject() {
        let cleaned = sceneWithFragment().largestConnectedComponent()
        #expect(cleaned.triangles.count == 24)
        #expect(cleaned.bounds.max.y < 0.051, "o fragmento estava em y = 0,3 m")
    }

    @Test func editorSelectDeleteUndoAndFloorCut() {
        let editor = MeshEditor(mesh: sceneWithFragment())
        #expect(editor.partCount == 2)

        editor.selectLooseParts()
        #expect(editor.selectedParts.count == 1 && editor.selectedTriangleCount == 12)
        editor.deleteSelected()
        #expect(editor.mesh.triangles.count == 24 && editor.partCount == 1 && editor.canUndo)

        editor.undo()
        #expect(editor.mesh.triangles.count == 36 && !editor.canUndo)

        // Corte de 110 mm a partir da base (cubos de 100 mm): sobra só o fragmento (y ≈ 0,3 m)
        editor.floorCutMM = 110
        editor.applyFloorCut()
        #expect(editor.mesh.triangles.count == 12)
        // Ajustar de novo o controle refaz o corte a partir do original (sem acumular)
        editor.floorCutMM = 5
        editor.applyFloorCut()
        #expect(editor.mesh.triangles.count == 36 - 4, "5 mm remove só as 4 faces da base dos dois cubos grandes")
        editor.undo()
        #expect(editor.mesh.triangles.count == 36)
    }
}

/// Salvar edições, orientação e "em pé" pela gravidade.
struct MeshSaveAndOrientationTests {

    @Test func archiveRoundTripKeepsEverything() throws {
        var mesh = ScanMesh.sampleCube(size: 0.1)
        mesh.colors = mesh.positions.map { _ in SIMD3(0.2, 0.4, 0.6) }
        mesh.uvs = mesh.positions.map { SIMD2($0.x, $0.y) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        try MeshArchive.save(mesh, in: folder)
        let back = try MeshArchive.load(from: folder)
        #expect(back.positions == mesh.positions && back.triangles == mesh.triangles)
        #expect(back.normals == mesh.normals && back.colors == mesh.colors && back.uvs == mesh.uvs)
        #expect(back.name == mesh.name)
        MeshArchive.delete(in: folder)
        #expect(!MeshArchive.exists(in: folder))
    }

    @Test func editorSaveDirtyAndDiscard() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cube = ScanMesh.sampleCube(size: 0.1)
        // Fragmento: um triângulo solto ao lado do cubo
        let fragment = ScanMesh(positions: [SIMD3(0.5, 0, 0), SIMD3(0.51, 0, 0), SIMD3(0.5, 0.01, 0)], triangles: [SIMD3(0, 1, 2)])
        let scene = ScanMesh.merged([cube, fragment], name: "cena")
        let editor = MeshEditor(mesh: scene, saveFolder: folder)
        #expect(!editor.isDirty)

        editor.removeFragments()
        #expect(editor.isDirty)
        try editor.save()
        #expect(!editor.isDirty && editor.hasSavedEdits)
        let (loaded, edited) = try ScanMesh.loadForEditing(model: folder.appendingPathComponent("nao-existe.usdz"), folder: folder)
        #expect(edited && loaded.triangles.count == cube.triangles.count)

        // Girar e descartar volta ao estado salvo
        editor.rotate90(axis: 0)
        #expect(editor.isDirty)
        editor.discardUnsaved()
        #expect(!editor.isDirty && editor.mesh.triangles.count == cube.triangles.count)

        // Corte ao vivo: só a prévia não altera a malha; soltar aplica
        editor.floorCutMM = 50
        editor.previewFloorCut()
        #expect(editor.mesh.triangles.count == cube.triangles.count && editor.isDirty)
        editor.applyFloorCut()
        #expect(editor.mesh.triangles.count < cube.triangles.count)
        editor.undo()
        #expect(editor.mesh.triangles.count == cube.triangles.count)
    }

    @Test func rotate90TurnsModelOnItsSide() {
        let tall = ScanMesh(positions: [SIMD3(0, 0, 0), SIMD3(0.01, 0, 0), SIMD3(0, 0.3, 0)], triangles: [SIMD3(0, 1, 2)])
        let editor = MeshEditor(mesh: tall)
        editor.rotate90(axis: 0)
        let s = editor.mesh.size
        #expect(s.y < 0.001 && abs(s.z - 0.3) < 0.001)
    }

    /// Cenário sintético: câmeras orbitando um objeto em pé; o modelo da fotogrametria sai girado e o
    /// celular mede a gravidade com outra convenção de eixos. O estimador deve achar o "para cima".
    @Test func uprightFromGravity() throws {
        let modelFromWorld = simd_quatf(angle: 1.1, axis: simd_normalize(SIMD3<Float>(0.3, 1, -0.5)))
        // Convenção desconhecida aparelho → câmera (ex.: retrato com câmera frontal)
        let deviceFromCamera = simd_float3x3(columns: (SIMD3(0, -1, 0), SIMD3(-1, 0, 0), SIMD3(0, 0, -1)))
        var rotations: [simd_quatf] = []
        var translations: [SIMD3<Float>] = []
        var gravity: [SIMD3<Float>] = []
        for i in 0..<24 {
            let yaw = simd_quatf(angle: Float(i) / 24 * 2 * .pi, axis: SIMD3(0, 1, 0))
            let pitch = simd_quatf(angle: -0.3 - 0.2 * Float(i % 3), axis: SIMD3(1, 0, 0))
            let cameraInWorld = yaw * pitch
            // Câmera a 0,5 m do objeto, olhando para ele (de cima, como numa órbita)
            let positionInWorld = cameraInWorld.act(SIMD3(0, 0, 0.5))
            rotations.append(modelFromWorld * cameraInWorld)
            translations.append(modelFromWorld.act(positionInWorld) + SIMD3(0.1, -0.2, 0.3))
            let gCamera = cameraInWorld.inverse.act(SIMD3(0, -1, 0))
            gravity.append(deviceFromCamera * gCamera)
        }
        let result = try #require(UprightEstimator.estimate(rotations: rotations, translations: translations, gravity: gravity))
        let upInModel = modelFromWorld.act(SIMD3(0, 1, 0))
        let corrected = result.rotation.act(upInModel)
        #expect(simd_dot(corrected, SIMD3(0, 1, 0)) > 0.999)
    }

    @Test func uprightRefusesWithoutCameraMotion() {
        let r = [simd_quatf](repeating: simd_quatf(angle: 0.4, axis: SIMD3(0, 1, 0)), count: 10)
        let g = [SIMD3<Float>](repeating: SIMD3(0, -1, 0), count: 10)
        let t = [SIMD3<Float>](repeating: .zero, count: 10)
        #expect(UprightEstimator.estimate(rotations: r, translations: t, gravity: g) == nil)
    }
}

#if os(macOS)
import SceneKit

/// Controles de câmera do Mac (padrão Bambu Studio).
@MainActor
struct CameraControlTests {
    @Test func zoomOrbitAndPanAroundPivot() {
        let editor = MeshEditor(mesh: ScanMesh.sampleCube(size: 0.1))
        let view = SCNView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.scene = editor.scene
        view.pointOfView = editor.cameraNode
        editor.attach(to: view)
        let pov = editor.cameraNode
        func distance() -> Float { simd_length(pov.simdWorldPosition - editor.pivot) }
        // Projeção do pivô na tela (pontos; Y para cima), calculada à mão pela câmera
        func screen() -> SIMD3<Float> {
            let local = pov.simdConvertPosition(editor.pivot, from: nil)
            let f = Float(150) / tan(Float(pov.camera!.fieldOfView) * .pi / 360)
            return SIMD3(local.x / -local.z * f, local.y / -local.z * f, 0)
        }

        let d0 = distance()
        editor.zoom(0.5)
        #expect(distance() < d0 * 0.7, "rolar para cima aproxima")
        editor.zoom(-0.5)
        #expect(abs(distance() - d0) < d0 * 0.01, "rolar para baixo afasta de volta")

        let before = screen()
        editor.orbit(dx: 80, dy: 30)
        #expect(abs(distance() - d0) < d0 * 0.001, "girar mantém a distância ao pivô")
        #expect(simd_length(screen() - before) < 1.5, "o pivô continua no mesmo lugar da tela")

        // Arrastar 50 pontos para a direita leva o pivô 50 pontos para a direita na tela
        let start = screen()
        editor.pan(dx: 50, dy: 0, viewHeight: 300)
        let moved = screen() - start
        #expect(abs(moved.x - 50) < 2 && abs(moved.y) < 2)
        // Arrastar para baixo (deltaY positivo no AppKit) leva o pivô para baixo
        let start2 = screen()
        editor.pan(dx: 0, dy: 40, viewHeight: 300)
        #expect(abs((screen() - start2).y + 40) < 2)
        #expect(simd_length(editor.pivotNode.simdWorldPosition - editor.pivot) < 1e-5, "marcador no pivô")
    }
}
#endif

#if os(macOS)
/// O zoom continua funcionando depois de deslocar a vista (o pivô fora do centro).
@MainActor
struct ZoomAfterPanTests {
    @Test func zoomKeepsWorkingAfterPan() {
        let editor = MeshEditor(mesh: ScanMesh.sampleCube(size: 0.1))
        let view = SCNView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.scene = editor.scene
        view.pointOfView = editor.cameraNode
        editor.attach(to: view)
        let pov = editor.cameraNode
        func depth() -> Float { simd_dot(editor.pivot - pov.simdWorldPosition, pov.simdWorldFront) }

        editor.pan(dx: 180, dy: -120, viewHeight: 300) // pivô bem fora do centro
        var last = depth()
        for _ in 0..<15 {
            editor.zoom(0.12)
            #expect(depth() < last || depth() <= editor.radius * 0.05 + 1e-5, "cada passo aproxima")
            last = depth()
        }
        for _ in 0..<15 {
            editor.zoom(-0.12)
            #expect(depth() > last, "cada passo afasta")
            last = depth()
        }
    }
}
#endif

#if os(macOS)
/// A rotação vertical não trava ao passar por cima do modelo nem depois da vista de cima.
@MainActor
struct OrbitVerticalTests {
    @Test func verticalOrbitNeverStops() {
        let editor = MeshEditor(mesh: ScanMesh.sampleCube(size: 0.1))
        let view = SCNView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.scene = editor.scene
        view.pointOfView = editor.cameraNode
        editor.attach(to: view)
        let pov = editor.cameraNode
        let d0 = simd_length(pov.simdWorldPosition - editor.pivot)

        // Arrasta para baixo continuamente: a câmera deve dar a volta completa por cima do modelo
        var previous = pov.simdWorldFront
        for _ in 0..<160 {
            editor.orbit(dx: 0, dy: 5)
            let front = pov.simdWorldFront
            #expect(simd_dot(front, previous) < 0.99999, "cada passo gira")
            previous = front
        }
        #expect(abs(simd_length(pov.simdWorldPosition - editor.pivot) - d0) < d0 * 0.001)

        // Vista de cima (indicador de eixos) e depois arrastar: tem que sair dela
        editor.lookAlong(SIMD3(0, 1, 0))
        pov.simdWorldTransform = pov.presentation.simdWorldTransform
        let top = pov.simdWorldFront
        editor.orbit(dx: 0, dy: -20)
        #expect(simd_dot(pov.simdWorldFront, top) < 0.999)
    }
}
#endif
