import Foundation
import Network

/// "Scan Link": protocolo de comunicação entre o iPhone/iPad e o Easy 3D Scanner Studio (Mac).
///
/// Por que não AirPlay nem AirDrop? O AirPlay só transmite áudio/vídeo/espelhamento. O AirDrop não tem
/// API para apps: só funciona pela folha de compartilhamento, com toques do usuário a cada envio, e
/// não permite devolver o modelo pronto nem acompanhar o progresso. Usamos Bonjour (descoberta automática na rede local, a mesma
/// tecnologia que o AirPlay usa por baixo) + TCP do Network.framework: zero configuração,
/// o iPhone encontra o Mac sozinho na mesma rede Wi‑Fi.
///
/// Formato de cada mensagem: [tipo u8][tamanho do cabeçalho u32][tamanho do payload u64][cabeçalho JSON][payload].
nonisolated enum ScanLink {
    /// Tipo de serviço Bonjour (também declarado em NSBonjourServices no Info.plist do iOS).
    static let serviceType = "_easy3dscan._tcp"
    /// 2: retomada de trabalhos (`jobStatus`) e renomear (`rename`).
    /// 3: sincronização dos trabalhos ao conectar (`sync`), nos dois sentidos.
    /// 4: restaurar/baixar trabalhos do Mac para o aparelho (`jobList`, `download`).
    static let protocolVersion = 4

    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = true // permite Wi‑Fi ponto a ponto (AWDL), como o AirDrop
        params.prohibitedInterfaceTypes = [.cellular] // o envio nunca gasta dados móveis
        return params
    }
}

// MARK: - Mensagens

nonisolated enum LinkMessageKind: UInt8, Sendable {
    case hello = 1, jobStart, image, jobEnd, progress, result, failure, cancel
    /// Mac → iPhone, logo após `jobStart`: arquivos que o Mac já tem desse trabalho.
    case jobStatus
    /// iPhone → Mac: o usuário mudou o nome do trabalho.
    case rename
    /// iPhone → Mac ao conectar: lista dos projetos. Mac → iPhone: nomes que mudaram no Mac.
    case sync
    /// iPhone → Mac (sem cabeçalho): pede a lista de trabalhos. Mac → iPhone: `LinkJobList`.
    case jobList
    /// iPhone → Mac: `LinkDownloadRequest` com os arquivos desejados de um trabalho.
    case download
    /// Mac → iPhone: um arquivo do trabalho (`LinkDownloadFile` + conteúdo).
    case downloadFile
    /// Mac → iPhone: fim dos arquivos pedidos (`LinkJobRef`).
    case downloadEnd
}

nonisolated struct LinkHello: Codable, Sendable {
    var deviceName: String
    var protocolVersion = ScanLink.protocolVersion
    var canProcess: Bool
    /// Rede do Mac (só o Mac preenche; Studios antigos não mandam).
    var network: LinkNetworkInfo?
}

/// Como o Mac está ligado à rede. O iOS e o macOS não deixam um app escolher a faixa do Wi‑Fi: o Mac informa
/// a sua e o iPhone avisa quando ela é lenta.
nonisolated struct LinkNetworkInfo: Codable, Sendable, Equatable {
    /// 2.4, 5 ou 6 (GHz); `nil` se o Mac estiver sem Wi‑Fi.
    var wifiGHz: Double?
    /// A conexão com o iPhone chega ao Mac pelo cabo de rede (o iPhone continua no Wi‑Fi).
    var usesCable = false

    var title: String {
        if usesCable { return "Mac no cabo de rede" }
        guard let wifiGHz else { return "Wi‑Fi" }
        return wifiGHz == 2.4 ? "Wi‑Fi de 2,4 GHz" : "Wi‑Fi de \(Int(wifiGHz)) GHz"
    }

    /// A faixa de 2,4 GHz costuma ser várias vezes mais lenta que a de 5 GHz.
    var isSlow: Bool { !usesCable && wifiGHz == 2.4 }

    static let slowAdvice = "O Mac está no Wi‑Fi de 2,4 GHz. Conecte o Mac e o iPhone à rede de 5 GHz do roteador para enviar mais rápido."
}

/// O `jobID` é o identificador único do projeto no iPhone: o mesmo trabalho tem o mesmo ID
/// nos dois aparelhos, mesmo que o nome mude ou o envio seja repetido.
nonisolated struct LinkJobStart: Codable, Sendable {
    var jobID: UUID
    var name: String
    var request: ReconstructionRequest
    var imageCount: Int
    /// Data e hora da captura (informação extra exibida no Mac).
    var createdAt: Date?
}

nonisolated struct LinkJobStatus: Codable, Sendable {
    var jobID: UUID
    /// Nomes dos arquivos (fotos e dados do tapete) que o Mac já recebeu.
    var files: [String]
}

nonisolated struct LinkRename: Codable, Sendable {
    var jobID: UUID
    var name: String
    /// Quando o nome foi alterado (vence a alteração mais recente).
    var modifiedAt: Date?
}

/// Um projeto/trabalho na sincronização. Em cada lado, o nome alterado mais recentemente vence.
nonisolated struct LinkProjectInfo: Codable, Sendable {
    var jobID: UUID
    var name: String
    var nameModifiedAt: Date
    var mode: ScanMode?
    var createdAt: Date?
    /// Impressão digital das fotos: liga projetos a trabalhos enviados antes do código único existir.
    var fingerprint: String?
}

nonisolated struct LinkSync: Codable, Sendable {
    var projects: [LinkProjectInfo]
}

/// Um trabalho guardado no Mac, como aparece na tela "Trabalhos no Mac" do iPhone.
nonisolated struct LinkRemoteJob: Codable, Sendable, Identifiable {
    var jobID: UUID
    var name: String
    var nameModifiedAt: Date?
    var mode: ScanMode
    var createdAt: Date
    /// Fotos e dados de captura (gravidade, tapete) disponíveis para baixar.
    var imageFiles: [String]
    var imageBytes: Int64
    /// Arquivos do modelo pronto (o primeiro é o modelo principal), vazio se ainda não foi processado.
    var modelFiles: [String]
    var modelBytes: Int64
    var id: UUID { jobID }
    var modelFile: String? { modelFiles.first }
}

nonisolated struct LinkJobList: Codable, Sendable {
    var jobs: [LinkRemoteJob]
}

nonisolated struct LinkDownloadRequest: Codable, Sendable {
    var jobID: UUID
    var files: [String]
}

nonisolated struct LinkDownloadFile: Codable, Sendable {
    var jobID: UUID
    var fileName: String
    /// `true` para arquivos do modelo (vão para a pasta Model/), `false` para fotos (Images/).
    var isModel: Bool
}

nonisolated struct LinkImageHeader: Codable, Sendable {
    var jobID: UUID
    var index: Int
    var fileName: String
}

nonisolated struct LinkJobRef: Codable, Sendable {
    var jobID: UUID
}

nonisolated struct LinkProgress: Codable, Sendable {
    var jobID: UUID
    var fraction: Double
    var stage: String?
    var remaining: TimeInterval?
    var message: String?
}

nonisolated struct LinkResult: Codable, Sendable {
    var jobID: UUID
    var fileName: String
    /// Alinhamento ao tapete (escala real e piso), quando as fotos foram tiradas com o tapete.
    var alignment: MatAlignment?
}

nonisolated struct LinkFailure: Codable, Sendable {
    var jobID: UUID?
    var message: String
}

nonisolated struct LinkMessage: Sendable {
    var kind: LinkMessageKind
    var header: Data
    var payload: Data

    init(kind: LinkMessageKind, header: Data = Data(), payload: Data = Data()) {
        self.kind = kind
        self.header = header
        self.payload = payload
    }

    init<H: Encodable>(_ kind: LinkMessageKind, _ header: H, payload: Data = Data()) throws {
        self.init(kind: kind, header: try JSONEncoder().encode(header), payload: payload)
    }

    func decode<H: Decodable>(_ type: H.Type) throws -> H {
        try JSONDecoder().decode(type, from: header)
    }
}

// MARK: - Conexão

nonisolated enum LinkError: LocalizedError {
    case closed
    case invalidFrame
    var errorDescription: String? {
        switch self {
        case .closed: return "A conexão com o outro aparelho foi encerrada."
        case .invalidFrame: return "Mensagem inválida recebida."
        }
    }
}

/// Conexão TCP com envio/recebimento de `LinkMessage` usando async/await.
nonisolated final class LinkConnection: @unchecked Sendable {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "easy3dscanner.link")

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    convenience init(endpoint: NWEndpoint) {
        self.init(NWConnection(to: endpoint, using: ScanLink.parameters()))
    }

    var peerDescription: String {
        if case .service(let name, _, _, _) = connection.endpoint { return name }
        return "\(connection.endpoint)"
    }

    /// Wi‑Fi direto entre os dois aparelhos (sem passar pelo roteador), como no AirDrop.
    var isPeerToPeer: Bool {
        connection.currentPath?.availableInterfaces.first.map { $0.name.hasPrefix("awdl") || $0.name.hasPrefix("llw") } ?? false
    }

    var usesCable: Bool { connection.currentPath?.usesInterfaceType(.wiredEthernet) ?? false }

    /// Inicia a conexão e aguarda ficar pronta.
    func start() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let resumed = Flag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.set() { cont.resume() }
                case .failed(let e):
                    if resumed.set() { cont.resume(throwing: e) }
                case .cancelled:
                    if resumed.set() { cont.resume(throwing: LinkError.closed) }
                case .waiting(let e):
                    if resumed.set() { cont.resume(throwing: e) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func cancel() { connection.cancel() }

    func send(_ message: LinkMessage) async throws {
        var w = BinaryWriter(capacity: 13 + message.header.count + message.payload.count)
        w.u8(message.kind.rawValue)
        w.u32(UInt32(message.header.count))
        w.u64(UInt64(message.payload.count))
        w.bytes(message.header)
        w.bytes(message.payload)
        let data = w.data
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    func receive() async throws -> LinkMessage {
        let head = try await read(13)
        let kindRaw = head[head.startIndex]
        guard let kind = LinkMessageKind(rawValue: kindRaw) else { throw LinkError.invalidFrame }
        let headerLen = Int(head.readLE(UInt32.self, at: 1))
        let payloadLen = Int(head.readLE(UInt64.self, at: 5))
        let header = headerLen > 0 ? try await read(headerLen) : Data()
        let payload = payloadLen > 0 ? try await read(payloadLen) : Data()
        return LinkMessage(kind: kind, header: header, payload: payload)
    }

    /// Lê exatamente `count` bytes.
    private func read(_ count: Int) async throws -> Data {
        var buffer = Data()
        buffer.reserveCapacity(count)
        while buffer.count < count {
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: min(count - buffer.count, 4 << 20)) { data, _, isComplete, error in
                    if let error { cont.resume(throwing: error) }
                    else if let data, !data.isEmpty { cont.resume(returning: data) }
                    else if isComplete { cont.resume(throwing: LinkError.closed) }
                    else { cont.resume(returning: Data()) }
                }
            }
            buffer.append(chunk)
        }
        return buffer
    }
}

/// Pequena trava para garantir que uma continuation seja retomada uma única vez.
nonisolated final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    /// Retorna `true` somente na primeira chamada.
    func set() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }
}

nonisolated extension Data {
    func readLE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var v: T = 0
        _ = Swift.withUnsafeMutableBytes(of: &v) { dst in
            self.copyBytes(to: dst, from: (startIndex + offset)..<(startIndex + offset + MemoryLayout<T>.size))
        }
        return T(littleEndian: v)
    }
}
