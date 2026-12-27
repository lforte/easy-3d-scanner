import SwiftUI

/// Escolhe a tela de captura certa para cada modo e para os recursos do aparelho.
struct CaptureContainerView: View {
    let project: ScanProject
    /// Acrescentando fotos a um projeto existente: pula as perguntas que só valem para captura nova
    /// (no TrueDepth, vai direto para as fotos com profundidade).
    var appending = false
    /// Chamado ao terminar: projeto atualizado, ou `nil` se o usuário cancelou.
    let onFinish: (ScanProject?) -> Void

    @State private var trueDepthChoice: TrueDepthChoice?
    @State private var matChoice: MatChoice?
    @AppStorage("matSize") private var matSize: ScanMat.Size = .a4
    @AppStorage("matDesign") private var matDesign: ScanMat.Design = .checker
    private let caps = DeviceCapabilities.current

    enum TrueDepthChoice { case face, head }
    enum MatChoice { case withMat, withoutMat }

    private var mat: ScanMat { ScanMat(size: matSize, design: matDesign) }

    var body: some View {
        switch project.mode {
        case .photogrammetry:
            switch matChoice {
            case .withMat:
                MatCaptureView(project: project, style: .orbit, mat: mat, onFinish: onFinish)
            case .withoutMat:
                if caps.supportsGuidedCapture {
                    GuidedCaptureView(project: project, onFinish: onFinish)
                } else {
                    PhotoCaptureView(project: project, style: .orbit, onFinish: onFinish)
                }
            case nil:
                matMenu
            }
        case .turntable:
            switch matChoice {
            case .withMat:
                MatCaptureView(project: project, style: .turntable, mat: mat, onFinish: onFinish)
            case .withoutMat:
                PhotoCaptureView(project: project, style: .turntable, onFinish: onFinish)
            case nil:
                matMenu
            }
        case .lidar:
            LiDARScanView(project: project, onFinish: onFinish)
        case .trueDepth:
            switch trueDepthChoice ?? (appending ? .head : nil) {
            case .face: FaceScanView(project: project, onFinish: onFinish)
            case .head: PhotoCaptureView(project: project, style: .trueDepth, onFinish: onFinish)
            case nil: trueDepthMenu
            }
        }
    }

    /// Pergunta se a captura será feita sobre o Tapete Easy3D.
    private var matMenu: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        matChoice = .withMat
                    } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text("Com o Tapete Easy3D (recomendado)").font(.headline)
                                Text(project.mode == .turntable
                                     ? "Coloque o objeto sobre o tapete impresso e gire os dois juntos. O app detecta a volta completa, dá escala real e remove o piso."
                                     : "Coloque o objeto sobre o tapete impresso. O app mostra os ângulos que faltam, fotografa sozinho, dá escala real e remove o piso.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: "checkerboard.rectangle") }
                    }
                    Picker("Desenho do tapete", selection: $matDesign) {
                        ForEach(ScanMat.Design.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Tamanho do tapete", selection: $matSize) {
                        ForEach(ScanMat.Size.allCases) { Text($0.title).tag($0) }
                    }
                    MatPrintLink(mat: mat)
                } footer: {
                    Text("Ainda não imprimiu? Use o botão acima e imprima em tamanho real (100%). O xadrez funciona melhor com objetos altos: o app se localiza com só um pedaço dele à vista.")
                }
                Section {
                    Button {
                        matChoice = .withoutMat
                    } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text("Sem tapete").font(.headline)
                                Text(project.mode == .photogrammetry && caps.supportsGuidedCapture
                                     ? "Captura guiada da Apple (Object Capture)."
                                     : "Fotos por intervalo; o objeto é separado do fundo com IA.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: "camera") }
                    }
                }
            }
            .navigationTitle(project.mode.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { onFinish(nil) }
                }
            }
        }
    }

    /// O TrueDepth sozinho gera uma malha de rosto de baixa resolução (ARKit, ~1.200 vértices).
    /// Para objetos e cabeças completas, combinamos fotos da câmera frontal + mapas de profundidade
    /// TrueDepth embutidos em cada foto, reconstruídos por fotogrametria (melhor precisão e escala real).
    private var trueDepthMenu: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        trueDepthChoice = .face
                    } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text("Rosto instantâneo").font(.headline)
                                Text("Malha facial do ARKit em tempo real. Rápido, resolução moderada.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: "face.smiling") }
                    }
                    Button {
                        trueDepthChoice = .head
                    } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text("Cabeça / objeto (alta precisão)").font(.headline)
                                Text("Fotos com profundidade TrueDepth + fotogrametria. Gire lentamente a cabeça ou o objeto diante da câmera frontal.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: "person.crop.circle.badge.checkmark") }
                    }
                }
            }
            .navigationTitle("TrueDepth")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { onFinish(nil) }
                }
            }
        }
    }
}
