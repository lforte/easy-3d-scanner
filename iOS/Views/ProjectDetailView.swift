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
    /// As fotos trazem mapa de profundidade (TrueDepth): habilita a reconstrução local por profundidade.
    @State private var hasDepthPhotos = false
    /// Método escolhido para processar o TrueDepth neste aparelho.
    @AppStorage("depthReconstructionMethod") private var depthMethod = DepthReconstructionMethod.reprojection
    /// Só a parte de cima (cabeça) ou o objeto inteiro.
    @AppStorage("depthReconstructionHeadOnly") private var headOnly = true
    @State private var report: ReconstructionReport?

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
                if project.hasModel, ReconstructionReport.exists(in: library.modelFolder(for: project)) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Relatório", systemImage: "stopwatch") {
                            report = ReconstructionReport(modelFolder: library.modelFolder(for: project))
                        }
                    }
                }
            }
        }
        .renameProjectAlert($renaming)
        .task(id: projectID) {
            // Verifica fora da thread principal se as fotos trazem profundidade
            guard let project, project.mode == .trueDepth else { return }
            let images = PhotogrammetryEngine.imageURLs(in: library.imagesFolder(for: project))
            hasDepthPhotos = await Task.detached(priority: .utility) {
                images.count >= 3 && images.prefix(12).contains { CaptureFrameIO.depthData(from: $0) != nil }
            }.value
        }
        .sheet(item: $report) { ReconstructionReportView(report: $0) }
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
                if hasDepthPhotos {
                    Section {
                        Toggle("Só a cabeça (ignora o tronco)", isOn: $headOnly)
                    } footer: {
                        Text("Vale para o iPhone e para o Mac. Desligue para escanear um objeto ou o busto inteiro.")
                    }
                    depthSection(project)
                }
                Section(hasDepthPhotos ? "No Mac (qualidade máxima)" : "Gerar modelo 3D") {
                    if !hasDepthPhotos {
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

    /// TrueDepth neste aparelho: escolha do método e do que reconstruir.
    private func depthSection(_ project: ScanProject) -> some View {
        Section("Neste aparelho (rápido)") {
            Picker("Método", selection: $depthMethod) {
                ForEach(DepthReconstructionMethod.allCases) { method in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(method.title)
                        Text(method.explanation).font(.footnote).foregroundStyle(.secondary)
                    }
                    .tag(method)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Button {
                startDepthReconstruction(project)
            } label: {
                Label("Processar neste aparelho", systemImage: "iphone")
            }
        }
    }

    /// Reconstrói no próprio aparelho com a profundidade TrueDepth, salva o modelo como OBJ texturizado
    /// e mostra o tempo de cada etapa.
    private func startDepthReconstruction(_ project: ScanProject) {
        errorMessage = nil
        log.removeAll()
        fraction = 0
        stage = nil
        remaining = nil
        let folder = library.modelFolder(for: project)
        // Modelo novo: a versão editada do anterior não vale mais
        MeshArchive.delete(in: folder)
        ReconstructionReport.delete(in: folder)
        let images = PhotogrammetryEngine.imageURLs(in: library.imagesFolder(for: project))
        let method = depthMethod, headOnly = headOnly
        let textureFolder = FileManager.default.temporaryDirectory.appendingPathComponent("textura-\(UUID().uuidString)")
        let (stream, continuation) = AsyncStream<(Double, String)>.makeStream()
        let work = Task.detached(priority: .userInitiated) { () throws -> DepthReconstructionMethod.Output in
            defer { continuation.finish() }
            return try method.reconstruct(images: images, headOnly: headOnly, textureFolder: textureFolder) { f, s in
                continuation.yield((f, s))
            }
        }
        job = Task {
            let updates = Task { for await (f, s) in stream { fraction = f; stage = s } }
            do {
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                updates.cancel()
                let current = library.projects.first { $0.id == project.id } ?? project
                _ = try library.storeTexturedMesh(result.mesh, in: current)
                let newReport = ReconstructionReport(lines: ["Método: \(method.title)"] + result.report)
                newReport.save(in: folder)
                report = newReport
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
            try? FileManager.default.removeItem(at: textureFolder)
            job = nil
        }
    }

    private func start(_ project: ScanProject, remote: Bool) {
        errorMessage = nil
        log.removeAll()
        fraction = 0
        stage = nil
        let images = library.imagesFolder(for: project)
        let output = library.modelFolder(for: project).appendingPathComponent("modelo.usdz")
        try? FileManager.default.createDirectory(at: library.modelFolder(for: project), withIntermediateDirectories: true)
        // Modelo novo: a versão editada do anterior não vale mais
        MeshArchive.delete(in: library.modelFolder(for: project))
        ReconstructionReport.delete(in: library.modelFolder(for: project))
        let request = ReconstructionRequest(mode: project.mode,
                                            quality: remote ? .full : .reduced,
                                            highFeatureSensitivity: highSensitivity,
                                            headOnly: hasDepthPhotos ? headOnly : nil)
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
