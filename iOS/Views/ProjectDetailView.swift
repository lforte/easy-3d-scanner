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
    /// Se as fotos têm mapa de profundidade (`nil` = ainda verificando).
    @State private var hasDepthPhotos: Bool?
    /// Algoritmo da reconstrução local por profundidade (lembrado entre sessões para comparar)
    @AppStorage("depthFusionAlgorithm") private var depthAlgorithm: DepthFusionAlgorithm = .easy3D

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
            }
        }
        .renameProjectAlert($renaming)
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
                        if caps.supportsOnDeviceReconstruction {
                            start(project, remote: false)
                        } else {
                            startDepthFusion(project)
                        }
                    } label: {
                        Label("Processar neste aparelho", systemImage: "iphone")
                    }
                    .disabled(!caps.supportsOnDeviceReconstruction && hasDepthPhotos != true)
                    if !caps.supportsOnDeviceReconstruction {
                        switch hasDepthPhotos {
                        case true?:
                            if DepthFusionAlgorithm.available.count > 1 {
                                Picker("Algoritmo", selection: $depthAlgorithm) {
                                    ForEach(DepthFusionAlgorithm.available) { Text($0.title).tag($0) }
                                }
                                Text(depthAlgorithm.detail)
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Text("Sem LiDAR, o modelo é montado pela profundidade TrueDepth das fotos (sem textura, com cor por vértice). Para máxima qualidade, use o Mac.")
                                .font(.footnote).foregroundStyle(.secondary)
                            if !DepthFusionEngine.isOptimizedBuild {
                                Label(DepthFusionEngine.unoptimizedWarning, systemImage: "exclamationmark.triangle.fill")
                                    .font(.footnote).foregroundStyle(.orange)
                            }
                        case false?:
                            Text("Estas fotos não têm profundidade. Sem LiDAR, só fotos do modo TrueDepth podem ser processadas no aparelho. Use o Mac.")
                                .font(.footnote).foregroundStyle(.secondary)
                        case nil:
                            EmptyView()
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
        .task(id: "\(project.id)-\(project.imageCount)") {
            // Sem LiDAR: verifica (fora da thread principal) se as fotos trazem profundidade
            guard !caps.supportsOnDeviceReconstruction else { return }
            let folder = library.imagesFolder(for: project)
            hasDepthPhotos = await Task.detached(priority: .utility) {
                DepthFusionEngine.hasDepthPhotos(in: folder)
            }.value
        }
    }

    /// Reconstrução local sem LiDAR: fusão das profundidades TrueDepth (algoritmo escolhido no seletor).
    /// A malha vai para o projeto como PLY (`storeMesh`) e o `ModelScreen` a abre.
    private func startDepthFusion(_ project: ScanProject) {
        errorMessage = nil
        log.removeAll()
        fraction = 0
        stage = nil
        remaining = nil
        // Modelo novo: a versão editada do anterior não vale mais
        MeshArchive.delete(in: library.modelFolder(for: project))
        let stream = DepthFusionEngine.reconstruct(imagesFolder: library.imagesFolder(for: project), name: "modelo",
                                                    algorithm: depthAlgorithm)

        job = Task {
            do {
                for try await event in stream {
                    switch event {
                    case .progress(let f, let s):
                        fraction = f
                        stage = s
                    case .message(let m):
                        log.append(m)
                    case .completed(let mesh):
                        let current = library.projects.first { $0.id == project.id } ?? project
                        _ = try library.storeMesh(mesh, in: current)
                    }
                }
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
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
        let request = ReconstructionRequest(mode: project.mode,
                                            quality: remote ? .full : .reduced,
                                            highFeatureSensitivity: highSensitivity)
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
