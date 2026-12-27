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
    @State private var showCamera = false
    /// Camada da câmera: converte entre a tela e a imagem do sensor.
    @State private var preview = CameraPreview.Proxy()

    var body: some View {
        ZStack {
            CameraPreview(session: camera.session, mirrored: style == .trueDepth, proxy: preview)
                .onTapGesture { p in if let point = preview.imagePoint(p) { camera.tap(point) } }
                .overlay { SelectionOverlay(selector: camera.selector, toView: preview.viewPoint) }
                .ignoresSafeArea()

            if style == .turntable {
                // Guia de enquadramento: o objeto deve ficar dentro do círculo
                Circle()
                    .strokeBorder(.white.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .frame(width: 260, height: 260)
                    .allowsHitTesting(false)
            }

            VStack(spacing: 12) {
                HStack {
                    Button("Cancelar") {
                        camera.stop()
                        onFinish(nil)
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    if camera.depthEnabled {
                        Label("Profundidade", systemImage: "cube.transparent")
                            .font(.caption.bold())
                            .padding(8)
                            .background(.green.opacity(0.8), in: .capsule)
                    }
                    Button("Ajustes da câmera", systemImage: "slider.horizontal.3") { showCamera.toggle() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                }
                if showInstructions {
                    Text(style.instructions)
                        .font(.callout)
                        .padding()
                        .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
                        .onTapGesture { showInstructions = false }
                }
                if style != .trueDepth { SelectionStatus(selector: camera.selector) }
                if let text = camera.isStacking ? "Parado… empilhando o foco." : camera.notice {
                    Text(text).font(.callout.bold()).padding(10).background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
                }
                Spacer()
                if showCamera {
                    CameraTunerPanel(tuner: camera.tuner, lenses: camera.lenses,
                                     lens: .init(get: { camera.lens }, set: camera.select))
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
    var proxy: Proxy?

    /// Converte pontos entre a tela e a imagem do sensor (0 a 1).
    final class Proxy {
        fileprivate weak var layer: AVCaptureVideoPreviewLayer?
        func imagePoint(_ p: CGPoint) -> CGPoint? {
            guard let q = layer?.captureDevicePointConverted(fromLayerPoint: p), (0...1).contains(q.x), (0...1).contains(q.y) else { return nil }
            return q
        }
        func viewPoint(_ p: CGPoint) -> CGPoint? { layer?.layerPointConverted(fromCaptureDevicePoint: p) }
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.backgroundColor = .black
        proxy?.layer = view.previewLayer
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}
}
