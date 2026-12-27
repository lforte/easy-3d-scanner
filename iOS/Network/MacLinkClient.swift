import Foundation
import Network
import Observation
import UIKit

/// Descobre o Easy 3D Scanner Studio (Mac) na rede local e envia fotos para reconstrução remota.
@Observable
final class MacLinkClient {

    struct DiscoveredMac: Identifiable, Hashable {
        let name: String
        let endpoint: NWEndpoint
        var id: String { name }
    }

    private(set) var discovered: [DiscoveredMac] = []
    private(set) var connectedName: String?
    private(set) var status = "Procurando Macs na rede…"
    /// Rede do Mac conectado (faixa do Wi‑Fi ou cabo) e se a ligação é direta, sem roteador.
    private(set) var network: LinkNetworkInfo?
    private(set) var isPeerToPeer = false
    /// Lido de `connectedName` (observado): `connection` é ignorada pela observação, e telas que só
    /// consultavam `isConnected` não eram atualizadas ao conectar.
    var isConnected: Bool { connectedName != nil }

    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var connection: LinkConnection?
    /// Versão do protocolo do Mac conectado (1 = sem retomada nem renomear).
    @ObservationIgnored private var peerVersion = 1

    func startBrowsing() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: ScanLink.serviceType, domain: nil), using: ScanLink.parameters())
        browser.browseResultsChangedHandler = { results, _ in
            let macs = results.compactMap { result -> DiscoveredMac? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                return DiscoveredMac(name: name, endpoint: result.endpoint)
            }
            Task { @MainActor in
                self.discovered = macs.sorted { $0.name < $1.name }
                if self.connection == nil {
                    self.status = macs.isEmpty ? "Nenhum Mac encontrado. Abra o Easy 3D Scanner Studio no Mac." : "Mac disponível"
                }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    /// Envia/processa um trabalho agora (a conexão não pode ser usada para sincronizar ao mesmo tempo).
    @ObservationIgnored private var isBusy = false

    /// Sincroniza os projetos com o Mac: o nome alterado mais recentemente vence, dos dois lados.
    /// Devolve os nomes que estavam mais novos no Mac, para o iPhone aplicar.
    func sync(_ projects: [LinkProjectInfo]) async -> [LinkProjectInfo] {
        guard let connection, !isBusy else { return [] }
        if peerVersion < 3 {
            // Mac antigo: só sabe receber renomeações
            if peerVersion >= 2 {
                for p in projects {
                    try? await connection.send(LinkMessage(.rename, LinkRename(jobID: p.jobID, name: p.name, modifiedAt: p.nameModifiedAt)))
                }
            }
            return []
        }
        isBusy = true
        defer { isBusy = false }
        do {
            try await connection.send(LinkMessage(.sync, LinkSync(projects: projects)))
            let reply = try await connection.receive()
            guard reply.kind == .sync else { return [] }
            return try reply.decode(LinkSync.self).projects
        } catch {
            connectionLost(connection)
            return []
        }
    }

    /// Avisa o Mac que o projeto mudou de nome (o ID do projeto liga os dois lados).
    func rename(projectID: UUID, to name: String, at date: Date = Date()) {
        guard let connection, peerVersion >= 2 else { return }
        Task { try? await connection.send(LinkMessage(.rename, LinkRename(jobID: projectID, name: name, modifiedAt: date))) }
    }

    // MARK: - Restaurar trabalhos do Mac

    /// Se o Mac conectado sabe listar e enviar trabalhos (Studio com protocolo 4 ou mais novo).
    var canRestore: Bool { isConnected && peerVersion >= 4 }

    enum RestoreError: LocalizedError {
        case notConnected, outdatedMac, busy
        var errorDescription: String? {
            switch self {
            case .notConnected: "Conecte a um Mac primeiro."
            case .outdatedMac: "Atualize o Easy 3D Scanner Studio no Mac para restaurar trabalhos."
            case .busy: "O Mac está ocupado com outro envio. Tente de novo quando ele terminar."
            }
        }
    }

    /// Trabalhos guardados no Mac (fotos e modelo disponíveis para baixar).
    func remoteJobs() async throws -> [LinkRemoteJob] {
        let link = try beginExchange()
        defer { isBusy = false }
        do {
            try await link.send(LinkMessage(kind: .jobList))
            while true {
                let reply = try await link.receive()
                if reply.kind == .jobList { return try reply.decode(LinkJobList.self).jobs }
            }
        } catch {
            connectionLost(link)
            throw error
        }
    }

    /// Baixa arquivos de um trabalho do Mac. `onFile` recebe cada arquivo (para gravar no projeto)
    /// e o número de arquivos já recebidos.
    func download(_ files: [String], of jobID: UUID,
                  onFile: (LinkDownloadFile, Data, Int) throws -> Void) async throws {
        guard !files.isEmpty else { return }
        let link = try beginExchange()
        defer { isBusy = false }
        do {
            try await link.send(LinkMessage(.download, LinkDownloadRequest(jobID: jobID, files: files)))
            var received = 0
            while true {
                try Task.checkCancellation()
                let msg = try await link.receive()
                switch msg.kind {
                case .downloadFile:
                    received += 1
                    try onFile(try msg.decode(LinkDownloadFile.self), msg.payload, received)
                case .downloadEnd:
                    return
                default:
                    break
                }
            }
        } catch {
            // Cancelar no meio deixa mensagens pendentes na conexão: reconecta do zero
            connectionLost(link)
            throw error
        }
    }

    private func beginExchange() throws -> LinkConnection {
        guard let connection else { throw RestoreError.notConnected }
        guard peerVersion >= 4 else { throw RestoreError.outdatedMac }
        guard !isBusy else { throw RestoreError.busy }
        isBusy = true
        return connection
    }

    func connect(to mac: DiscoveredMac) async {
        disconnect()
        status = "Conectando a \(mac.name)…"
        let link = LinkConnection(endpoint: mac.endpoint)
        do {
            try await link.start()
            let hello = LinkHello(deviceName: UIDevice.current.name, canProcess: PhotogrammetryEngine.isSupported)
            try await link.send(LinkMessage(.hello, hello))
            let reply = try await link.receive()
            guard reply.kind == .hello else { throw LinkError.invalidFrame }
            let macHello = try? reply.decode(LinkHello.self)
            peerVersion = macHello?.protocolVersion ?? 1
            network = macHello?.network
            isPeerToPeer = link.isPeerToPeer
            connection = link
            connectedName = mac.name
            status = "Conectado a \(mac.name)"
        } catch {
            link.cancel()
            status = "Falha ao conectar: \(error.localizedDescription)"
        }
    }

    private func connectionLost(_ link: LinkConnection?) {
        guard let link, connection === link else { return }
        disconnect()
        status = "A conexão com o Mac caiu. Conecte de novo e toque em Processar no Mac para retomar."
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        connectedName = nil
        network = nil
        isPeerToPeer = false
    }

    /// Envia as fotos para o Mac, acompanha o progresso e recebe o USDZ final em `outputURL`.
    /// O `projectID` vira o ID do trabalho no Mac: se o envio for repetido (ex.: depois de uma queda
    /// de conexão), o Mac retoma o mesmo trabalho e só as fotos que faltam são enviadas.
    func reconstructRemotely(projectID: UUID, name: String, createdAt: Date, imagesFolder: URL, outputURL: URL,
                             request: ReconstructionRequest) -> AsyncThrowingStream<ReconstructionEvent, Error> {
        let link = connection
        let peerVersion = peerVersion
        let network = network
        isBusy = true
        return AsyncThrowingStream { continuation in
            let task = Task { [weak self] in
                do {
                    guard let link else { throw LinkError.closed }
                    let jobID = projectID
                    let images = PhotogrammetryEngine.imageURLs(in: imagesFolder)
                    let files = images + CaptureSidecars.all(in: imagesFolder)
                    try await link.send(LinkMessage(.jobStart, LinkJobStart(jobID: jobID, name: name, request: request,
                                                                           imageCount: images.count, createdAt: createdAt)))
                    // O Mac responde com o que já tem desse trabalho
                    var already = Set<String>()
                    if peerVersion >= 2 {
                        let status = try await link.receive()
                        guard status.kind == .jobStatus else { throw LinkError.invalidFrame }
                        already = Set(try status.decode(LinkJobStatus.self).files)
                    }
                    let missing = files.filter { !already.contains($0.lastPathComponent) }
                    if !already.isEmpty {
                        continuation.yield(.message(missing.isEmpty
                            ? "O Mac já tem todas as fotos deste projeto."
                            : "Retomando: o Mac já tem \(files.count - missing.count) arquivos; enviando os \(missing.count) que faltam."))
                    }
                    continuation.yield(.phase("Enviando fotos para o Mac"))
                    let totalBytes = missing.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
                    var sentBytes = 0
                    let uploadStart = Date()
                    for (i, url) in missing.enumerated() {
                        try Task.checkCancellation()
                        let data = try Data(contentsOf: url)
                        try await link.send(LinkMessage(.image, LinkImageHeader(jobID: jobID, index: i, fileName: url.lastPathComponent), payload: data))
                        sentBytes += data.count
                        // Só estima depois de 2 s: antes disso a velocidade ainda oscila muito
                        let elapsed = Date().timeIntervalSince(uploadStart)
                        let remaining = elapsed > 2 && sentBytes > 0 ? elapsed * Double(totalBytes - sentBytes) / Double(sentBytes) : nil
                        continuation.yield(.progress(fraction: Double(i + 1) / Double(missing.count), stage: nil, remaining: remaining))
                    }
                    let uploadTime = Date().timeIntervalSince(uploadStart)
                    if sentBytes > 1_000_000, uploadTime > 0.2 {
                        let size = ByteCountFormatter.string(fromByteCount: Int64(sentBytes), countStyle: .file)
                        continuation.yield(.message(String(format: "Fotos enviadas pelo Wi‑Fi: %@ em %.0f s (%.0f MB/s).",
                                                           size, uploadTime, Double(sentBytes) / 1e6 / uploadTime)))
                    }
                    if network?.isSlow == true { continuation.yield(.message(LinkNetworkInfo.slowAdvice)) }
                    continuation.yield(.phase("Processando no Mac"))
                    try await link.send(LinkMessage(.jobEnd, LinkJobRef(jobID: jobID)))

                    while true {
                        let msg = try await link.receive()
                        switch msg.kind {
                        case .progress:
                            let p = try msg.decode(LinkProgress.self)
                            if let m = p.message { continuation.yield(.message(m)) }
                            continuation.yield(.progress(fraction: p.fraction, stage: p.stage, remaining: p.remaining))
                        case .result:
                            try msg.payload.write(to: outputURL)
                            try? FileManager.default.removeItem(at: MatAlignment.url(forModel: outputURL))
                            if let alignment = try msg.decode(LinkResult.self).alignment {
                                try alignment.save(forModel: outputURL)
                            }
                            continuation.yield(.completed(outputURL))
                            continuation.finish()
                            return
                        case .failure:
                            throw NSError(domain: "MacLink", code: 1, userInfo: [NSLocalizedDescriptionKey: try msg.decode(LinkFailure.self).message])
                        default:
                            break
                        }
                    }
                } catch {
                    // Queda de conexão: libera o botão "Conectar" para o usuário retomar
                    if !(error is CancellationError), !Task.isCancelled { self?.connectionLost(link) }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                Task { @MainActor in self?.isBusy = false }
            }
        }
    }
}
