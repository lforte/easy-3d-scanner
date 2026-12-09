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
    var isConnected: Bool { connection != nil }

    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var connection: LinkConnection?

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
            connection = link
            connectedName = mac.name
            status = "Conectado a \(mac.name)"
        } catch {
            link.cancel()
            status = "Falha ao conectar: \(error.localizedDescription)"
        }
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        connectedName = nil
    }

    /// Envia as fotos para o Mac, acompanha o progresso e recebe o USDZ final em `outputURL`.
    func reconstructRemotely(name: String, imagesFolder: URL, outputURL: URL,
                             request: ReconstructionRequest) -> AsyncThrowingStream<ReconstructionEvent, Error> {
        let link = connection
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let link else { throw LinkError.closed }
                    let jobID = UUID()
                    let images = PhotogrammetryEngine.imageURLs(in: imagesFolder)
                    try await link.send(LinkMessage(.jobStart, LinkJobStart(jobID: jobID, name: name, request: request, imageCount: images.count)))
                    for (i, url) in images.enumerated() {
                        try Task.checkCancellation()
                        let data = try Data(contentsOf: url)
                        try await link.send(LinkMessage(.image, LinkImageHeader(jobID: jobID, index: i, fileName: url.lastPathComponent), payload: data))
                        continuation.yield(.progress(fraction: Double(i + 1) / Double(images.count), stage: "Enviando fotos para o Mac", remaining: nil))
                    }
                    // Dados do tapete (pose de cada foto), se houver
                    for (i, url) in MatFrameInfo.sidecars(in: imagesFolder).enumerated() {
                        try await link.send(LinkMessage(.image, LinkImageHeader(jobID: jobID, index: images.count + i, fileName: url.lastPathComponent),
                                                        payload: try Data(contentsOf: url)))
                    }
                    try await link.send(LinkMessage(.jobEnd, LinkJobRef(jobID: jobID)))

                    while true {
                        let msg = try await link.receive()
                        switch msg.kind {
                        case .progress:
                            let p = try msg.decode(LinkProgress.self)
                            if let m = p.message { continuation.yield(.message(m)) }
                            continuation.yield(.progress(fraction: p.fraction, stage: p.stage ?? "Processando no Mac", remaining: p.remaining))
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
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
