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
    @State private var showCamera = false

    var body: some View {
        ZStack {
            GeometryReader { geo in
                MatARView(scanner: scanner)
                    .onTapGesture { p in scanner.tap(CGPoint(x: p.x / geo.size.width, y: p.y / geo.size.height)) }
                    .overlay {
                        SelectionOverlay(selector: scanner.selector) { p in
                            let v = p.applying(scanner.displayTransform)
                            return CGPoint(x: v.x * geo.size.width, y: v.y * geo.size.height)
                        }
                    }
            }
            .ignoresSafeArea()

            VStack(spacing: 12) {
                HStack {
                    Button("Cancelar") {
                        scanner.stop()
                        onFinish(nil)
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Label(scanner.statusText, systemImage: scanner.visibility == .searching ? "viewfinder" : "checkmark.seal.fill")
                        .font(.caption.bold())
                        .padding(8)
                        .background((scanner.visibility == .searching ? Color.orange : scanner.visibility == .seen ? .green : .blue)
                            .opacity(0.85), in: .capsule)
                    Button("Ajustes da câmera", systemImage: "slider.horizontal.3") { showCamera.toggle() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                }

                Text(scanner.guidance(for: style))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(12)
                    .frame(maxWidth: .infinity)
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 12))
                    .animation(.default, value: scanner.guidance(for: style))

                SelectionStatus(selector: scanner.selector)

                Spacer()

                if showCamera {
                    CameraTunerPanel(tuner: scanner.tuner)
                } else { HStack(alignment: .bottom, spacing: 16) {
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
                } }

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
                    .disabled(!scanner.autoCapture && (scanner.visibility == .searching || scanner.isCapturing))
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
        .onAppear { scanner.prepare(folder: library.captureFolder(for: project), mat: mat, style: style) }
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

/// Mostra a "cúpula" de cobertura vista de cima: 4 anéis (alturas) × 24 setores (ângulos).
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
                let outer = rMax * (1 - CGFloat(band) * 0.23)
                let inner = outer - rMax * 0.2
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
                let outer = rMax * (1 - CGFloat(cell.band) * 0.23)
                let r = outer - rMax * 0.1
                let a = Double(current.azimuth) * .pi / 180
                let pt = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                ctx.fill(Path(ellipseIn: CGRect(x: pt.x - 7, y: pt.y - 7, width: 14, height: 14)), with: .color(.yellow))
                ctx.stroke(Path(ellipseIn: CGRect(x: pt.x - 7, y: pt.y - 7, width: 14, height: 14)), with: .color(.black), lineWidth: 1.5)
            }
        }
    }
}

/// Sessão ARKit que acompanha o tapete, calcula a pose da câmera em relação a ele e tira as fotos.
///
/// O tapete xadrez é lido pelo próprio app (`MatTagDetector`), com qualquer parte dele à vista; o redondo,
/// pelo reconhecimento de imagem do ARKit. Nos dois casos `MatPoseTracker` guarda a posição quando o objeto
/// tampa o tapete, e o disparo automático continua.
@Observable
final class MatScanner: NSObject, ARSessionDelegate {
    enum Visibility {
        case searching
        /// O tapete está sendo visto agora.
        case seen
        /// Tampado: vale a última posição, com o ARKit acompanhando o iPhone.
        case remembered
        /// Tampado com o prato girando: não dá para saber o ângulo, e as fotos saem conforme o objeto gira.
        case blind
    }

    private(set) var visibility = Visibility.searching
    private(set) var angles: MatCoverage.Angles?
    private(set) var coverage = MatCoverage()
    private(set) var photoCount = 0
    private(set) var isMovingFast = false
    private(set) var isCapturing = false
    private(set) var errorMessage: String?
    /// Aviso passageiro (foto borrada descartada, empilhamento que não deu certo).
    private(set) var notice: String?
    /// Imagem do sensor (0 a 1) → tela (0 a 1), para o toque e o contorno do objeto.
    private(set) var displayTransform = CGAffineTransform.identity
    var autoCapture = true

    let tuner = CameraTuner()
    let selector = ObjectSelector()

    @ObservationIgnored private weak var arView: ARView?
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var mat = ScanMat()
    @ObservationIgnored private var tracker = MatPoseTracker(isRotating: false)
    @ObservationIgnored private var lastSample: (time: TimeInterval, azimuth: Float, elevation: Float)?
    @ObservationIgnored private var lastCaptureTime: TimeInterval = 0
    @ObservationIgnored private var lastCompletedBands = 0
    @ObservationIgnored private var reading = false
    @ObservationIgnored private var hasSeenMat = false
    @ObservationIgnored private var retries: [MatCoverage.Cell: Int] = [:]
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// Miniaturas para notar o giro do objeto quando o tapete está tampado.
    @ObservationIgnored private var lastThumb: LumaImage?
    @ObservationIgnored private var lastPhotoThumb: LumaImage?
    @ObservationIgnored private var blindCount = 0

    private static let maxRetries = 3
    private static let maxBlindPhotos = 96

    /// Distância aceitável entre a câmera e o centro do tapete (m). Mais perto que o foco mínimo da lente,
    /// o objeto (que fica entre a câmera e o centro) sairia borrado.
    private var distanceRange: ClosedRange<Float> {
        let near = max(Float(mat.width) * 0.8, (tuner.minimumFocusDistance ?? 0) + Float(mat.width) * 0.2)
        return near...max(near * 1.5, Float(mat.width) * 7)
    }

    func prepare(folder: URL, mat: ScanMat, style: MatCaptureView.Style) {
        self.folder = folder
        self.mat = mat
        tracker = MatPoseTracker(isRotating: style == .turntable)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func run(on view: ARView) {
        guard ARWorldTrackingConfiguration.isSupported else {
            errorMessage = "Este aparelho não suporta o rastreamento do tapete."
            return
        }
        arView = view
        let config = ARWorldTrackingConfiguration()
        if mat.design == .ring, let image = mat.makeImage(pixels: 1024) {
            let reference = ARReferenceImage(image, orientation: .up, physicalWidth: CGFloat(mat.width))
            reference.name = "tapete-easy3d"
            config.detectionImages = [reference]
            config.maximumNumberOfTrackedImages = 1 // acompanha o tapete mesmo se ele girar (turntable)
        }
        config.isAutoFocusEnabled = true
        if let format = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            config.videoFormat = format
        }
        view.session.delegate = self
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        // A câmera do ARKit é sempre a principal: aqui não há troca para a macro
        tuner.attach(ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera)
    }

    func stop() {
        noticeTask?.cancel()
        tuner.detach()
        arView?.session.pause()
    }

    // MARK: Rastreamento

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let anchor = frame.anchors.lazy.compactMap { $0 as? ARImageAnchor }.first { $0.isTracked }?.transform
        let camera = frame.camera.transform
        let intrinsics = frame.camera.intrinsics
        let time = frame.timestamp
        let trackingOK: Bool = if case .normal = frame.camera.trackingState { true } else { false }
        let pixels = PixelBox(buffer: frame.capturedImage)
        nonisolated(unsafe) let frame = frame
        MainActor.assumeIsolated {
            if let view = arView, view.bounds.width > 0 {
                let orientation = view.window?.windowScene?.effectiveGeometry.interfaceOrientation ?? .portrait
                let transform = frame.displayTransform(for: orientation, viewportSize: view.bounds.size)
                if transform != displayTransform { displayTransform = transform }
            }
            if let anchor, trackingOK { observe(anchor, at: time) }
            read(pixels, intrinsics: intrinsics, camera: camera, time: time)
            selector.process(pixels, time: time)
            update(camera: camera, time: time, trackingOK: trackingOK)
        }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        MainActor.assumeIsolated { errorMessage = message }
    }

    private func observe(_ matInWorld: simd_float4x4, at time: TimeInterval) {
        hasSeenMat = true
        tracker.observe(matInWorld, at: time)
    }

    private nonisolated struct Reading: Sendable {
        var detection: MatTagDetector.Detection?
        var thumb: LumaImage?
    }

    /// Lê as etiquetas do tapete fora da thread principal, um quadro por vez.
    private func read(_ pixels: PixelBox, intrinsics: simd_float3x3, camera: simd_float4x4, time: TimeInterval) {
        guard !reading else { return }
        reading = true
        let findsTags = mat.design == .checker
        Task {
            let result = await Self.read(pixels, intrinsics: intrinsics, findsTags: findsTags)
            reading = false
            if let d = result.detection {
                mat.size = d.size // o próprio tapete diz qual tamanho foi impresso
                observe(camera * d.cameraInMat.inverse, at: time)
            }
            if let thumb = result.thumb { watchRotation(thumb, time: time) }
        }
    }

    @concurrent
    private nonisolated static func read(_ pixels: PixelBox, intrinsics: simd_float3x3, findsTags: Bool) async -> Reading {
        var out = Reading()
        if findsTags, let image = LumaImage(pixels.buffer, maxSide: 1920) {
            out.detection = MatTagDetector.detect(in: image, intrinsics: intrinsics, imageWidth: CVPixelBufferGetWidth(pixels.buffer))
        }
        out.thumb = LumaImage(pixels.buffer, maxSide: 96)
        return out
    }

    private func update(camera: simd_float4x4, time: TimeInterval, trackingOK: Bool) {
        // Com o ARKit perdido só vale uma leitura do instante; a posição lembrada depende dele
        let pose = trackingOK || tracker.isSeen(at: time) ? tracker.current(at: time) : nil
        guard let pose else {
            let blind = tracker.isRotating && hasSeenMat
            if visibility != (blind ? .blind : .searching) { visibility = blind ? .blind : .searching }
            if angles != nil { angles = nil }
            lastSample = nil
            return
        }
        let state: Visibility = tracker.isSeen(at: time) ? .seen : .remembered
        if visibility != state { visibility = state }
        let a = MatCoverage.angles(cameraInMat: pose.inverse * camera)
        angles = a

        // Velocidade angular relativa (câmera ou tapete girando) para evitar fotos tremidas. No prato giratório
        // o ângulo só muda quando há leitura nova do tapete, então a conta usa a hora da leitura.
        let sampleTime = tracker.isRotating ? tracker.lastSeen : time
        if let last = lastSample {
            if sampleTime > last.time {
                var dAz = abs(a.azimuth - last.azimuth)
                if dAz > 180 { dAz = 360 - dAz }
                isMovingFast = (dAz + abs(a.elevation - last.elevation)) / Float(sampleTime - last.time) > 35
                lastSample = (sampleTime, a.azimuth, a.elevation)
            }
        } else {
            lastSample = (sampleTime, a.azimuth, a.elevation)
        }

        if autoCapture, !isMovingFast, time - lastCaptureTime > 0.35,
           distanceRange.contains(a.distance), let cell = MatCoverage.cell(for: a), !coverage.isFilled(cell) {
            lastCaptureTime = time
            captureNow(force: false)
        }
    }

    /// Prato giratório com o tapete tampado: dispara quando a imagem mudou bastante desde a última foto e o
    /// giro está calmo. Essas fotos vão sem posição; a fotogrametria as encaixa pelas outras.
    private func watchRotation(_ thumb: LumaImage, time: TimeInterval) {
        let step = lastThumb.map { Self.difference($0, thumb) } ?? 0
        lastThumb = thumb
        guard visibility == .blind, autoCapture, !isCapturing, blindCount < Self.maxBlindPhotos, step < 8,
              time - lastCaptureTime > 0.7 else { return }
        if let last = lastPhotoThumb, Self.difference(last, thumb) < 5 { return }
        lastPhotoThumb = thumb
        lastCaptureTime = time
        blindCount += 1
        captureNow(force: true)
    }

    /// Diferença média de brilho no meio da imagem.
    private static func difference(_ a: LumaImage, _ b: LumaImage) -> Double {
        guard a.width == b.width, a.height == b.height else { return 0 }
        var sum = 0, n = 0
        for y in (a.height / 5)..<(a.height * 4 / 5) {
            for x in (a.width / 5)..<(a.width * 4 / 5) {
                sum += abs(Int(a.pixels[y * a.width + x]) - Int(b.pixels[y * a.width + x]))
                n += 1
            }
        }
        return Double(sum) / Double(max(1, n))
    }

    // MARK: Toque

    /// Toque na tela (0 a 1): escolhe o objeto e foca nele.
    func tap(_ point: CGPoint) {
        let p = point.applying(displayTransform.inverted())
        guard (0...1).contains(p.x), (0...1).contains(p.y) else { return }
        selector.tap(p)
        tuner.focus(at: p)
    }

    private func show(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { notice = nil }
        }
    }

    // MARK: Captura

    /// Uma foto em alta resolução com os dados da câmera.
    private nonisolated struct Shot: Sendable {
        var pixels: PixelBox
        var intrinsics: simd_float3x3
        var camera: simd_float4x4
        var resolution: CGSize
        var anchor: simd_float4x4?
        var time: TimeInterval
    }

    private func shoot(_ session: ARSession) async -> Shot? {
        await withCheckedContinuation { continuation in
            session.captureHighResolutionFrame { frame, _ in
                continuation.resume(returning: frame.map { frame in
                    Shot(pixels: PixelBox(buffer: frame.capturedImage), intrinsics: frame.camera.intrinsics,
                         camera: frame.camera.transform, resolution: frame.camera.imageResolution,
                         anchor: frame.anchors.lazy.compactMap { $0 as? ARImageAnchor }.first { $0.isTracked }?.transform,
                         time: frame.timestamp)
                })
            }
        }
    }

    /// Tira uma foto (ou uma série com focos diferentes) e grava junto a pose da câmera em relação ao tapete.
    func captureNow(force: Bool) {
        guard !isCapturing, let session = arView?.session, let folder else { return }
        isCapturing = true
        Task {
            defer { isCapturing = false }
            let positions = tuner.stackPositions()
            var shots: [Shot] = []
            if positions.isEmpty {
                if let shot = await shoot(session) { shots = [shot] }
            } else {
                for position in positions {
                    await tuner.moveLens(to: position)
                    if let shot = await shoot(session) { shots.append(shot) }
                }
                tuner.endStack()
            }
            guard !shots.isEmpty else { return }
            let reference = shots[shots.count / 2]

            // O mesmo ponto de vista em todas? No prato giratório quem denuncia é o alinhamento das imagens.
            let moved = shots.contains { shot in
                simd_length(shot.camera.columns.3.xyz - reference.camera.columns.3.xyz) > 0.01
                    || abs(simd_dot(simd_quatf(shot.camera).vector, simd_quatf(reference.camera).vector)) < 0.9998
            }
            let analysis = await Self.analyze(shots: moved ? [reference] : shots, reference: reference, readsTags: mat.design == .checker)
            if moved || analysis.stackFailed { show("Mexeu durante o empilhamento: ficou só a foto do meio.") }

            var cameraInMat: simd_float4x4?
            if let d = analysis.detection {
                cameraInMat = d.cameraInMat // lida na própria foto: a mais precisa
                mat.size = d.size
            } else if let anchor = reference.anchor {
                cameraInMat = anchor.inverse * reference.camera
            } else if let pose = tracker.current(at: reference.time) {
                cameraInMat = pose.inverse * reference.camera
            }
            let angles = cameraInMat.map(MatCoverage.angles)
            if let angles, !force, !distanceRange.contains(angles.distance) { return }
            guard cameraInMat != nil || hasSeenMat else { return }
            let cell = angles.flatMap(MatCoverage.cell)

            // Borrada: não conta o ângulo, e o automático tenta de novo. Depois de algumas tentativas aceita,
            // para não travar num canto escuro.
            if tuner.rejectsBlurry, analysis.sharpness < Sharpness.minimum {
                let tries = cell.map { retries[$0, default: 0] } ?? 0
                if tries < Self.maxRetries {
                    if let cell { retries[cell] = tries + 1 }
                    show("Foto sem nitidez descartada. \(blurHint(angles))")
                    return
                }
            }

            photoCount += 1
            let url = folder.appendingPathComponent(String(format: "IMG_%04d.HEIC", photoCount))
            let info = cameraInMat.map {
                MatFrameInfo(imageWidth: Int(reference.resolution.width), imageHeight: Int(reference.resolution.height),
                             intrinsics: reference.intrinsics, cameraInMat: $0, mat: mat)
            }
            if let cell { coverage.mark(cell) }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if coverage.completedBands > lastCompletedBands {
                lastCompletedBands = coverage.completedBands
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
            await Self.write(analysis.fused, pixels: reference.pixels, to: url, info: info, selection: selector.selection)
        }
    }

    private func blurHint(_ angles: MatCoverage.Angles?) -> String {
        if let angles, angles.distance < distanceRange.lowerBound * 1.25 { return "Afaste um pouco a câmera." }
        return "Segure firme ou melhore a luz."
    }

    private nonisolated struct Analysis: @unchecked Sendable {
        var sharpness = 1.0
        var detection: MatTagDetector.Detection?
        var fused: CIImage?
        var stackFailed = false
    }

    @concurrent
    private nonisolated static func analyze(shots: [Shot], reference: Shot, readsTags: Bool) async -> Analysis {
        var out = Analysis()
        if shots.count > 1 {
            do { out.fused = try FocusStacker.fuse(shots.map { CIImage(cvPixelBuffer: $0.pixels.buffer) }) } catch { out.stackFailed = true }
        }
        let buffer = reference.pixels.buffer
        if let image = LumaImage(buffer, maxSide: Sharpness.imageSide) { out.sharpness = Sharpness.score(image) }
        if readsTags, let image = LumaImage(buffer) {
            out.detection = MatTagDetector.detect(in: image, intrinsics: reference.intrinsics, imageWidth: CVPixelBufferGetWidth(buffer))
        }
        return out
    }

    /// Codifica em HEIC (orientação nativa do sensor, sem rotação) e grava os dados ao lado.
    @concurrent
    private nonisolated static func write(_ fused: CIImage?, pixels: PixelBox, to url: URL, info: MatFrameInfo?,
                                          selection: ObjectSelection?) async {
        let image = fused ?? CIImage(cvPixelBuffer: pixels.buffer)
        let context = CIContext()
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let data = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: space,
                                                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.9])
        else { return }
        do {
            try data.write(to: url, options: .atomic)
            try info?.save(forImage: url)
            try selection?.save(forImage: url)
        } catch {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: Orientação ao usuário

    var statusText: String {
        switch visibility {
        case .searching: return "Procurando tapete"
        case .seen: return "Tapete detectado"
        case .remembered: return "Tapete tampado: seguindo"
        case .blind: return "Tapete tampado: pelo giro"
        }
    }

    func guidance(for style: MatCaptureView.Style) -> String {
        if let notice { return notice }
        if isCapturing, tuner.stackCount > 1 { return "Parado… empilhando o foco." }
        guard let a = angles else {
            if visibility == .blind { return "O objeto tampa o tapete, mas pode continuar: as fotos saem conforme ele gira. Gire devagar." }
            return hasSeenMat ? "Mostre um pedaço do tapete para a câmera por um instante." : mat.design == .checker
                ? "Aponte a câmera para o tapete, com o objeto no centro."
                : "Aponte a câmera para o tapete inteiro. Coloque o objeto no centro."
        }
        if a.distance < distanceRange.lowerBound { return "Afaste um pouco a câmera: perto demais a lente não foca." }
        if a.distance > distanceRange.upperBound { return "Aproxime a câmera do tapete." }
        guard let cell = MatCoverage.cell(for: a) else {
            return a.elevation < MatCoverage.bands[0].lowerBound ? "Levante um pouco a câmera." : "Abaixe um pouco a câmera."
        }
        if isMovingFast { return style == .turntable ? "Gire mais devagar." : "Mais devagar." }
        if coverage.isComplete, coverage.isBandComplete(cell.band) || cell.band > 0 {
            return coverage.isBandComplete(0) ? "Cobertura completa! Toque em Concluir."
                : "Cobertura completa! Toque em Concluir ou, se quiser mais detalhe nas laterais, faça uma volta rente à mesa."
        }
        if coverage.isBandComplete(cell.band) {
            let next = MatCoverage.requiredBands.first { !coverage.isBandComplete($0) } ?? cell.band
            let name = MatCoverage.bandNames[next]
            return style == .turntable
                ? "Volta completa! Mude o tripé para a altura \(name) e gire de novo."
                : "Volta completa! Agora faça uma volta com a câmera na altura \(name)."
        }
        return style == .turntable
            ? "Gire o tapete devagar, junto com o objeto."
            : "Ande devagar ao redor do objeto."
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
    let mat: ScanMat
    @State private var url: URL?

    var body: some View {
        Group {
            if let url {
                ShareLink(item: url) {
                    Label("Imprimir / compartilhar o tapete (\(mat.size.title))", systemImage: "printer")
                }
            } else {
                ProgressView()
            }
        }
        .task(id: mat) {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("Tapete-Easy3D-\(mat.design == .checker ? "Xadrez" : "Redondo")-\(mat.size.rawValue.uppercased()).pdf")
            let data = mat.makePDF()
            try? data.write(to: file, options: .atomic)
            url = file
        }
    }
}
