import Foundation
import Network
import Observation

/// Um trabalho de reconstrução (recebido do iPhone ou iniciado localmente no Mac).
@Observable
final class StudioJob: Identifiable {
    let id: UUID
    let name: String
    let source: String
    let folder: URL
    var request: ReconstructionRequest
    var expectedImages = 0
    var receivedImages = 0
    var fraction: Double = 0
    var stage = "Aguardando"
    var remaining: TimeInterval?
    var messages: [String] = []
    var outputURL: URL?
    var errorMessage: String?
    var isRunning = false

    var imagesFolder: URL { folder.appendingPathComponent("Images", isDirectory: true) }

    init(id: UUID = UUID(), name: String, source: String, folder: URL, request: ReconstructionRequest) {
        self.id = id
        self.name = name
        self.source = source
        self.folder = folder
        self.request = request
    }
}

/// Servidor Bonjour/TCP que recebe fotos dos iPhones/iPads e devolve os modelos prontos.
@Observable
final class StudioServer {
    private(set) var isListening = false
    private(set) var statusMessage = "Iniciando…"
    private(set) var connectedDevices: [String] = []
    private(set) var jobs: [StudioJob] = []

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var connections: [ObjectIdentifier: LinkConnection] = [:]

    let workRoot: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Easy3DScannerStudio/Jobs", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    func start() {
        guard listener == nil else { return }
        do {
            let listener = try NWListener(using: ScanLink.parameters())
            listener.service = NWListener.Service(name: Host.current().localizedName ?? "Mac", type: ScanLink.serviceType)
            listener.stateUpdateHandler = { state in
                Task { @MainActor in
                    switch state {
                    case .ready:
                        self.isListening = true
                        self.statusMessage = "Pronto. Abra o Easy 3D Scanner no iPhone/iPad e toque em \"Mac\"."
                    case .failed(let e):
                        self.isListening = false
                        self.statusMessage = "Erro na rede: \(e.localizedDescription)"
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { nw in
                Task { @MainActor in self.accept(LinkConnection(nw)) }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            statusMessage = "Não foi possível abrir o servidor: \(error.localizedDescription)"
        }
    }

    // MARK: - Conexões remotas

    private func accept(_ link: LinkConnection) {
        let key = ObjectIdentifier(link)
        connections[key] = link
        Task {
            var deviceName = link.peerDescription
            var currentJob: StudioJob?
            defer {
                connections[key] = nil
                connectedDevices.removeAll { $0 == deviceName }
            }
            do {
                try await link.start()
                while true {
                    let msg = try await link.receive()
                    switch msg.kind {
                    case .hello:
                        let hello = try msg.decode(LinkHello.self)
                        deviceName = hello.deviceName
                        connectedDevices.append(deviceName)
                        try await link.send(LinkMessage(.hello, LinkHello(deviceName: Host.current().localizedName ?? "Mac", canProcess: true)))
                    case .jobStart:
                        let start = try msg.decode(LinkJobStart.self)
                        var request = start.request
                        request.quality = .full // o Mac sempre usa a qualidade máxima
                        let job = makeJob(id: start.jobID, name: start.name, source: deviceName, request: request)
                        job.expectedImages = start.imageCount
                        job.stage = "Recebendo fotos"
                        currentJob = job
                    case .image:
                        guard let job = currentJob else { break }
                        let header = try msg.decode(LinkImageHeader.self)
                        let safeName = URL(fileURLWithPath: header.fileName).lastPathComponent
                        try msg.payload.write(to: job.imagesFolder.appendingPathComponent(safeName))
                        guard !safeName.hasSuffix(".mat.json") else { break } // dados do tapete não contam como foto
                        job.receivedImages += 1
                        job.fraction = Double(job.receivedImages) / Double(max(1, job.expectedImages))
                    case .jobEnd:
                        guard let job = currentJob else { break }
                        await run(job, reportingTo: link)
                        currentJob = nil
                    case .cancel:
                        currentJob = nil
                    default:
                        break
                    }
                }
            } catch {
                link.cancel()
            }
        }
    }

    private func makeJob(id: UUID = UUID(), name: String, source: String, request: ReconstructionRequest) -> StudioJob {
        let folder = workRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        let job = StudioJob(id: id, name: name, source: source, folder: folder, request: request)
        try? FileManager.default.createDirectory(at: job.imagesFolder, withIntermediateDirectories: true)
        jobs.insert(job, at: 0)
        return job
    }

    // MARK: - Processamento

    /// Cria um trabalho local a partir de uma pasta de fotos escolhida no Mac.
    func processLocalFolder(_ folder: URL, mode: ScanMode, quality: ReconstructionQuality, highSensitivity: Bool) {
        let request = ReconstructionRequest(mode: mode, quality: quality, highFeatureSensitivity: highSensitivity)
        let job = makeJob(name: folder.lastPathComponent, source: "Este Mac", request: request)
        let accessing = folder.startAccessingSecurityScopedResource()
        for url in PhotogrammetryEngine.imageURLs(in: folder) {
            try? FileManager.default.copyItem(at: url, to: job.imagesFolder.appendingPathComponent(url.lastPathComponent))
        }
        for url in MatFrameInfo.sidecars(in: folder) {
            try? FileManager.default.copyItem(at: url, to: job.imagesFolder.appendingPathComponent(url.lastPathComponent))
        }
        if accessing { folder.stopAccessingSecurityScopedResource() }
        job.receivedImages = PhotogrammetryEngine.imageURLs(in: job.imagesFolder).count
        Task { await run(job, reportingTo: nil) }
    }

    /// Executa a fotogrametria e, se houver um iPhone esperando, envia progresso e resultado.
    private func run(_ job: StudioJob, reportingTo link: LinkConnection?) async {
        job.isRunning = true
        job.fraction = 0
        job.stage = "Reconstruindo"
        let output = job.folder.appendingPathComponent("\(MeshExporter.sanitized(job.name)).usdz")
        do {
            for try await event in PhotogrammetryEngine.reconstruct(imagesFolder: job.imagesFolder, outputURL: output, request: job.request) {
                switch event {
                case .progress(let f, let s, let r):
                    if f >= 0 { job.fraction = f }
                    if let s { job.stage = s }
                    job.remaining = r
                    try? await link?.send(LinkMessage(.progress, LinkProgress(jobID: job.id, fraction: f, stage: s, remaining: r)))
                case .message(let m):
                    job.messages.append(m)
                    try? await link?.send(LinkMessage(.progress, LinkProgress(jobID: job.id, fraction: -1, message: m)))
                case .completed(let url):
                    job.outputURL = url
                }
            }
            job.stage = "Concluído"
            job.fraction = 1
            if let link, let url = job.outputURL {
                job.stage = "Enviando modelo ao aparelho"
                try await link.send(LinkMessage(.result, LinkResult(jobID: job.id, fileName: url.lastPathComponent,
                                                                           alignment: MatAlignment.load(forModel: url)),
                                                payload: try Data(contentsOf: url)))
                job.stage = "Concluído e enviado"
            }
        } catch {
            job.errorMessage = error.localizedDescription
            job.stage = "Falhou"
            try? await link?.send(LinkMessage(.failure, LinkFailure(jobID: job.id, message: error.localizedDescription)))
        }
        job.isRunning = false
    }
}
