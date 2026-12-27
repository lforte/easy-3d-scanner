@preconcurrency import AVFoundation
import CoreImage
import Observation
import UIKit
import CoreMotion

/// Controla a câmera para os modos de fotogrametria "manuais":
/// - órbita sem LiDAR (câmera traseira),
/// - turntable (câmera parada, disparo por intervalo),
/// - TrueDepth (câmera frontal com mapa de profundidade embutido em cada foto HEIC).
///
/// O `PhotogrammetrySession` lê automaticamente a profundidade embutida no HEIC e a usa
/// para melhorar o alinhamento e obter a escala real do objeto.
///
/// A lente é sempre fixa: a troca automática para a macro, que o iPhone faz sozinho de perto, muda o
/// enquadramento no meio da captura e tira a nitidez.
@Observable
final class CameraCaptureController: NSObject {

    nonisolated enum Camera: Sendable { case back, front }

    private(set) var isRunning = false
    private(set) var photoCount = 0
    private(set) var depthEnabled = false
    private(set) var errorMessage: String?
    /// Aviso passageiro (foto borrada descartada, empilhamento que não deu certo).
    private(set) var notice: String?
    private(set) var isStacking = false
    /// Lentes disponíveis neste aparelho para a câmera traseira.
    private(set) var lenses: [CaptureLens] = []
    private(set) var lens = CaptureLens.depth
    var isAutoCapturing = false { didSet { updateTimer() } }
    /// Intervalo entre fotos no modo automático (segundos).
    var interval: Double = 1.0 { didSet { updateTimer() } }

    let tuner = CameraTuner()
    let selector = ObjectSelector()

    @ObservationIgnored nonisolated(unsafe) let session = AVCaptureSession()
    @ObservationIgnored nonisolated(unsafe) private let output = AVCapturePhotoOutput()
    /// Quadros ao vivo, para acompanhar o objeto escolhido.
    @ObservationIgnored nonisolated(unsafe) private let video = AVCaptureVideoDataOutput()
    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "easy3dscanner.camera")
    @ObservationIgnored private let videoQueue = DispatchQueue(label: "easy3dscanner.camera.video")
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var camera = Camera.back
    @ObservationIgnored private var inFlight = 0
    @ObservationIgnored private var rejectedInARow = 0
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// Acelerômetro: a gravidade de cada foto permite deixar o modelo em pé depois.
    @ObservationIgnored private let motion = CMMotionManager()
    /// Quem espera cada foto, pelo número do disparo.
    @ObservationIgnored private var waiting: [Int64: CheckedContinuation<Data?, Never>] = [:]

    /// Configura a câmera e começa a pré-visualização.
    func start(camera: Camera, saveTo folder: URL) {
        self.folder = folder
        self.camera = camera
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        photoCount = PhotogrammetryEngine.imageURLs(in: folder).count
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 1.0 / 30
            motion.startDeviceMotionUpdates()
        }
        if camera == .back {
            lenses = CaptureLens.allCases.filter { Self.device(for: $0) != nil }
            if !lenses.contains(lens) { lens = lenses.first ?? .main }
        }
        // A câmera dupla não aceita ajuste manual: ao mexer em algo, passa para a lente principal
        tuner.onManualChange = { [weak self] in
            guard let self, self.camera == .back, self.lens == .depth,
                  self.tuner.device?.isVirtualDevice == true else { return }
            self.select(.main)
        }

        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                errorMessage = "Permita o acesso à câmera nos Ajustes para escanear."
                return
            }
            await reconfigure()
        }
    }

    func select(_ lens: CaptureLens) {
        guard lens != self.lens, lenses.contains(lens) else { return }
        self.lens = lens
        Task { await reconfigure() }
    }

    private func reconfigure() async {
        tuner.detach()
        let result = await configure(camera: camera, lens: lens)
        depthEnabled = result.depth
        errorMessage = result.error
        isRunning = result.error == nil
        tuner.attach(result.device)
    }

    func stop() {
        isAutoCapturing = false
        noticeTask?.cancel()
        tuner.detach()
        motion.stopDeviceMotionUpdates()
        let s = session
        sessionQueue.async { s.stopRunning() }
        isRunning = false
    }

    // MARK: Lentes

    private nonisolated static func device(for lens: CaptureLens) -> AVCaptureDevice? {
        func find(_ type: AVCaptureDevice.DeviceType) -> AVCaptureDevice? { .default(type, for: .video, position: .back) }
        switch lens {
        // LiDAR primeiro; sem ele, a câmera dupla mede a profundidade pela diferença entre as duas lentes
        case .depth: return find(.builtInLiDARDepthCamera) ?? find(.builtInDualWideCamera) ?? find(.builtInDualCamera)
        case .main: return find(.builtInWideAngleCamera)
        case .crop2x:
            // Só com sensor de 48 MP: o 2× é um recorte do meio, sem perder detalhe
            guard let device = find(.builtInWideAngleCamera),
                  device.formats.contains(where: { $0.supportedMaxPhotoDimensions.contains { $0.width >= 8000 } }) else { return nil }
            return device
        case .macro:
            // A ultra-angular só serve de perto quando tem foco automático
            guard let device = find(.builtInUltraWideCamera), device.isFocusModeSupported(.continuousAutoFocus) else { return nil }
            return device
        }
    }

    /// Configuração da sessão fora da thread principal.
    private nonisolated func configure(camera: Camera, lens: CaptureLens) async -> (device: AVCaptureDevice?, depth: Bool, error: String?) {
        await withCheckedContinuation { cont in
            sessionQueue.async { [session, output, video] in
                session.beginConfiguration()
                session.sessionPreset = .photo

                let device: AVCaptureDevice? = camera == .front
                    ? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
                        ?? .default(.builtInWideAngleCamera, for: .video, position: .front)
                    : Self.device(for: lens) ?? Self.device(for: .main)
                session.inputs.forEach { session.removeInput($0) }
                guard let device, let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                    session.commitConfiguration()
                    cont.resume(returning: (nil, false, "Câmera indisponível neste aparelho."))
                    return
                }
                session.addInput(input)
                if !session.outputs.contains(output), session.canAddOutput(output) { session.addOutput(output) }
                output.maxPhotoQualityPrioritization = .quality
                if camera == .back, !session.outputs.contains(video), session.canAddOutput(video) {
                    video.alwaysDiscardsLateVideoFrames = true
                    video.setSampleBufferDelegate(self, queue: self.videoQueue)
                    session.addOutput(video)
                }

                if (try? device.lockForConfiguration()) != nil {
                    if device.isVirtualDevice, camera == .back {
                        // Zoom em que a lente principal assume, e nenhuma troca por conta da distância ou da luz
                        if let main = device.virtualDeviceSwitchOverVideoZoomFactors.first, device.constituentDevices.first?.deviceType == .builtInUltraWideCamera {
                            device.videoZoomFactor = min(CGFloat(truncating: main), device.activeFormat.videoMaxZoomFactor)
                        }
                        if device.primaryConstituentDeviceSwitchingBehavior != .unsupported {
                            device.setPrimaryConstituentDeviceSwitchingBehavior(.restricted, restrictedSwitchingBehaviorConditions: [])
                        }
                    } else {
                        device.videoZoomFactor = lens == .crop2x && camera == .back ? min(2, device.activeFormat.videoMaxZoomFactor) : 1
                    }
                    device.unlockForConfiguration()
                }
                let wantsDepth = camera == .front || lens == .depth
                let depth = wantsDepth && output.isDepthDataDeliverySupported
                output.isDepthDataDeliveryEnabled = depth
                session.commitConfiguration()
                if !session.isRunning { session.startRunning() }
                cont.resume(returning: (device, depth, nil))
            }
        }
    }

    /// Toque na tela, já convertido para a imagem do sensor (0 a 1): escolhe o objeto e foca nele.
    func tap(_ point: CGPoint) {
        if camera == .back { selector.tap(point) }
        tuner.focus(at: point)
    }

    // MARK: Fotos

    /// Tira uma foto (ou uma série com focos diferentes, que vira uma só).
    func capturePhoto() {
        guard isRunning, !isStacking, inFlight < 3 else { return }
        inFlight += 1
        let gravity = motion.deviceMotion.map { GravityInfo(x: $0.gravity.x, y: $0.gravity.y, z: $0.gravity.z) }
        let selection = selector.selection
        let positions = tuner.stackPositions()
        Task {
            defer { inFlight -= 1 }
            guard !positions.isEmpty else {
                await store([await shoot()], gravity: gravity, selection: selection)
                return
            }
            isStacking = true
            var shots: [Data?] = []
            for position in positions {
                await tuner.moveLens(to: position)
                shots.append(await shoot())
            }
            tuner.endStack()
            isStacking = false
            await store(shots, gravity: gravity, selection: selection)
        }
    }

    /// Dispara e espera o HEIC pronto (com a profundidade embutida quando disponível).
    private func shoot() async -> Data? {
        let settings: AVCapturePhotoSettings
        if output.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            settings = AVCapturePhotoSettings()
        }
        settings.photoQualityPrioritization = .balanced
        if output.isDepthDataDeliveryEnabled {
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = true
            settings.isDepthDataFiltered = true
        }
        return await withCheckedContinuation { continuation in
            waiting[settings.uniqueID] = continuation
            output.capturePhoto(with: settings, delegate: self)
        }
    }

    private func updateTimer() {
        timer?.invalidate()
        timer = nil
        guard isAutoCapturing else { return }
        timer = Timer.scheduledTimer(withTimeInterval: max(0.3, interval), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.capturePhoto() }
        }
    }

    private nonisolated struct Prepared: @unchecked Sendable {
        var reference: Data
        var fused: CIImage?
        var stackFailed = false
        var sharpness = 1.0
    }

    /// Junta a série (se houver) e mede a nitidez.
    @concurrent
    private nonisolated static func prepare(_ shots: [Data]) async -> Prepared {
        var out = Prepared(reference: shots[shots.count / 2])
        if shots.count > 1 {
            // Como o sensor gravou: a orientação vai nos metadados copiados da foto de referência
            let images = shots.compactMap { CIImage(data: $0) }
            do { out.fused = try FocusStacker.fuse(images) } catch { out.stackFailed = true }
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: Sharpness.imageSide]
        if let source = CGImageSourceCreateWithData(out.reference as CFData, nil),
           let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
           let image = LumaImage(small) {
            out.sharpness = Sharpness.score(image)
        }
        return out
    }

    private func store(_ shots: [Data?], gravity: GravityInfo?, selection: ObjectSelection?) async {
        let shots = shots.compactMap { $0 }
        guard !shots.isEmpty, let folder else { return }
        let prepared = await Self.prepare(shots)
        if prepared.stackFailed { show("Mexeu durante o empilhamento: ficou só a foto do meio.") }
        // Depois de algumas recusas seguidas aceita: a cena pode ser escura ou lisa demais para a medida
        if tuner.rejectsBlurry, prepared.sharpness < Sharpness.minimum, rejectedInARow < 4 {
            rejectedInARow += 1
            show("Foto sem nitidez descartada. Segure firme, afaste um pouco ou melhore a luz.")
            return
        }
        rejectedInARow = 0
        photoCount += 1
        let url = folder.appendingPathComponent(String(format: "IMG_%04d.HEIC", photoCount))
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        await Self.write(prepared, to: url, gravity: gravity, selection: selection)
    }

    @concurrent
    private nonisolated static func write(_ photo: Prepared, to url: URL, gravity: GravityInfo?, selection: ObjectSelection?) async {
        do {
            if let fused = photo.fused {
                try FocusStacker.write(fused, copyingFrom: photo.reference, to: url)
            } else {
                try photo.reference.write(to: url)
            }
        } catch {
            try? photo.reference.write(to: url)
        }
        try? gravity?.save(forImage: url)
        try? selection?.save(forImage: url)
    }

    private func show(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { notice = nil }
        }
    }
}

extension CameraCaptureController: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let data = error == nil ? photo.fileDataRepresentation() : nil
        let id = photo.resolvedSettings.uniqueID
        Task { @MainActor in self.waiting.removeValue(forKey: id)?.resume(returning: data) }
    }

    /// Fecha a espera mesmo quando nenhuma foto foi entregue (erro ou interrupção).
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let id = resolvedSettings.uniqueID
        Task { @MainActor in self.waiting.removeValue(forKey: id)?.resume(returning: nil) }
    }
}

extension CameraCaptureController: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pixels = PixelBox(buffer: buffer), time = sampleBuffer.presentationTimeStamp.seconds
        Task { @MainActor in self.selector.process(pixels, time: time) }
    }
}
