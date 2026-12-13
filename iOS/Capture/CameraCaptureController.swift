@preconcurrency import AVFoundation
import Observation
import UIKit
import CoreMotion
import ImageIO
import os

/// Controla a câmera para os modos de fotogrametria "manuais":
/// - órbita sem LiDAR (câmera traseira),
/// - turntable (câmera parada, disparo por intervalo),
/// - TrueDepth (câmera frontal com mapa de profundidade embutido em cada foto HEIC).
///
/// O `PhotogrammetrySession` lê automaticamente a profundidade embutida no HEIC e a usa
/// para melhorar o alinhamento e obter a escala real do objeto.
///
/// No TrueDepth, o "Filtro de Profundidade" (`DepthFilterProcessor`) isola o objeto pela distância:
/// mostra a sobreposição na prévia e grava a máscara de cada foto (`IMG_0001.depthmask`), que o Mac usa.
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

    /// Filtro de profundidade (só com a câmera TrueDepth).
    @ObservationIgnored let depthFilter = DepthFilterProcessor()
    @ObservationIgnored nonisolated(unsafe) private let depthOutput = AVCaptureDepthDataOutput()
    /// Vídeo ao vivo, sincronizado com a profundidade (a prévia do filtro desenha os dois juntos).
    @ObservationIgnored nonisolated(unsafe) private let videoOutput = AVCaptureVideoDataOutput()
    /// A prévia ao vivo da profundidade está funcionando (o filtro pode ser usado).
    private(set) var depthFilterAvailable = false
    /// Ajustes do filtro (a tela altera; o processador e as fotos usam).
    var depthFilterSettings = DepthFilterSettings() { didSet { depthFilter.settings = depthFilterSettings } }
    /// Faixa atual do filtro, para mostrar na tela.
    private(set) var depthRange: DepthRange?
    /// O modo "Só cabeça" está achando um rosto na prévia.
    private(set) var faceFound = false
    /// Ajustes do filtro no instante de cada disparo (`nil` = foto sem máscara).
    /// Rosto da última foto em que o Vision o achou (para fotos de perfil, em que ele não acha).
    @ObservationIgnored nonisolated private let lastPhotoHead = OSAllocatedUnfairLock<HeadRegion?>(initialState: nil)
    @ObservationIgnored private var pendingFilter: [(settings: DepthFilterSettings, range: DepthRange?)?] = []

    /// Configura a câmera e começa a pré-visualização.
    func start(camera: Camera, saveTo folder: URL) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        photoCount = PhotogrammetryEngine.imageURLs(in: folder).count
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 1.0 / 30
            motion.startDeviceMotionUpdates()
        }

        depthFilter.settings = depthFilterSettings
        lastPhotoHead.withLock { $0 = nil } // rosto de outra captura não vale
        depthFilter.setMirrored(camera == .front)
        depthFilter.onRangeChange = { [weak self] range in self?.depthRange = range }
        depthFilter.onFaceChange = { [weak self] found in self?.faceFound = found }

        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                errorMessage = "Permita o acesso à câmera nos Ajustes para escanear."
                return
            }
            let result = await configure(camera: camera)
            depthEnabled = result.depth
            depthFilterAvailable = result.liveDepth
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
    private nonisolated func configure(camera: Camera) async -> (depth: Bool, liveDepth: Bool, error: String?) {
        await withCheckedContinuation { cont in
            sessionQueue.async { [session, output, depthOutput, videoOutput, depthFilter] in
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
                    cont.resume(returning: (false, false, "Câmera indisponível neste aparelho."))
                    return
                }
                session.inputs.forEach { session.removeInput($0) }
                session.addInput(input)
                if !session.outputs.contains(output) { session.addOutput(output) }
                output.maxPhotoQualityPrioritization = .quality
                let depth = output.isDepthDataDeliverySupported
                output.isDepthDataDeliveryEnabled = depth

                // Profundidade ao vivo para o filtro (prévia colorida), só na câmera TrueDepth.
                // Vídeo e profundidade vão juntos para o sincronizador, que desenha os dois no mesmo quadro.
                var liveDepth = false
                if device.deviceType == .builtInTrueDepthCamera, depth {
                    for out in [videoOutput as AVCaptureOutput, depthOutput] where !session.outputs.contains(out) {
                        if session.canAddOutput(out) { session.addOutput(out) }
                    }
                    if session.outputs.contains(depthOutput), session.outputs.contains(videoOutput) {
                        // Sem o filtro temporal da Apple: ele suaviza entre quadros e faz a máscara "arrastar"
                        depthOutput.isFilteringEnabled = false
                        depthOutput.alwaysDiscardsLateDepthData = true
                        videoOutput.alwaysDiscardsLateVideoFrames = true
                        // Sempre na orientação do sensor; o processador gira e espelha como a prévia
                        for connection in [depthOutput.connection(with: .depthData), videoOutput.connection(with: .video)] {
                            guard let connection else { continue }
                            if connection.isVideoMirroringSupported {
                                connection.automaticallyAdjustsVideoMirroring = false
                                connection.isVideoMirrored = false
                            }
                            connection.isEnabled = true
                        }
                        depthFilter.attach(video: videoOutput, depth: depthOutput)
                        liveDepth = true
                    }
                }

                // Foco/exposição contínuos ajudam com objetos girando
                if (try? device.lockForConfiguration()) != nil {
                    if liveDepth {
                        // Formato de profundidade em metros (Float16/32), o maior disponível
                        let formats = device.activeFormat.supportedDepthDataFormats.filter {
                            let t = CMFormatDescriptionGetMediaSubType($0.formatDescription)
                            return t == kCVPixelFormatType_DepthFloat16 || t == kCVPixelFormatType_DepthFloat32
                        }
                        if let best = formats.max(by: {
                            CMVideoFormatDescriptionGetDimensions($0.formatDescription).width
                                < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width
                        }) {
                            device.activeDepthDataFormat = best
                        }
                    }
                    if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                    if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                    device.unlockForConfiguration()
                }
                session.commitConfiguration()
                session.startRunning()
                cont.resume(returning: (depth, liveDepth, nil))
            }
        }
    }

    /// Tira uma foto (HEIC com profundidade embutida quando disponível).
    func capturePhoto() {
        guard isRunning, inFlight < 3 else { return }
        inFlight += 1
        pendingGravity.append(motion.deviceMotion.map { GravityInfo(x: $0.gravity.x, y: $0.gravity.y, z: $0.gravity.z) })
        let filterOn = depthEnabled && depthFilterAvailable && depthFilterSettings.enabled
        pendingFilter.append(filterOn ? (depthFilterSettings, depthFilter.currentRange) : nil)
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
        let filter = pendingFilter.isEmpty ? nil : pendingFilter.removeFirst()
        guard let data, let folder else { return }
        photoCount += 1
        let url = folder.appendingPathComponent(String(format: "IMG_%04d.HEIC", photoCount))
        let lastPhotoHead = lastPhotoHead
        Task.detached(priority: .utility) {
            try? data.write(to: url)
            try? gravity?.save(forImage: url)
            if let filter, let source = CGImageSourceCreateWithData(data as CFData, nil) {
                let head = filter.settings.headOnly ? DepthMask.detectHead(in: source) : nil
                let previous = lastPhotoHead.withLock { current -> HeadRegion? in
                    defer { if let head { current = head } }
                    return current
                }
                if let mask = DepthMask.photoMaskPNG(source: source, settings: filter.settings, fallback: filter.range,
                                                     head: .some(head), fallbackHead: previous) {
                    try? mask.write(to: DepthMask.sidecarURL(forImage: url), options: .atomic)
                }
            }
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

extension CameraCaptureController: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        // A máscara é gerada da foto gravada (profundidade embutida + rosto), igual ao que o Mac recebe
        let data = error == nil ? photo.fileDataRepresentation() : nil
        Task { @MainActor in self.store(data) }
    }
}
