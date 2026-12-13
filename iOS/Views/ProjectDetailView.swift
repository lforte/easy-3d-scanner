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
    /// As fotos trazem mapa de profundidade (TrueDepth): habilita a pipeline em teste.
    @State private var hasDepthPhotos = false
    /// Pipeline em teste: alinha só a parte de cima (cabeça) ou o objeto inteiro.
    @AppStorage("scannerPipelineHeadOnly") private var pipelineHeadOnly = true
    /// Resultado da pipeline em teste (tempos por etapa), mostrado numa folha ao terminar.
    @State private var pipelineOutcome: PipelineOutcome?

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
        .sheet(item: $pipelineOutcome) { PipelineTimesView(outcome: $0) }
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
                        startScannerPipeline(project)
                    } label: {
                        Label("Pipeline 3D Scanner neste aparelho", systemImage: "testtube.2")
                    }
                    .disabled(!hasDepthPhotos)
                    Toggle("Só a cabeça (ignora o tronco)", isOn: $pipelineHeadOnly)
                    Text(hasDepthPhotos
                         ? "Protótipo: pontos de interesse (ORB) + ICP + grafo de poses + TSDF + textura, como o 3D Scanner App. Não muda o processamento no Mac."
                         : "Precisa de fotos com profundidade (modo TrueDepth).")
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

    /// Pipeline em teste (estilo 3D Scanner App) no próprio aparelho. Salva o modelo como OBJ texturizado.
    private func startScannerPipeline(_ project: ScanProject) {
        errorMessage = nil
        log.removeAll()
        fraction = 0
        stage = nil
        remaining = nil
        MeshArchive.delete(in: library.modelFolder(for: project))
        let images = PhotogrammetryEngine.imageURLs(in: library.imagesFolder(for: project))
        var settings = ScannerPipelineSettings()
        settings.keepTopHeight = pipelineHeadOnly ? 0.28 : nil
        // Atlas menor no aparelho (memória)
        settings.texture.maxAtlasSide = 4096
        let textureFolder = FileManager.default.temporaryDirectory.appendingPathComponent("pipeline-\(UUID().uuidString)")
        let (stream, continuation) = AsyncStream<(Double, String)>.makeStream()
        let started = Date()
        let work = Task.detached(priority: .userInitiated) { () throws -> ScannerPipelineResult in
            defer { continuation.finish() }
            return try ScannerPipeline.run(images: images, name: "modelo", settings: settings, textureFolder: textureFolder) { f, s in
                continuation.yield((f, s))
            }
        }
        job = Task {
            let progress = Task { for await (f, s) in stream { fraction = f; stage = s } }
            do {
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                progress.cancel()
                log.append(contentsOf: result.report.summary.split(separator: "\n").map(String.init))
                log.append(contentsOf: result.report.messages)
                let saving = Date()
                let current = library.projects.first { $0.id == project.id } ?? project
                _ = try library.storeTexturedMesh(result.mesh, in: current)
                // Tempos por etapa (para comparar iPhone × Mac): folha na tela e arquivo na pasta do modelo
                let outcome = PipelineOutcome(report: result.report, saveSeconds: Date().timeIntervalSince(saving),
                                              wallSeconds: Date().timeIntervalSince(started), device: PipelineOutcome.hardwareModel)
                try? outcome.text.write(to: library.modelFolder(for: current).appendingPathComponent("tempos_pipeline.txt"),
                                        atomically: true, encoding: .utf8)
                pipelineOutcome = outcome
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

/// Tempos de uma execução da pipeline em teste.
struct PipelineOutcome: Identifiable {
    let id = UUID()
    var report: ScannerPipelineReport
    var saveSeconds: Double
    /// Do toque no botão até o modelo salvo.
    var wallSeconds: Double
    var device: String

    /// Identificador do modelo (ex.: "iPhone18,1"), para comparar aparelhos.
    static var hardwareModel: String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return machine.isEmpty ? UIDevice.current.model : machine
    }

    var text: String {
        var lines = ["Aparelho: \(device)"]
        for t in report.stageTimes { lines.append(String(format: "%@: %.2f s", t.stage, t.seconds)) }
        lines.append(String(format: "Salvar o modelo: %.2f s", saveSeconds))
        lines.append(String(format: "Total: %.1f s", wallSeconds))
        lines.append("")
        lines.append(report.summary)
        lines += report.messages
        return lines.joined(separator: "\n")
    }
}

/// Folha com o tempo total e por etapa da pipeline em teste.
struct PipelineTimesView: View {
    let outcome: PipelineOutcome
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Total", value: seconds(outcome.wallSeconds))
                        .font(.title3.bold())
                    LabeledContent("Aparelho", value: outcome.device)
                    LabeledContent("Fotos alinhadas", value: "\(outcome.report.registeredFrames) de \(outcome.report.frameCount)")
                }
                Section("Tempo por etapa") {
                    ForEach(outcome.report.stageTimes.indices, id: \.self) { i in
                        LabeledContent(outcome.report.stageTimes[i].stage, value: seconds(outcome.report.stageTimes[i].seconds))
                    }
                    LabeledContent("Salvar o modelo", value: seconds(outcome.saveSeconds))
                }
                Section("Detalhes") {
                    ForEach(Array((outcome.report.summary.split(separator: "\n").filter { !$0.hasPrefix("  ") && !$0.hasPrefix("Total") }.map(String.init)
                                   + outcome.report.messages).enumerated()), id: \.offset) {
                        Text($0.element).font(.footnote)
                    }
                }
            }
            .navigationTitle("Pipeline 3D Scanner")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ShareLink(item: outcome.text) { Label("Compartilhar", systemImage: "square.and.arrow.up") }
                }
                ToolbarItem(placement: .confirmationAction) { Button("OK") { dismiss() } }
            }
        }
    }

    private func seconds(_ s: Double) -> String { String(format: "%.1f s", s) }
}
