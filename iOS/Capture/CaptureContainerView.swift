import SwiftUI

/// Escolhe a tela de captura certa para cada modo e para os recursos do aparelho.
struct CaptureContainerView: View {
    let project: ScanProject
    /// Chamado ao terminar: projeto atualizado, ou `nil` se o usuário cancelou.
    let onFinish: (ScanProject?) -> Void

    @State private var trueDepthChoice: TrueDepthChoice?
    private let caps = DeviceCapabilities.current

    enum TrueDepthChoice { case face, head }

    var body: some View {
        switch project.mode {
        case .photogrammetry:
            if caps.supportsGuidedCapture {
                GuidedCaptureView(project: project, onFinish: onFinish)
            } else {
                PhotoCaptureView(project: project, style: .orbit, onFinish: onFinish)
            }
        case .turntable:
            PhotoCaptureView(project: project, style: .turntable, onFinish: onFinish)
        case .lidar:
            LiDARScanView(project: project, onFinish: onFinish)
        case .trueDepth:
            switch trueDepthChoice {
            case .face: FaceScanView(project: project, onFinish: onFinish)
            case .head: PhotoCaptureView(project: project, style: .trueDepth, onFinish: onFinish)
            case nil: trueDepthMenu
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
