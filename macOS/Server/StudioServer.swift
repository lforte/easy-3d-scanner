import Foundation
import Network
import Observation

/// Dados de um trabalho gravados em disco (`job.json` na pasta do trabalho), para a lista
/// sobreviver ao fechamento do app e para retomar envios interrompidos.
nonisolated struct JobRecord: Codable, Sendable {
    var id: UUID
    var name: String
    var source: String
    var request: ReconstructionRequest
    var createdAt: Date
    var expectedImages: Int
    /// Nome do arquivo do modelo (dentro da pasta do trabalho), quando pronto.
    var outputFile: String?
    var errorMessage: String?
    /// Fotos apagadas para liberar espaço (o modelo continua).
    var imagesDeleted = false
    /// Removido da lista, mas com os arquivos mantidos no disco.
    var hidden = false
    /// Quando o nome mudou pela última vez (na sincronização, o mais recente vence).
    var nameModifiedAt: Date?
    /// O `id` é o mesmo do projeto no iPhone (trabalhos antigos, de antes do código único, não são).
    var linkedToDevice: Bool?
}

/// Um trabalho de reconstrução (recebido do iPhone ou iniciado localmente no Mac).
/// O `id` é o mesmo do projeto no iPhone: é o código que liga os dois lados.
@Observable
final class StudioJob: Identifiable {
    let id: UUID
    let folder: URL
    var name: String
    var source: String
    var request: ReconstructionRequest
    var createdAt: Date
    var nameModifiedAt: Date?
    var linkedToDevice = false
    var expectedImages = 0
    var receivedImages = 0
    /// Barra, etapa e tempo restante do processamento.
    var progress = ProgressTracker()
    var stage = "Aguardando"
    /// Fotos chegando do iPhone agora.
    var isReceiving = false
    var messages: [String] = []
    var outputURL: URL?
    var errorMessage: String?
    var isRunning = false
    var imagesDeleted = false
    @ObservationIgnored var hidden = false

    var imagesFolder: URL { folder.appendingPathComponent("Images", isDirectory: true) }
    /// Intermediários da fotogrametria deste trabalho (apagados ao fim do processamento).
    var photogrammetryWorkFolder: URL { folder.appendingPathComponent("Fotogrametria-temp", isDirectory: true) }
    private var recordURL: URL { folder.appendingPathComponent("job.json") }
    var canReprocess: Bool { !isRunning && !imagesDeleted && receivedImages >= 3 }

    init(id: UUID, name: String, source: String, folder: URL, request: ReconstructionRequest, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.source = source
        self.folder = folder
        self.request = request
        self.createdAt = createdAt
    }

    /// Recarrega um trabalho do disco. Pastas antigas (sem `job.json`) também são aceitas.
    convenience init?(folder: URL) {
        let fm = FileManager.default
        guard let id = UUID(uuidString: folder.lastPathComponent), fm.fileExists(atPath: folder.path) else { return nil }
        let record = (try? Data(contentsOf: folder.appendingPathComponent("job.json")))
            .flatMap { try? JSONDecoder().decode(JobRecord.self, from: $0) }
        let created = record?.createdAt
            ?? ((try? fm.attributesOfItem(atPath: folder.path))?[.creationDate] as? Date) ?? Date()
        let fallbackName = "Trabalho " + created.formatted(.dateTime.day(.twoDigits).month(.twoDigits).hour().minute())
        self.init(id: id, name: record?.name ?? fallbackName, source: record?.source ?? "—", folder: folder,
                  request: record?.request ?? ReconstructionRequest(mode: .photogrammetry, quality: .full), createdAt: created)
        expectedImages = record?.expectedImages ?? 0
        errorMessage = record?.errorMessage
        imagesDeleted = record?.imagesDeleted ?? false
        hidden = record?.hidden ?? false
        nameModifiedAt = record?.nameModifiedAt
        linkedToDevice = record?.linkedToDevice ?? false
        let usdz = record?.outputFile.map { folder.appendingPathComponent($0) }
            ?? ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).first { $0.pathExtension == "usdz" }
        if let usdz, fm.fileExists(atPath: usdz.path) { outputURL = usdz }
        countImages()
        stage = outputURL != nil ? "Concluído" : (errorMessage != nil ? "Falhou" : "Interrompido")
        if outputURL == nil && errorMessage == nil && receivedImages > 0 {
            errorMessage = "O envio ou o processamento foi interrompido. Reenvie pelo iPhone ou toque em Reprocessar."
        }
    }

    func countImages() {
        receivedImages = PhotogrammetryEngine.imageURLs(in: imagesFolder).count
    }

    func save() {
        let record = JobRecord(id: id, name: name, source: source, request: request, createdAt: createdAt,
                               expectedImages: expectedImages, outputFile: outputURL?.lastPathComponent,
                               errorMessage: errorMessage, imagesDeleted: imagesDeleted, hidden: hidden,
                               nameModifiedAt: nameModifiedAt, linkedToDevice: linkedToDevice)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(record).write(to: recordURL, options: .atomic)
    }

    /// Espaço ocupado pelas fotos e arquivos intermediários (bytes).
    func imagesSize() -> Int64 {
        let items = (try? FileManager.default.contentsOfDirectory(at: imagesFolder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return items.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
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

    init() {
        // Ao abrir, nada está sendo processado: limpa temporários que sobraram
        // (versões antigas no tmp do sistema, ou um processamento interrompido).
        PhotogrammetryEngine.removeLegacyTemporaries()
        loadJobs()
    }

    /// Lê os trabalhos salvos em disco (mais recentes primeiro).
    private func loadJobs() {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: workRoot, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("Fotogrametria-temp", isDirectory: true))
        }
        jobs = dirs.compactMap { StudioJob(folder: $0) }
            .filter { !$0.hidden }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func start() {
        guard listener == nil else { return }
        refreshNetwork()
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

    /// Faixa do Wi‑Fi do Mac, para a tela e para o iPhone.
    private(set) var wifiGHz: Double?

    func refreshNetwork() { wifiGHz = WiFiStatus.bandGHz() }

    private func networkInfo(for link: LinkConnection) -> LinkNetworkInfo {
        refreshNetwork()
        return LinkNetworkInfo(wifiGHz: wifiGHz, usesCable: link.usesCable)
    }

    // MARK: - Conexões remotas

    private func accept(_ link: LinkConnection) {
        let key = ObjectIdentifier(link)
        connections[key] = link
        Task {
            var deviceName = link.peerDescription
            var peerVersion = 1
            var currentJob: StudioJob?
            /// Se algum arquivo novo chegou neste envio (senão, um modelo pronto pode ser reaproveitado).
            var receivedNewFiles = false
            var requestChanged = false
            defer {
                connections[key] = nil
                connectedDevices.removeAll { $0 == deviceName }
                currentJob?.isReceiving = false
                if let job = currentJob, !job.isRunning {
                    job.stage = "Interrompido"
                    job.errorMessage = "A conexão caiu durante o envio. Envie de novo pelo iPhone: só as fotos que faltam serão enviadas."
                    job.save()
                }
            }
            do {
                try await link.start()
                while true {
                    let msg = try await link.receive()
                    switch msg.kind {
                    case .hello:
                        let hello = try msg.decode(LinkHello.self)
                        deviceName = hello.deviceName
                        peerVersion = hello.protocolVersion
                        connectedDevices.append(deviceName)
                        try await link.send(LinkMessage(.hello, LinkHello(deviceName: Host.current().localizedName ?? "Mac", canProcess: true,
                                                                                  network: networkInfo(for: link))))

                    case .jobStart:
                        let start = try msg.decode(LinkJobStart.self)
                        var request = start.request
                        request.quality = .full // o Mac sempre usa a qualidade máxima
                        let job: StudioJob
                        if let existing = jobs.first(where: { $0.id == start.jobID }) ?? reviveHidden(id: start.jobID) {
                            // Mesmo projeto do iPhone: retoma em vez de criar outro trabalho
                            job = existing
                            requestChanged = job.request != request
                            // Com a versão 3, os nomes vêm pela sincronização (pode haver um nome mais novo no Mac)
                            if peerVersion < 3 { job.name = start.name }
                            job.request = request
                            job.stage = "Retomando: recebendo fotos que faltam"
                        } else {
                            job = makeJob(id: start.jobID, name: start.name, source: deviceName, request: request,
                                          createdAt: start.createdAt ?? Date())
                            job.stage = "Recebendo fotos"
                            requestChanged = true
                        }
                        job.linkedToDevice = true
                        job.source = deviceName
                        job.expectedImages = start.imageCount
                        job.errorMessage = nil
                        job.imagesDeleted = false
                        try? FileManager.default.createDirectory(at: job.imagesFolder, withIntermediateDirectories: true)
                        job.countImages()
                        job.save()
                        receivedNewFiles = false
                        currentJob = job
                        job.isReceiving = true
                        job.progress.begin(stage: "Recebendo fotos do \(deviceName)")
                        if peerVersion >= 2 {
                            let files = (try? FileManager.default.contentsOfDirectory(atPath: job.imagesFolder.path)) ?? []
                            try await link.send(LinkMessage(.jobStatus, LinkJobStatus(jobID: job.id, files: files)))
                        }

                    case .image:
                        guard let job = currentJob else { break }
                        let header = try msg.decode(LinkImageHeader.self)
                        let safeName = URL(fileURLWithPath: header.fileName).lastPathComponent
                        try msg.payload.write(to: job.imagesFolder.appendingPathComponent(safeName), options: .atomic)
                        receivedNewFiles = true
                        guard !CaptureSidecars.isSidecar(safeName) else { break } // dados do tapete/gravidade não contam como foto
                        job.countImages()
                        job.progress.update(fraction: Double(job.receivedImages) / Double(max(1, job.expectedImages)),
                                            stage: nil, remaining: nil)

                    case .jobEnd:
                        guard let job = currentJob else { break }
                        currentJob = nil
                        job.isReceiving = false
                        if !receivedNewFiles, !requestChanged, let url = job.outputURL,
                           FileManager.default.fileExists(atPath: url.path) {
                            // Nada mudou desde o último processamento: só reenvia o modelo
                            await sendResult(of: job, url: url, to: link)
                        } else {
                            await run(job, reportingTo: link)
                        }

                    case .rename:
                        let rename = try msg.decode(LinkRename.self)
                        if let job = jobs.first(where: { $0.id == rename.jobID }) {
                            let date = rename.modifiedAt ?? Date()
                            if date >= (job.nameModifiedAt ?? .distantPast) {
                                job.name = rename.name
                                job.nameModifiedAt = date
                                job.save()
                            }
                        }

                    case .jobList:
                        try await link.send(LinkMessage(.jobList, LinkJobList(jobs: jobs.map(remoteInfo))))

                    case .download:
                        let request = try msg.decode(LinkDownloadRequest.self)
                        if let job = jobs.first(where: { $0.id == request.jobID }) {
                            let info = remoteInfo(job)
                            for name in request.files {
                                // Só arquivos que o Mac anunciou (nunca caminhos arbitrários)
                                let isModel = info.modelFiles.contains(name)
                                guard isModel || info.imageFiles.contains(name) else { continue }
                                let url = (isModel ? job.folder : job.imagesFolder).appendingPathComponent(name)
                                guard let data = try? Data(contentsOf: url) else { continue }
                                try await link.send(LinkMessage(.downloadFile, LinkDownloadFile(jobID: job.id, fileName: name, isModel: isModel),
                                                                payload: data))
                            }
                        }
                        try await link.send(LinkMessage(.downloadEnd, LinkJobRef(jobID: request.jobID)))

                    case .sync:
                        let sync = try msg.decode(LinkSync.self)
                        let updates = syncProjects(sync.projects)
                        try await link.send(LinkMessage(.sync, LinkSync(projects: updates)))

                    case .cancel:
                        currentJob?.isReceiving = false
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

    /// Um trabalho removido da lista (com arquivos mantidos) volta se o iPhone enviá-lo de novo.
    private func reviveHidden(id: UUID) -> StudioJob? {
        let folder = workRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        guard let job = StudioJob(folder: folder) else { return nil }
        job.hidden = false
        jobs.insert(job, at: 0)
        return job
    }

    private func makeJob(id: UUID = UUID(), name: String, source: String, request: ReconstructionRequest,
                         createdAt: Date = Date()) -> StudioJob {
        let folder = workRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        let job = StudioJob(id: id, name: name, source: source, folder: folder, request: request, createdAt: createdAt)
        try? FileManager.default.createDirectory(at: job.imagesFolder, withIntermediateDirectories: true)
        jobs.insert(job, at: 0)
        job.save()
        return job
    }

    // MARK: - Sincronização com o iPhone

    /// Renomeia no Mac. O iPhone recebe o novo nome na próxima vez que conectar.
    func rename(_ job: StudioJob, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != job.name else { return }
        job.name = trimmed
        job.nameModifiedAt = Date()
        job.save()
    }

    /// Compara a lista do iPhone com os trabalhos do Mac. Aplica os nomes mais novos do iPhone e devolve
    /// os que estão mais novos no Mac (para o iPhone atualizar).
    func syncProjects(_ projects: [LinkProjectInfo]) -> [LinkProjectInfo] {
        var reply: [LinkProjectInfo] = []
        for info in projects {
            var found = jobs.first { $0.id == info.jobID } ?? reviveHidden(id: info.jobID)
            if found == nil, let fingerprint = info.fingerprint {
                found = relinkLegacyJob(fingerprint: fingerprint, to: info)
            }
            guard let job = found else { continue }
            let macDate = job.nameModifiedAt ?? .distantPast
            if info.nameModifiedAt > macDate {
                if job.name != info.name || job.nameModifiedAt == nil {
                    job.name = info.name
                    job.nameModifiedAt = info.nameModifiedAt
                    job.save()
                }
            } else if macDate > info.nameModifiedAt, job.name != info.name {
                reply.append(LinkProjectInfo(jobID: info.jobID, name: job.name, nameModifiedAt: macDate))
            }
        }
        return reply
    }

    /// Trabalhos recebidos antes do código único têm outro ID. Se as fotos forem as mesmas do projeto do
    /// iPhone (mesma impressão digital), a pasta é renomeada para o ID do projeto e os dois ficam ligados.
    private func relinkLegacyJob(fingerprint: String, to info: LinkProjectInfo) -> StudioJob? {
        let candidates = jobs
            .filter { !$0.linkedToDevice && $0.source != "Este Mac" && !$0.isRunning && !$0.imagesDeleted }
            .sorted { ($0.outputURL != nil ? 1 : 0, $0.createdAt) > ($1.outputURL != nil ? 1 : 0, $1.createdAt) }
        guard let old = candidates.first(where: { CaptureFingerprint.make(imagesFolder: $0.imagesFolder) == fingerprint }) else {
            return nil
        }
        let newFolder = workRoot.appendingPathComponent(info.jobID.uuidString, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: newFolder.path),
              (try? FileManager.default.moveItem(at: old.folder, to: newFolder)) != nil,
              let job = StudioJob(folder: newFolder) else { return nil }
        job.linkedToDevice = true
        if let mode = info.mode { job.request.mode = mode }
        if let created = info.createdAt { job.createdAt = created }
        if job.source == "—" { job.source = "iPhone" }
        job.save()
        if let index = jobs.firstIndex(where: { $0.id == old.id }) { jobs[index] = job } else { jobs.insert(job, at: 0) }
        return job
    }

    // MARK: - Restaurar no aparelho

    /// Descrição do trabalho para o iPhone restaurar ou completar (fotos e arquivos do modelo).
    func remoteInfo(_ job: StudioJob) -> LinkRemoteJob {
        let fm = FileManager.default
        func size(_ url: URL) -> Int64 { Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }

        let images = job.imagesDeleted ? [] : PhotogrammetryEngine.imageURLs(in: job.imagesFolder) + CaptureSidecars.all(in: job.imagesFolder)
        var modelFiles: [URL] = []
        if let model = job.outputURL, fm.fileExists(atPath: model.path) {
            // Modelo, texturas extraídas e alinhamento ("modelo*") + versão editada no Mac
            let base = model.deletingPathExtension().lastPathComponent
            let others = ((try? fm.contentsOfDirectory(at: job.folder, includingPropertiesForKeys: [.isRegularFileKey])) ?? [])
                .filter { url in
                    let name = url.lastPathComponent
                    guard url != model, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
                    return name.hasPrefix(base + ".") || name.hasPrefix(base + "_")
                        || name == MeshArchive.fileName || name == MeshArchive.textureName
                }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            modelFiles = [model] + others
        }
        return LinkRemoteJob(jobID: job.id, name: job.name, nameModifiedAt: job.nameModifiedAt, mode: job.request.mode,
                             createdAt: job.createdAt,
                             imageFiles: images.map(\.lastPathComponent), imageBytes: images.reduce(0) { $0 + size($1) },
                             modelFiles: modelFiles.map(\.lastPathComponent), modelBytes: modelFiles.reduce(0) { $0 + size($1) })
    }

    // MARK: - Gerenciar trabalhos

    /// Exclui o trabalho. Com `keepFiles`, só some da lista (a pasta continua no disco).
    func delete(_ job: StudioJob, keepFiles: Bool) {
        guard !job.isRunning else { return }
        if keepFiles {
            job.hidden = true
            job.save()
        } else {
            try? FileManager.default.removeItem(at: job.folder)
        }
        jobs.removeAll { $0.id == job.id }
    }

    /// Apaga fotos e arquivos intermediários, mantendo o modelo 3D. Libera espaço em disco.
    func deleteImages(of job: StudioJob) {
        guard !job.isRunning else { return }
        try? FileManager.default.removeItem(at: job.imagesFolder)
        try? FileManager.default.removeItem(at: job.photogrammetryWorkFolder)
        job.imagesDeleted = true
        job.receivedImages = 0
        job.save()
    }

    /// Processa de novo as fotos que já estão no Mac (ex.: depois de uma falha).
    func reprocess(_ job: StudioJob) {
        guard job.canReprocess else { return }
        job.errorMessage = nil
        Task { await run(job, reportingTo: nil) }
    }

    // MARK: - Processamento

    /// Cria um trabalho local a partir de uma pasta de fotos escolhida no Mac.
    func processLocalFolder(_ folder: URL, mode: ScanMode, quality: ReconstructionQuality, highSensitivity: Bool,
                            headOnly: Bool) {
        let request = ReconstructionRequest(mode: mode, quality: quality, highFeatureSensitivity: highSensitivity,
                                            headOnly: mode == .trueDepth ? headOnly : nil)
        let job = makeJob(name: folder.lastPathComponent, source: "Este Mac", request: request)
        let accessing = folder.startAccessingSecurityScopedResource()
        for url in PhotogrammetryEngine.imageURLs(in: folder) + CaptureSidecars.all(in: folder) {
            try? FileManager.default.copyItem(at: url, to: job.imagesFolder.appendingPathComponent(url.lastPathComponent))
        }
        if accessing { folder.stopAccessingSecurityScopedResource() }
        job.countImages()
        job.expectedImages = job.receivedImages
        job.save()
        Task { await run(job, reportingTo: nil) }
    }

    /// Executa a fotogrametria e, se houver um iPhone esperando, envia progresso e resultado.
    private func run(_ job: StudioJob, reportingTo link: LinkConnection?) async {
        job.isRunning = true
        job.isReceiving = false
        job.progress.begin(stage: "Preparando a reconstrução")
        job.stage = "Reconstruindo"
        job.errorMessage = nil
        // Nome do arquivo pelo ID: renomear o trabalho não "perde" o modelo
        let output = job.folder.appendingPathComponent("modelo.usdz")
        do {
            for try await event in PhotogrammetryEngine.reconstruct(imagesFolder: job.imagesFolder, outputURL: output, request: job.request,
                                                                        workFolder: job.photogrammetryWorkFolder) {
                switch event {
                case .progress(let f, let s, let r):
                    job.progress.update(fraction: f, stage: s, remaining: r)
                    try? await link?.send(LinkMessage(.progress, LinkProgress(jobID: job.id, fraction: f, stage: s, remaining: r)))
                case .phase(let name):
                    job.progress.begin(stage: name)
                case .message(let m):
                    job.messages.append(m)
                    try? await link?.send(LinkMessage(.progress, LinkProgress(jobID: job.id, fraction: -1, message: m)))
                case .completed(let url):
                    // Modelo novo: a versão editada do anterior não vale mais
                    MeshArchive.delete(in: job.folder)
                    // Remove modelos antigos com outro nome (versões anteriores do app)
                    if let old = job.outputURL, old != url { try? FileManager.default.removeItem(at: old) }
                    job.outputURL = url
                }
            }
            job.stage = "Concluído"
            job.isRunning = false
            job.save()
            if let link, let url = job.outputURL {
                await sendResult(of: job, url: url, to: link)
            }
        } catch {
            job.errorMessage = error.localizedDescription
            job.stage = "Falhou"
            job.isRunning = false
            job.save()
            try? await link?.send(LinkMessage(.failure, LinkFailure(jobID: job.id, message: error.localizedDescription)))
        }
        job.isRunning = false
    }

    private func sendResult(of job: StudioJob, url: URL, to link: LinkConnection) async {
        job.stage = "Enviando modelo ao aparelho"
        do {
            try await link.send(LinkMessage(.result, LinkResult(jobID: job.id, fileName: url.lastPathComponent,
                                                               alignment: MatAlignment.load(forModel: url)),
                                            payload: try Data(contentsOf: url)))
            job.stage = "Concluído e enviado"
        } catch {
            job.stage = "Concluído (falha ao enviar ao aparelho)"
        }
    }
}
