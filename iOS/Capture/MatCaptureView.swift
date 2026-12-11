import SwiftUI
import RealityKit
import ARKit
import CoreImage

/// Captura com o Tapete Easy3D: o ARKit acompanha o tapete, o app mostra quais ângulos já foram
/// fotografados e dispara as fotos sozinho a cada ângulo novo. Funciona tanto andando ao redor do
/// objeto (órbita) quanto com o iPhone parado e o objeto girando junto com o tapete (turntable).
struct MatCaptureView: View {
    enum Style { case orbit, turntable }

    @Environment(ScanLibrary.self) private var library
    let project: ScanProject
    let style: Style
    let mat: ScanMat
    let onFinish: (ScanProject?) -> Void

    @State private var scanner = MatScanner()

    var body: some View {
        ZStack {
            MatARView(scanner: scanner).ignoresSafeArea()

            VStack(spacing: 12) {
                HStack {
                    Button("Cancelar") {
                        scanner.stop()
                        onFinish(nil)
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Label(scanner.isTracking ? "Tapete detectado" : "Procurando tapete",
                          systemImage: scanner.isTracking ? "checkmark.seal.fill" : "viewfinder")
                        .font(.caption.bold())
                        .padding(8)
                        .background((scanner.isTracking ? Color.green : Color.orange).opacity(0.85), in: .capsule)
                }

                Text(scanner.guidance(for: style))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(12)
                    .frame(maxWidth: .infinity)
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
                    .animation(.default, value: scanner.guidance(for: style))

                Spacer()

                HStack(alignment: .bottom, spacing: 16) {
                    CoverageRadar(coverage: scanner.coverage, current: scanner.angles)
                        .frame(width: 150, height: 150)
                        .padding(8)
                        .background(.ultraThinMaterial, in: .rect(cornerRadius: 16))
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(scanner.photoCount) fotos").font(.title3.bold().monospacedDigit())
                        ForEach(MatCoverage.bands.indices, id: \.self) { band in
                            let count = scanner.coverage.filledCount(band: band)
                            Label("Altura \(MatCoverage.bandNames[band]): \(count)/\(MatCoverage.sectors)",
                                  systemImage: scanner.coverage.isBandComplete(band) ? "checkmark.circle.fill" : "circle.dashed")
                                .font(.caption.monospacedDigit())
                        }
                    }
                    .padding(10)
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
                }

                HStack(spacing: 24) {
                    Button {
                        scanner.autoCapture.toggle()
                    } label: {
                        Label(scanner.autoCapture ? "Pausar" : "Automático",
                              systemImage: scanner.autoCapture ? "pause.circle" : "wand.and.stars")
                    }
                    .buttonStyle(.bordered)

                    // No automático, o botão central pausa; parado, tira uma foto
                    Button {
                        if scanner.autoCapture { scanner.autoCapture = false } else { scanner.captureNow(force: true) }
                    } label: {
                        Image(systemName: scanner.autoCapture ? "pause.circle.fill" : "circle.inset.filled")
                            .font(.system(size: 64))
                            .foregroundStyle(scanner.autoCapture ? .red : .white)
                    }
                    .disabled(!scanner.isTracking && !scanner.autoCapture)
                    .accessibilityLabel(scanner.autoCapture ? "Pausar" : "Tirar foto")

                    // Cor própria: a tela usa branco como cor de destaque e o texto sumia
                    Button("Concluir") { finish() }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .disabled(scanner.photoCount < 20)
                }
            }
            .padding()
        }
        .tint(.white)
        .onAppear { scanner.prepare(folder: library.captureFolder(for: project), mat: mat) }
        .onDisappear { scanner.stop() }
        .alert("Tapete", isPresented: .constant(scanner.errorMessage != nil)) {
            Button("OK") { onFinish(nil) }
        } message: { Text(scanner.errorMessage ?? "") }
    }

    private func finish() {
        scanner.stop()
        var p = project
        p.imageCount = scanner.photoCount
        library.save(p)
        onFinish(p)
    }
}

/// Mostra a "cúpula" de cobertura vista de cima: 3 anéis (alturas) × 24 setores (ângulos).
struct CoverageRadar: View {
    let coverage: MatCoverage
    let current: MatCoverage.Angles?

    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let rMax = min(size.width, size.height) / 2
            let n = MatCoverage.sectors
            // Anel externo = câmera baixa; interno = câmera alta (como olhar a cúpula de cima)
            for band in MatCoverage.bands.indices {
                let outer = rMax * (1 - CGFloat(band) * 0.3)
                let inner = outer - rMax * 0.26
                for s in 0..<n {
                    let a0 = Angle.degrees(Double(s) * 360 / Double(n) + 1)
                    let a1 = Angle.degrees(Double(s + 1) * 360 / Double(n) - 1)
                    var p = Path()
                    p.addArc(center: c, radius: outer, startAngle: a0, endAngle: a1, clockwise: false)
                    p.addArc(center: c, radius: inner, startAngle: a1, endAngle: a0, clockwise: true)
                    p.closeSubpath()
                    let filled = coverage.isFilled(.init(band: band, sector: s))
                    ctx.fill(p, with: .color(filled ? .green : .white.opacity(0.25)))
                }
            }
            // Posição atual da câmera
            if let current, let cell = MatCoverage.cell(for: current) {
                let outer = rMax * (1 - CGFloat(cell.band) * 0.3)
                let r = outer - rMax * 0.13
                let a = Double(current.azimuth) * .pi / 180
                let pt = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                ctx.fill(Path(ellipseIn: CGRect(x: pt.x - 7, y: pt.y - 7, width: 14, height: 14)), with: .color(.yellow))
                ctx.stroke(Path(ellipseIn: CGRect(x: pt.x - 7, y: pt.y - 7, width: 14, height: 14)), with: .color(.black), lineWidth: 1.5)
            }
        }
    }
}

/// Sessão ARKit que rastreia o tapete, calcula a pose da câmera em relação a ele e tira as fotos.
@Observable
final class MatScanner: NSObject, ARSessionDelegate {
    private(set) var isTracking = false
    private(set) var angles: MatCoverage.Angles?
    private(set) var coverage = MatCoverage()
    private(set) var photoCount = 0
    private(set) var isMovingFast = false
    private(set) var errorMessage: String?
    var autoCapture = true

    @ObservationIgnored private weak var arView: ARView?
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var mat = ScanMat()
    @ObservationIgnored private var matTransform: simd_float4x4?
    @ObservationIgnored private var lastSample: (time: TimeInterval, azimuth: Float, elevation: Float)?
    @ObservationIgnored private var lastCaptureTime: TimeInterval = 0
    @ObservationIgnored private var capturing = false
    @ObservationIgnored private var lastCompletedBands = 0

    /// Distância aceitável entre a câmera e o centro do tapete (m).
    private var distanceRange: ClosedRange<Float> { Float(mat.width) * 0.8 ... Float(mat.width) * 7 }

    func prepare(folder: URL, mat: ScanMat) {
        self.folder = folder
        self.mat = mat
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func run(on view: ARView) {
        guard ARWorldTrackingConfiguration.isSupported, let image = mat.makeImage(pixels: 1024) else {
            errorMessage = "Este aparelho não suporta o rastreamento do tapete."
            return
        }
        arView = view
        let reference = ARReferenceImage(image, orientation: .up, physicalWidth: CGFloat(mat.width))
        reference.name = "tapete-easy3d"
        let config = ARWorldTrackingConfiguration()
        config.detectionImages = [reference]
        config.maximumNumberOfTrackedImages = 1 // acompanha o tapete mesmo se ele girar (turntable)
        config.isAutoFocusEnabled = true
        if let format = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            config.videoFormat = format
        }
        view.session.delegate = self
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    func stop() {
        arView?.session.pause()
    }

    // MARK: Rastreamento

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let anchor = frame.anchors.compactMap { $0 as? ARImageAnchor }.first { $0.isTracked }
        let matTransform = anchor?.transform
        let camera = frame.camera.transform
        let time = frame.timestamp
        let trackingOK: Bool = if case .normal = frame.camera.trackingState { true } else { false }
        MainActor.assumeIsolated {
            update(matTransform: trackingOK ? matTransform : nil, camera: camera, time: time)
        }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        MainActor.assumeIsolated { errorMessage = message }
    }

    private func update(matTransform: simd_float4x4?, camera: simd_float4x4, time: TimeInterval) {
        self.matTransform = matTransform
        guard let matTransform else {
            isTracking = false
            angles = nil
            lastSample = nil
            return
        }
        isTracking = true
        let a = MatCoverage.angles(cameraInMat: matTransform.inverse * camera)
        angles = a

        // Velocidade angular relativa (câmera ou tapete girando) para evitar fotos tremidas
        if let last = lastSample, time > last.time {
            var dAz = abs(a.azimuth - last.azimuth)
            if dAz > 180 { dAz = 360 - dAz }
            let speed = (dAz + abs(a.elevation - last.elevation)) / Float(time - last.time)
            isMovingFast = speed > 35
        }
        lastSample = (time, a.azimuth, a.elevation)

        if autoCapture, !isMovingFast, time - lastCaptureTime > 0.35,
           distanceRange.contains(a.distance), let cell = MatCoverage.cell(for: a), !coverage.isFilled(cell) {
            lastCaptureTime = time
            captureNow(force: false)
        }
    }

    // MARK: Captura

    /// Tira uma foto em alta resolução e grava junto a pose da câmera em relação ao tapete.
    func captureNow(force: Bool) {
        guard !capturing, let session = arView?.session, let folder else { return }
        capturing = true
        session.captureHighResolutionFrame { [weak self] frame, error in
            let camera = frame?.camera
            let buffer = frame?.capturedImage
            // Usa a pose do tapete do próprio quadro, se vier; senão a última conhecida
            let anchorTransform = frame?.anchors.compactMap { $0 as? ARImageAnchor }.first { $0.isTracked }?.transform
            let pixels = buffer.map(PixelBox.init)
            let intrinsics = camera?.intrinsics
            let cameraTransform = camera?.transform
            let resolution = camera?.imageResolution
            Task { @MainActor in
                guard let self else { return }
                defer { self.capturing = false }
                guard error == nil, let pixels, let intrinsics, let cameraTransform, let resolution,
                      let matTransform = anchorTransform ?? self.matTransform else { return }
                let cameraInMat = matTransform.inverse * cameraTransform
                let angles = MatCoverage.angles(cameraInMat: cameraInMat)
                guard self.distanceRange.contains(angles.distance) || force else { return }

                self.photoCount += 1
                let url = folder.appendingPathComponent(String(format: "IMG_%04d.HEIC", self.photoCount))
                let info = MatFrameInfo(imageWidth: Int(resolution.width), imageHeight: Int(resolution.height),
                                        intrinsics: intrinsics, cameraInMat: cameraInMat, mat: self.mat)
                if let cell = MatCoverage.cell(for: angles) { self.coverage.mark(cell) }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                if self.coverage.completedBands > self.lastCompletedBands {
                    self.lastCompletedBands = self.coverage.completedBands
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
                await Self.write(pixels: pixels, to: url, info: info)
            }
        }
    }

    /// Codifica em HEIC (orientação nativa do sensor, sem rotação) e grava o arquivo .mat.json ao lado.
    @concurrent
    private nonisolated static func write(pixels: PixelBox, to url: URL, info: MatFrameInfo) async {
        let image = CIImage(cvPixelBuffer: pixels.buffer)
        let context = CIContext()
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let data = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: space,
                                                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.9])
        else { return }
        do {
            try data.write(to: url, options: .atomic)
            try info.save(forImage: url)
        } catch {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Orientação ao usuário

    func guidance(for style: MatCaptureView.Style) -> String {
        guard isTracking, let a = angles else {
            return "Aponte a câmera para o tapete inteiro. Coloque o objeto no centro."
        }
        if a.distance < distanceRange.lowerBound { return "Afaste um pouco a câmera." }
        if a.distance > distanceRange.upperBound { return "Aproxime a câmera do tapete." }
        guard let cell = MatCoverage.cell(for: a) else {
            return a.elevation < MatCoverage.bands[0].lowerBound ? "Levante um pouco a câmera." : "Abaixe um pouco a câmera."
        }
        if isMovingFast { return style == .turntable ? "Gire mais devagar." : "Mais devagar." }
        if coverage.completedBands == MatCoverage.bands.count { return "Cobertura completa! Toque em Concluir." }
        if coverage.isBandComplete(cell.band) {
            let next = MatCoverage.bands.indices.first { !coverage.isBandComplete($0) } ?? cell.band
            let name = MatCoverage.bandNames[next]
            return style == .turntable
                ? "Volta completa! Mude o tripé para a altura \(name) e gire de novo."
                : "Volta completa! Agora faça uma volta com a câmera na altura \(name)."
        }
        return style == .turntable
            ? "Gire o tapete devagar, junto com o objeto."
            : "Ande devagar ao redor do objeto, mantendo o tapete à vista."
    }
}

/// Leva o buffer da foto para a tarefa de gravação. O ARKit não reutiliza o buffer de um quadro
/// de alta resolução depois de entregue, e ninguém mais o modifica, então a passagem é segura.
nonisolated struct PixelBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

/// Visualização AR da câmera traseira usada pela captura com tapete.
struct MatARView: UIViewRepresentable {
    let scanner: MatScanner

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.renderOptions.insert(.disableMotionBlur)
        scanner.run(on: view)
        return view
    }

    func updateUIView(_ uiView: ARView, context: Context) {}
}

/// Botão que gera o PDF do tapete e abre a folha de compartilhamento (imprimir, AirDrop, Arquivos…).
struct MatPrintLink: View {
    let size: ScanMat.Size
    @State private var url: URL?

    var body: some View {
        Group {
            if let url {
                ShareLink(item: url) {
                    Label("Imprimir / compartilhar o tapete (\(size.title))", systemImage: "printer")
                }
            } else {
                ProgressView()
            }
        }
        .task(id: size) {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("Tapete-Easy3D-\(size.rawValue.uppercased()).pdf")
            let data = ScanMat(size: size).makePDF()
            try? data.write(to: file, options: .atomic)
            url = file
        }
    }
}
