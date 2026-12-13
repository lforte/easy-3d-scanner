import SwiftUI

/// Detalhe do projeto: processa as fotos (no aparelho ou no Mac), mostra o modelo e exporta.
struct ProjectDetailView: View {
    @Environment(ScanLibrary.self) private var library
    @Environment(MacLinkClient.self) private var macLink
    let projectID: UUID

    @State private var job: Task<Void, Never>?
    @State private var fraction: Double = 0
    @State private var stage: String?
    @State private var remaining: TimeInterval?
    @State private var log: [String] = []
    @State private var errorMessage: String?
    @State private var highSensitivity = false
    @State private var showMacLink = false
    @State private var renaming: ScanProject?
    /// Projeto recebendo mais fotos (abre a tela de captura)
    @State private var addingPhotos: ScanProject?
    /// As fotos trazem mapa de profundidade (TrueDepth): habilita o protótipo híbrido.
    @State private var hasDepthPhotos = false
    /// Protótipo híbrido: só a parte de cima (cabeça) ou o objeto inteiro.
    @AppStorage("hybridPrototypeHeadOnly") private var hybridHeadOnly = true
    /// Protótipo híbrido no Mac: de onde vêm as poses (COLMAP ou o mesmo código Swift do iPhone).
    @AppStorage("hybridPrototypeMacPoses") private var hybridMacPoses = HybridPoseSource.colmap
    /// Relatório do protótipo híbrido (tempos de cada etapa), mostrado ao terminar.
    @State private var hybridReport: HybridReportText?

    private var project: ScanProject? { library.projects.first { $0.id == projectID } }
    private let caps = DeviceCapabilities.current

    var body: some View {
        Group {
            if let project {
                if project.hasModel, let url = library.modelURL(for: project) {
                    ModelScreen(project: project, modelURL: url)
                } else {
                    processingPanel(project)
                }
            } else {
                ContentUnavailableView("Projeto não encontrado", systemImage: "questionmark.folder")
            }
        }
        .navigationTitle(project?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let project {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Renomear", systemImage: "pencil") { renaming = project }
                }
                if let text = try? String(contentsOf: hybridReportURL(project), encoding: .utf8) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Relatório do protótipo", systemImage: "stopwatch") {
                            hybridReport = HybridReportText(lines: text.components(separatedBy: "\n"))
                        }
                    }
                }
            }
        }
        .sheet(item: $hybridReport) { report in
            NavigationStack {
                List(report.lines.indices, id: \.self) { i in
                    Text(report.lines[i]).font(report.lines[i].hasPrefix("Total") ? .headline : .footnote)
                }
                .navigationTitle("Protótipo híbrido")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    // Envia o relatório em texto (Mensagens, e-mail, Notas…), como no Pipeline 3D Scanner
                    ToolbarItem(placement: .topBarLeading) {
                        ShareLink(item: (["Easy 3D Scanner – Protótipo híbrido", project?.name ?? ""] + report.lines).joined(separator: "\n")) {
                            Label("Compartilhar", systemImage: "square.and.arrow.up")
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("OK") { hybridReport = nil } }
                }
            }
        }
        .renameProjectAlert($renaming)
        .task(id: projectID) {
            // Verifica fora da thread principal se as fotos trazem profundidade
            guard let project else { return }
            let images = PhotogrammetryEngine.imageURLs(in: library.imagesFolder(for: project))
            hasDepthPhotos = await Task.detached(priority: .utility) {
                images.count >= 3 && images.prefix(12).contains { CaptureFrameIO.depthData(from: $0) != nil }
            }.value
        }
        .onDisappear { job?.cancel() }
        .sheet(isPresented: $showMacLink) { MacLinkView() }
        .fullScreenCover(item: $addingPhotos) { project in
            CaptureContainerView(project: project, appending: true) { result in
                library.finishAppendingPhotos(to: project, keep: result != nil)
                addingPhotos = nil
            }
        }
    }

    // MARK: - Processamento

    private func processingPanel(_ project: ScanProject) -> some View {
        Form {
            Section {
                Label(project.details, systemImage: project.mode.systemImage)
                    .font(.footnote).foregroundStyle(.secondary)
                Label("\(PhotogrammetryEngine.imageURLs(in: library.imagesFolder(for: project)).count) fotos capturadas",
                      systemImage: "photo.stack")
                if project.mode != .lidar {
                    Button {
                        library.beginAppendingPhotos(to: project)
                        addingPhotos = project
                    } label: {
                        Label("Adicionar mais fotos", systemImage: "plus.viewfinder")
                    }
                    .disabled(job != nil)
                }
                if project.mode == .turntable {
                    Label("A IA vai separar o objeto do fundo em cada foto.", systemImage: "wand.and.stars")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Toggle("Objeto liso / pouca textura", isOn: $highSensitivity)
            }

            if job != nil {
                Section("Reconstruindo") {
                    if fraction >= 0 {
                        ProgressView(value: fraction) { Text(stage ?? "Processando…") }
                    } else {
                        ProgressView { Text(stage ?? "Processando…") }
                    }
                    if let remaining, remaining > 0 {
                        Text("Tempo restante: \(Duration.seconds(remaining).formatted(.units(allowed: [.minutes, .seconds])))")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Cancelar", role: .destructive) { job?.cancel(); job = nil }
                }
            } else {
                Section("Gerar modelo 3D") {
                    Button {
                        start(project, remote: false)
                    } label: {
                        Label("Processar neste aparelho", systemImage: "iphone")
                    }
                    .disabled(!caps.supportsOnDeviceReconstruction)
                    if !caps.supportsOnDeviceReconstruction {
                        Text("Este aparelho não suporta reconstrução local (requer LiDAR). Use o Mac.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }

                    if macLink.isConnected {
                        Button {
                            start(project, remote: true)
                        } label: {
                            Label("Processar no Mac (\(macLink.connectedName ?? ""))", systemImage: "desktopcomputer")
                        }
                    } else {
                        Button {
                            showMacLink = true
                        } label: {
                            Label("Conectar a um Mac…", systemImage: "macbook.and.iphone")
                        }
                    }
                }
            }

            if job == nil {
                Section {
                    Button {
                        startHybridPrototype(project)
                    } label: {
                        Label("Protótipo híbrido neste aparelho", systemImage: "testtube.2")
                    }
                    .disabled(!hasDepthPhotos)
                    if macLink.isConnected {
                        Button {
                            start(project, remote: true, hybrid: true)
                        } label: {
                            Label("Protótipo híbrido (Mac)", systemImage: "desktopcomputer")
                        }
                        .disabled(!hasDepthPhotos || !macLink.canProcessHybrid)
                        if macLink.canChooseHybridPoses {
                            Picker("Poses no Mac", selection: $hybridMacPoses) {
                                ForEach(HybridPoseSource.allCases) { Text($0.title).tag($0) }
                            }
                        }
                    } else {
                        Button {
                            showMacLink = true
                        } label: {
                            Label("Protótipo híbrido (Mac): conectar…", systemImage: "macbook.and.iphone")
                        }
                        .disabled(!hasDepthPhotos)
                    }
                    Toggle("Só a cabeça (ignora o tronco)", isOn: $hybridHeadOnly)
                    Text(hybridFootnote)
                        .font(.footnote).foregroundStyle(.secondary)
                } header: {
                    Text("Features em fase de teste")
                }
            }

            if !log.isEmpty {
                Section("Mensagens") {
                    ForEach(log.indices, id: \.self) { Text(log[$0]).font(.footnote) }
                }
            }
            if let errorMessage {
                Section { Text(errorMessage).foregroundStyle(.red) }
            }
        }
    }

    private var hybridFootnote: String {
        if !hasDepthPhotos { return "Precisa de fotos com profundidade (modo TrueDepth)." }
        var notes: [String] = []
        if macLink.isConnected && !macLink.canProcessHybrid {
            notes.append("No Mac: atualize o Easy 3D Scanner Studio para a versão com o protótipo híbrido.")
        }
        notes.append("Protótipo: posições da câmera pelos pontos de interesse casados entre todas as fotos + profundidade TrueDepth (neste aparelho e no Mac com \"Swift\"; ou COLMAP no Mac), fusão na GPU (TSDF) e textura da melhor foto com emendas niveladas. Ao terminar mostra o tempo de cada etapa. O modelo híbrido substitui o modelo deste projeto; o processamento normal continua igual.")
        return notes.joined(separator: "\n")
    }

    /// Relatório do protótipo híbrido gravado no projeto.
    private func hybridReportURL(_ project: ScanProject) -> URL {
        library.modelFolder(for: project).appendingPathComponent("relatorio_hibrido.txt")
    }

    /// Mostra e grava no projeto o relatório do protótipo híbrido.
    private func presentHybridReport(_ lines: [String], for project: ScanProject) {
        try? FileManager.default.createDirectory(at: library.modelFolder(for: project), withIntermediateDirectories: true)
        try? lines.joined(separator: "\n").write(to: hybridReportURL(project), atomically: true, encoding: .utf8)
        hybridReport = HybridReportText(lines: lines)
    }

    /// Protótipo híbrido no próprio aparelho: poses em Swift (`DepthPoseSolver`, sem a fotogrametria da
    /// Apple, que exige LiDAR, e sem o COLMAP, que só existe no Mac), fusão TSDF em Metal e textura.
    /// Salva o modelo como OBJ texturizado e mostra o tempo de cada etapa.
    private func startHybridPrototype(_ project: ScanProject) {
        errorMessage = nil
        log.removeAll()
        fraction = 0
        stage = nil
        remaining = nil
        MeshArchive.delete(in: library.modelFolder(for: project))
        let images = PhotogrammetryEngine.imageURLs(in: library.imagesFolder(for: project))
        var settings = HybridSettings()
        settings.keepTopHeight = hybridHeadOnly ? 0.28 : nil
        // Mesmo volume do Mac (4 milhões de voxels, ~48 MB na GPU): o teste no iPhone 17 não teve
        // problema de memória e a malha fica com o mesmo detalhe. O atlas é o mesmo do Mac.
        settings.texture.maxAtlasSide = 4096
        let textureFolder = FileManager.default.temporaryDirectory.appendingPathComponent("hibrido-\(UUID().uuidString)")
        let (stream, continuation) = AsyncStream<(Double, String)>.makeStream()
        let work = Task.detached(priority: .userInitiated) { () async throws -> HybridResult in
            defer { continuation.finish() }
            return try await HybridReconstruction.run(
                images: images, name: "modelo", settings: settings,
                solver: { _, _, foreground in
                    try DepthPoseSolver.solve(foreground: foreground, progress: { f, s in
                        continuation.yield((0.08 + 0.45 * f, s))
                    })
                },
                textureFolder: textureFolder) { f, s in continuation.yield((f, s)) }
        }
        job = Task {
            let progress = Task { for await (f, s) in stream { fraction = f; stage = s } }
            do {
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                progress.cancel()
                let current = library.projects.first { $0.id == project.id } ?? project
                _ = try library.storeTexturedMesh(result.mesh, in: current)
                let lines = ["Neste aparelho (\(UIDevice.current.name))"] + result.report.timingLines + [""]
                    + result.report.summary.split(separator: "\n").map(String.init) + result.report.messages
                presentHybridReport(lines, for: current)
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
            try? FileManager.default.removeItem(at: textureFolder)
            job = nil
        }
    }

    /// - Parameter hybrid: pede ao Mac o protótipo híbrido em vez da fotogrametria da Apple.
    private func start(_ project: ScanProject, remote: Bool, hybrid: Bool = false) {
        errorMessage = nil
        log.removeAll()
        fraction = 0
        stage = nil
        let images = library.imagesFolder(for: project)
        let output = library.modelFolder(for: project).appendingPathComponent("modelo.usdz")
        try? FileManager.default.createDirectory(at: library.modelFolder(for: project), withIntermediateDirectories: true)
        // Modelo novo: a versão editada do anterior não vale mais
        MeshArchive.delete(in: library.modelFolder(for: project))
        var request = ReconstructionRequest(mode: project.mode,
                                            quality: remote ? .full : .reduced,
                                            highFeatureSensitivity: highSensitivity)
        if hybrid {
            request.engine = .hybrid
            request.hybridHeadOnly = hybridHeadOnly
            if macLink.canChooseHybridPoses { request.hybridPoses = hybridMacPoses }
        }
        let stream = remote
            ? macLink.reconstructRemotely(projectID: project.id, name: project.name, createdAt: project.createdAt,
                                          imagesFolder: images, outputURL: output, request: request)
            : PhotogrammetryEngine.reconstruct(imagesFolder: images, outputURL: output, request: request)

        job = Task {
            do {
                for try await event in stream {
                    switch event {
                    case .progress(let f, let s, let r):
                        if f >= 0 { fraction = f }
                        if let s { stage = s }
                        remaining = r
                    case .message(let m):
                        log.append(m)
                    case .completed(let url):
                        var p = project
                        p.modelFile = url.lastPathComponent
                        library.save(p)
                        if hybrid {
                            // Tempos e números vieram nas mensagens do Mac
                            let times = log.filter { $0.hasPrefix("Tempo – ") }.map { String($0.dropFirst(8)) }
                            let rest = log.filter { !$0.hasPrefix("Tempo – ") }
                            presentHybridReport(["No Mac (\(macLink.connectedName ?? "Studio"))"] + times + [""] + rest, for: p)
                        }
                    }
                }
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
            job = nil
        }
    }
}

/// Alerta para renomear um projeto. O novo nome também é enviado ao Mac, se conectado.
struct RenameProjectAlert: ViewModifier {
    @Binding var project: ScanProject?
    @Environment(ScanLibrary.self) private var library
    @Environment(MacLinkClient.self) private var macLink
    @State private var text = ""

    func body(content: Content) -> some View {
        content
            .alert("Renomear", isPresented: Binding(get: { project != nil }, set: { if !$0 { project = nil } })) {
                TextField("Nome", text: $text)
                Button("Cancelar", role: .cancel) { project = nil }
                Button("Salvar") {
                    if let project {
                        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        library.rename(project, to: name)
                        if !name.isEmpty { macLink.rename(projectID: project.id, to: name) }
                    }
                    project = nil
                }
            } message: {
                if let project { Text(project.details) }
            }
            .onChange(of: project?.id) { text = project?.name ?? "" }
    }
}

extension View {
    func renameProjectAlert(_ project: Binding<ScanProject?>) -> some View {
        modifier(RenameProjectAlert(project: project))
    }
}

/// Linhas do relatório do protótipo híbrido (para a folha mostrada ao terminar).
struct HybridReportText: Identifiable {
    let id = UUID()
    var lines: [String]
}
