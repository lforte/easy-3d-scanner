@preconcurrency import AVFoundation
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
@Observable
final class CameraCaptureController: NSObject {

    nonisolated enum Camera: Sendable { case back, front }

    private(set) var isRunning = false
    private(set) var photoCount = 0
    private(set) var depthEnabled = false
    private(set) var errorMessage: String?
    var isAutoCapturing = false { didSet { updateTimer() } }
    /// Intervalo entre fotos no modo automático (segundos).
    var interval: Double = 1.0 { didSet { updateTimer() } }

    @ObservationIgnored nonisolated(unsafe) let session = AVCaptureSession()
    @ObservationIgnored nonisolated(unsafe) private let output = AVCapturePhotoOutput()
    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "easy3dscanner.camera")
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var inFlight = 0
    /// Acelerômetro: a gravidade de cada foto permite deixar o modelo em pé depois.
    @ObservationIgnored private let motion = CMMotionManager()
    /// Gravidade no instante de cada disparo, na ordem dos disparos.
    @ObservationIgnored private var pendingGravity: [GravityInfo?] = []

    /// Configura a câmera e começa a pré-visualização.
    func start(camera: Camera, saveTo folder: URL) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        photoCount = PhotogrammetryEngine.imageURLs(in: folder).count
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 1.0 / 30
            motion.startDeviceMotionUpdates()
        }

        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                errorMessage = "Permita o acesso à câmera nos Ajustes para escanear."
                return
            }
            let result = await configure(camera: camera)
            depthEnabled = result.depth
            errorMessage = result.error
            isRunning = result.error == nil
        }
    }

    func stop() {
        isAutoCapturing = false
        motion.stopDeviceMotionUpdates()
        let s = session
        sessionQueue.async { s.stopRunning() }
        isRunning = false
    }

    /// Configuração da sessão fora da thread principal.
    private nonisolated func configure(camera: Camera) async -> (depth: Bool, error: String?) {
        await withCheckedContinuation { cont in
            sessionQueue.async { [session, output] in
                session.beginConfiguration()
                session.sessionPreset = .photo

                // Prioridade de câmeras: as que fornecem profundidade primeiro
                let types: [AVCaptureDevice.DeviceType] = camera == .front
                    ? [.builtInTrueDepthCamera, .builtInWideAngleCamera]
                    : [.builtInLiDARDepthCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
                let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video,
                                                                  position: camera == .front ? .front : .back)
                guard let device = types.lazy.compactMap({ t in discovery.devices.first { $0.deviceType == t } }).first,
                      let input = try? AVCaptureDeviceInput(device: device),
                      session.canAddInput(input), session.canAddOutput(output) else {
                    session.commitConfiguration()
                    cont.resume(returning: (false, "Câmera indisponível neste aparelho."))
                    return
                }
                session.inputs.forEach { session.removeInput($0) }
                session.addInput(input)
                if !session.outputs.contains(output) { session.addOutput(output) }
                output.maxPhotoQualityPrioritization = .quality
                let depth = output.isDepthDataDeliverySupported
                output.isDepthDataDeliveryEnabled = depth

                // Foco/exposição contínuos ajudam com objetos girando
                if (try? device.lockForConfiguration()) != nil {
                    if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                    if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                    device.unlockForConfiguration()
                }
                session.commitConfiguration()
                session.startRunning()
                cont.resume(returning: (depth, nil))
            }
        }
    }

    /// Tira uma foto (HEIC com profundidade embutida quando disponível).
    func capturePhoto() {
        guard isRunning, inFlight < 3 else { return }
        inFlight += 1
        pendingGravity.append(motion.deviceMotion.map { GravityInfo(x: $0.gravity.x, y: $0.gravity.y, z: $0.gravity.z) })
        let settings: AVCapturePhotoSettings
        if output.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            settings = AVCapturePhotoSettings()
        }
        settings.photoQualityPrioritization = .balanced
        if depthEnabled {
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = true
            settings.isDepthDataFiltered = true
        }
        output.capturePhoto(with: settings, delegate: self)
    }

    private func updateTimer() {
        timer?.invalidate()
        timer = nil
        guard isAutoCapturing else { return }
        timer = Timer.scheduledTimer(withTimeInterval: max(0.3, interval), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.capturePhoto() }
        }
    }

    private func store(_ data: Data?) {
        inFlight = max(0, inFlight - 1)
        let gravity = pendingGravity.isEmpty ? nil : pendingGravity.removeFirst()
        guard let data, let folder else { return }
        photoCount += 1
        let url = folder.appendingPathComponent(String(format: "IMG_%04d.HEIC", photoCount))
        Task.detached(priority: .utility) {
            try? data.write(to: url)
            try? gravity?.save(forImage: url)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

extension CameraCaptureController: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let data = error == nil ? photo.fileDataRepresentation() : nil
        Task { @MainActor in self.store(data) }
    }
}
