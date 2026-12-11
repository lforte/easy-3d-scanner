import SwiftUI
import RealityKit

/// Captura guiada com o Object Capture da Apple (aparelhos com LiDAR).
///
/// É o mesmo fluxo "estilo Qlone" que guia o usuário: detecta o objeto, mostra a caixa
/// delimitadora, dispara fotos automaticamente nos ângulos certos e indica quando
/// a volta está completa. As fotos já saem com profundidade e gravidade embutidas.
struct GuidedCaptureView: View {
    @Environment(ScanLibrary.self) private var library
    let project: ScanProject
    let onFinish: (ScanProject?) -> Void

    @State private var session = ObjectCaptureSession()
    @State private var showPassOptions = false
    @State private var errorMessage: String?

    var body: some View {
        ZStack {
            ObjectCaptureView(session: session)
                .ignoresSafeArea()

            VStack {
                topBar
                Spacer()
                if let tip = feedbackText {
                    Text(tip)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: .capsule)
                }
                controls
                    .padding(.bottom, 24)
            }
            .padding()
        }
        .task { start() }
        .onChange(of: session.userCompletedScanPass) { _, done in
            if done { showPassOptions = true }
        }
        .onChange(of: session.state) { _, state in
            switch state {
            case .completed: finish()
            case .failed(let error): errorMessage = error.localizedDescription
            default: break
            }
        }
        .confirmationDialog("Volta completa!", isPresented: $showPassOptions, titleVisibility: .visible) {
            Button("Nova volta (ângulo mais alto)") { session.beginNewScanPass() }
            Button("Virar o objeto e continuar") { session.beginNewScanPassAfterFlip() }
            Button("Concluir captura") { session.finish() }
        } message: {
            Text("Para um modelo completo, faça 3 voltas: baixa, média e alta. Vire o objeto para capturar a base.")
        }
        .alert("Erro na captura", isPresented: .constant(errorMessage != nil)) {
            Button("OK") { onFinish(nil) }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var topBar: some View {
        HStack {
            Button("Cancelar") {
                session.cancel()
                onFinish(nil)
            }
            .buttonStyle(.bordered)
            Spacer()
            if session.state == .capturing {
                Text("\(session.numberOfShotsTaken)/\(session.maximumNumberOfInputImages) fotos")
                    .font(.footnote.monospacedDigit())
                    .padding(8)
                    .background(.ultraThinMaterial, in: .capsule)
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        switch session.state {
        case .ready:
            primaryButton("Detectar objeto", icon: "viewfinder") {
                _ = session.startDetecting()
            }
        case .detecting:
            VStack(spacing: 10) {
                Text("Ajuste a caixa ao redor do objeto")
                    .font(.footnote).foregroundStyle(.white)
                primaryButton("Iniciar captura", icon: "record.circle") { session.startCapturing() }
                Button("Detectar novamente") { session.resetDetection() }
                    .foregroundStyle(.white)
            }
        case .capturing:
            HStack {
                Button("Concluir") { session.finish() }
                    .buttonStyle(.borderedProminent)
                Spacer()
                Button {
                    session.requestImageCapture()
                } label: {
                    Image(systemName: "camera.circle.fill").font(.system(size: 54))
                }
                .disabled(!session.canRequestImageCapture)
            }
        case .finishing:
            ProgressView("Finalizando…").tint(.white).foregroundStyle(.white)
        default:
            EmptyView()
        }
    }

    private func primaryButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.headline)
                .frame(maxWidth: 320)
                .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
    }

    private var feedbackText: String? {
        let f = session.feedback
        if f.contains(.objectTooClose) { return "Afaste-se um pouco do objeto" }
        if f.contains(.objectTooFar) { return "Aproxime-se do objeto" }
        if f.contains(.movingTooFast) { return "Mova-se mais devagar" }
        if f.contains(.environmentTooDark) { return "Ambiente muito escuro" }
        if f.contains(.environmentLowLight) { return "Pouca luz — melhore a iluminação" }
        if f.contains(.outOfFieldOfView) { return "Mantenha o objeto no centro da tela" }
        if f.contains(.objectNotFlippable) { return "Este objeto não deve ser virado" }
        if f.contains(.overCapturing) { return "Fotos suficientes nesta região" }
        if f.contains(.objectNotDetected) { return "Objeto não detectado" }
        return nil
    }

    private func start() {
        guard session.state == .initializing else { return }
        var config = ObjectCaptureSession.Configuration()
        config.checkpointDirectory = library.folder(for: project).appendingPathComponent("Checkpoint", isDirectory: true)
        config.isOverCaptureEnabled = true
        session.start(imagesDirectory: library.captureFolder(for: project), configuration: config)
    }

    private func finish() {
        var p = project
        p.imageCount = PhotogrammetryEngine.imageURLs(in: library.captureFolder(for: project)).count
        library.save(p)
        onFinish(p)
    }
}
