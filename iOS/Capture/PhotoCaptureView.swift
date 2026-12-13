import SwiftUI
import AVFoundation

/// Captura de fotos para fotogrametria (órbita manual, turntable ou TrueDepth).
struct PhotoCaptureView: View {
    enum Style {
        case orbit, turntable, trueDepth

        var title: String {
            switch self {
            case .orbit: return "Fotogrametria"
            case .turntable: return "Turntable"
            case .trueDepth: return "TrueDepth"
            }
        }

        var instructions: String {
            switch self {
            case .orbit:
                return "Ande devagar ao redor do objeto mantendo-o no centro. Faça 3 voltas: baixa, média e alta."
            case .turntable:
                return "Fixe o iPhone num tripé. Coloque o objeto no centro do prato giratório, sobre fundo liso, e gire devagar. Faça uma volta com a câmera baixa e outra mais alta."
            case .trueDepth:
                return "Fique a 30–50 cm da câmera frontal e gire a cabeça (ou o objeto) lentamente para os lados, para cima e para baixo."
            }
        }

        var recommendedPhotos: Int {
            switch self {
            case .orbit: return 60
            case .turntable: return 72
            case .trueDepth: return 40
            }
        }
    }

    @Environment(ScanLibrary.self) private var library
    let project: ScanProject
    let style: Style
    let onFinish: (ScanProject?) -> Void

    @State private var camera = CameraCaptureController()
    @State private var showInstructions = true

    var body: some View {
        ZStack {
            CameraPreview(session: camera.session, mirrored: style == .trueDepth,
                          overlay: style == .trueDepth ? camera.depthFilter.displayLayer : nil)
                .ignoresSafeArea()

            if style == .turntable {
                // Guia de enquadramento: o objeto deve ficar dentro do círculo
                Circle()
                    .strokeBorder(.white.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .frame(width: 260, height: 260)
            }

            VStack(spacing: 12) {
                HStack {
                    Button("Cancelar") {
                        camera.stop()
                        onFinish(nil)
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    if showsDepthFilter {
                        Button {
                            camera.depthFilterSettings.enabled.toggle()
                        } label: {
                            Label("Filtro", systemImage: camera.depthFilterSettings.enabled
                                  ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                                .font(.caption.bold())
                                .padding(8)
                                .background(camera.depthFilterSettings.enabled ? Color.red.opacity(0.8) : Color.gray.opacity(0.6),
                                            in: .capsule)
                        }
                        .accessibilityLabel(camera.depthFilterSettings.enabled ? "Desligar filtro de profundidade" : "Ligar filtro de profundidade")
                    }
                    if camera.depthEnabled {
                        Label("Profundidade", systemImage: "cube.transparent")
                            .font(.caption.bold())
                            .padding(8)
                            .background(.green.opacity(0.8), in: .capsule)
                    }
                }
                if showInstructions {
                    Text(style.instructions)
                        .font(.callout)
                        .padding()
                        .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
                        .onTapGesture { showInstructions = false }
                }
                Spacer()
                if showsDepthFilter, camera.depthFilterSettings.enabled {
                    depthFilterPanel
                }
                progress
                controls
            }
            .padding()
        }
        .tint(.white)
        .onAppear {
            camera.start(camera: style == .trueDepth ? .front : .back,
                         saveTo: library.captureFolder(for: project))
            // TrueDepth e turntable sem tapete: 1 foto a cada 0,5 s no automático (o Mac recebe mais vistas).
            // O turntable com o tapete Easy3D usa outra tela (MatCaptureView), que dispara pelos ângulos.
            camera.interval = style == .orbit ? 1.0 : 0.5
        }
        .onDisappear { camera.stop() }
        .alert("Câmera", isPresented: .constant(camera.errorMessage != nil)) {
            Button("OK") { onFinish(nil) }
        } message: {
            Text(camera.errorMessage ?? "")
        }
    }

    /// O filtro de profundidade só existe no TrueDepth, quando a profundidade ao vivo está disponível.
    private var showsDepthFilter: Bool { style == .trueDepth && camera.depthFilterAvailable }

    /// Ajuste da faixa de distância do filtro (automático pelo objeto mais próximo ou manual).
    private var depthFilterPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Faixa", selection: $camera.depthFilterSettings.automatic) {
                Text("Automático").tag(true)
                Text("Manual").tag(false)
            }
            .pickerStyle(.segmented)
            Toggle(isOn: $camera.depthFilterSettings.headOnly) {
                Text(camera.depthFilterSettings.headOnly && !camera.faceFound
                     ? "Só cabeça (procurando rosto…)" : "Só cabeça")
                    .font(.caption)
            }
            if camera.depthFilterSettings.automatic {
                HStack {
                    Text("Profundidade do objeto: \(Int(camera.depthFilterSettings.thickness * 100)) cm")
                        .font(.caption.monospacedDigit())
                    Slider(value: $camera.depthFilterSettings.thickness, in: 0.1...1.0, step: 0.05)
                }
            } else {
                HStack {
                    Text("Distância máxima: \(Int(camera.depthFilterSettings.manualFar * 100)) cm")
                        .font(.caption.monospacedDigit())
                    Slider(value: $camera.depthFilterSettings.manualFar, in: 0.2...2.0, step: 0.05)
                }
            }
            Text(depthRangeText)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
    }

    private var depthRangeText: String {
        guard let r = camera.depthRange else {
            return "Aponte para o objeto: nada foi encontrado no centro da imagem."
        }
        return "Objeto entre \(Int(r.near * 100)) e \(Int(r.far * 100)) cm • vermelho = fundo removido"
    }

    private var progress: some View {
        let fraction = min(1, Double(camera.photoCount) / Double(style.recommendedPhotos))
        return VStack(spacing: 4) {
            ProgressView(value: fraction)
                .tint(fraction >= 1 ? .green : .accentColor)
            Text("\(camera.photoCount) fotos • recomendado: \(style.recommendedPhotos)+")
                .font(.caption.monospacedDigit())
        }
        .padding(10)
        .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
    }

    private var controls: some View {
        VStack(spacing: 12) {
            if style != .trueDepth || camera.isAutoCapturing {
                HStack {
                    Text("Intervalo: \(camera.interval, specifier: "%.1f") s").font(.caption)
                    Slider(value: $camera.interval, in: 0.5...3, step: 0.25)
                }
                .padding(.horizontal, 10)
            }
            HStack(spacing: 24) {
                Button {
                    camera.isAutoCapturing.toggle()
                } label: {
                    Label(camera.isAutoCapturing ? "Pausar" : "Automático",
                          systemImage: camera.isAutoCapturing ? "pause.circle" : "timer")
                }
                .buttonStyle(.bordered)

                // No automático, o botão central pausa; parado, tira uma foto
                Button {
                    if camera.isAutoCapturing { camera.isAutoCapturing = false } else { camera.capturePhoto() }
                } label: {
                    Image(systemName: camera.isAutoCapturing ? "pause.circle.fill" : "circle.inset.filled")
                        .font(.system(size: 72))
                        .foregroundStyle(camera.isAutoCapturing ? .red : .white)
                }
                .disabled(!camera.isRunning)
                .accessibilityLabel(camera.isAutoCapturing ? "Pausar" : "Tirar foto")

                // Cor própria: a tela usa branco como cor de destaque e o texto sumia
                Button("Concluir") { finish() }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(camera.photoCount < 10)
            }
        }
    }

    private func finish() {
        camera.stop()
        var p = project
        p.imageCount = camera.photoCount
        library.save(p)
        onFinish(p)
    }
}

/// Pré-visualização da câmera (AVCaptureVideoPreviewLayer).
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var mirrored = false
    /// Camada desenhada por cima da imagem (vídeo + sobreposição do filtro de profundidade, sincronizados).
    var overlay: CALayer? = nil

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var overlay: CALayer?

        override func layoutSubviews() {
            super.layoutSubviews()
            // Mesmo enquadramento da prévia (preenche a tela, 4:3 cortado como a câmera)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            overlay?.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.backgroundColor = .black
        if let overlay {
            view.layer.addSublayer(overlay)
            view.overlay = overlay
        }
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}
}
