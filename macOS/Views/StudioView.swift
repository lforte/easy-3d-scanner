import SwiftUI
import SceneKit
import UniformTypeIdentifiers
import AppKit

/// Janela principal do Studio: status da conexão, fila de trabalhos e visualização/exportação.
struct StudioView: View {
    @Environment(StudioServer.self) private var server
    @State private var selection: StudioJob.ID?
    @State private var showFolderPicker = false
    @State private var localMode: ScanMode = .photogrammetry
    @State private var localQuality: ReconstructionQuality = .full
    @State private var highSensitivity = false
    /// TrueDepth: usa só a cabeça de cada foto (ver `HeadMask`).
    @State private var headOnly = true
    /// Trabalho escolhido na lista enquanto há alterações não salvas (aguarda a resposta).
    @State private var pendingSelection: StudioJob.ID?
    @State private var askSave = false
    @State private var saveError: String?

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { selection }, set: { requestSelection($0) })) {
                Section("Conexão") {
                    Label(server.statusMessage, systemImage: server.isListening ? "dot.radiowaves.left.and.right" : "wifi.exclamationmark")
                        .font(.callout)
                    if let ghz = server.wifiGHz {
                        let network = LinkNetworkInfo(wifiGHz: ghz)
                        Label(network.title, systemImage: network.isSlow ? "wifi.exclamationmark" : "wifi")
                            .font(.callout)
                            .foregroundStyle(network.isSlow ? .orange : .secondary)
                            .help(network.isSlow ? LinkNetworkInfo.slowAdvice : "Faixa rápida para receber as fotos do iPhone.")
                    }
                    ForEach(server.connectedDevices, id: \.self) { Label($0, systemImage: "iphone") }
                }
                Section("Trabalhos") {
                    if server.jobs.isEmpty {
                        Text("Nenhum trabalho ainda").foregroundStyle(.secondary)
                    }
                    ForEach(server.jobs) { job in
                        JobRow(job: job).tag(job.id)
                            .contextMenu {
                                if job.canReprocess {
                                    Button("Reprocessar") { server.reprocess(job) }
                                }
                            }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 280, ideal: 320)
            .alert("Salvar as alterações em \"\(UnsavedEditsGuard.shared.jobName)\"?", isPresented: $askSave) {
                Button("Salvar") {
                    do {
                        try UnsavedEditsGuard.shared.editor?.save()
                        selection = pendingSelection
                    } catch { saveError = error.localizedDescription }
                }
                Button("Não salvar", role: .destructive) {
                    UnsavedEditsGuard.shared.editor?.discardUnsaved()
                    selection = pendingSelection
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Você editou o modelo e ainda não salvou. Se trocar de trabalho sem salvar, as edições serão perdidas.")
            }
            .alert("Não foi possível salvar", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                Button("OK") {}
            } message: { Text(saveError ?? "") }
            .toolbar {
                ToolbarItem {
                    Button("Processar pasta…", systemImage: "folder.badge.plus") { showFolderPicker = true }
                }
            }
        } detail: {
            if let job = server.jobs.first(where: { $0.id == selection }) {
                // .id: cada trabalho tem seu próprio estado (evita mensagem/modelo de outro trabalho)
                JobDetailView(job: job).id(job.id)
            } else {
                localPanel
            }
        }
        .task {
            // A faixa muda quando o Mac troca de rede
            while !Task.isCancelled {
                server.refreshNetwork()
                try? await Task.sleep(for: .seconds(20))
            }
        }
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                server.processLocalFolder(url, mode: localMode, quality: localQuality, highSensitivity: highSensitivity,
                                          headOnly: headOnly)
                selection = server.jobs.first?.id
            }
        }
    }

    private var localPanel: some View {
        Form {
            Section {
                Text("Easy 3D Scanner Studio").font(.largeTitle.bold())
                Text("Receba fotos do iPhone/iPad automaticamente pela rede, ou processe uma pasta de fotos deste Mac.")
                    .foregroundStyle(.secondary)
            }
            Section("Processamento local") {
                Picker("Tipo de captura", selection: $localMode) {
                    ForEach(ScanMode.allCases.filter(\.usesPhotogrammetry)) { Text($0.title).tag($0) }
                }
                Picker("Qualidade", selection: $localQuality) {
                    ForEach(ReconstructionQuality.allCases) { Text($0.title).tag($0) }
                }
                if localMode == .trueDepth {
                    Toggle("Só a cabeça (ignora o tronco)", isOn: $headOnly)
                }
                Toggle("Objeto liso / pouca textura", isOn: $highSensitivity)
                Button("Escolher pasta de fotos…") { showFolderPicker = true }
                if !PhotogrammetryEngine.isSupported {
                    Text("Este Mac não suporta fotogrametria (requer Apple Silicon ou GPU compatível).")
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

extension StudioView {
    /// Troca de trabalho, perguntando antes se há alterações não salvas no modelo aberto.
    fileprivate func requestSelection(_ new: StudioJob.ID?) {
        guard new != selection else { return }
        if UnsavedEditsGuard.shared.hasUnsavedChanges {
            pendingSelection = new
            askSave = true
        } else {
            selection = new
        }
    }
}

private struct JobRow: View {
    let job: StudioJob
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(job.name).font(.headline)
            // Informações extras: tipo de escaneamento, data/hora e origem
            Text("\(job.request.mode.title) • \(job.createdAt.formatted(date: .numeric, time: .shortened))")
                .font(.caption).foregroundStyle(.secondary)
            Text(job.imagesDeleted ? "\(job.source) • fotos apagadas" : "\(job.source) • \(job.receivedImages) fotos")
                .font(.caption).foregroundStyle(.secondary)
            if job.isRunning || job.isReceiving {
                ProgressView(value: job.progress.fraction) { Text(job.progress.stage ?? job.stage).font(.caption2) }
                    .transaction { $0.animation = nil }
            } else {
                Text(job.stage).font(.caption).foregroundStyle(job.errorMessage == nil ? Color.secondary : Color.red)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Detalhe do trabalho: progresso, visualização 3D, edição, exportação e gerenciamento.
private struct JobDetailView: View {
    @Environment(StudioServer.self) private var server
    let job: StudioJob
    @State private var editor: MeshEditor?
    @State private var exportMessage: String?
    @State private var confirmDelete = false
    @State private var confirmFreeSpace = false
    @State private var renaming = false
    @State private var newName = ""
    @AppStorage("exportUnit") private var unit: LengthUnit = .meters

    var body: some View {
        VStack(spacing: 0) {
            if let editor {
                InteractiveSceneView(editor: editor)
            } else if job.isRunning || job.isReceiving {
                ReconstructionProgressView(progress: job.progress)
                    .frame(maxWidth: 400)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = job.errorMessage {
                ContentUnavailableView {
                    Label("Falhou", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    if job.canReprocess {
                        Button("Reprocessar com as \(job.receivedImages) fotos do Mac") { server.reprocess(job) }
                    }
                }
            } else {
                ContentUnavailableView("Aguardando", systemImage: "hourglass")
            }

            if let editor {
                VStack(alignment: .leading, spacing: 10) {
                    MeshEditPanel(editor: editor) { revert() }
                    HStack {
                        if let exportMessage { Text(exportMessage).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                        Spacer()
                        Picker("OBJ/PLY em", selection: $unit) {
                            ForEach(LengthUnit.allCases) { Text($0.title).tag($0) }
                        }
                        .help("OBJ e PLY não guardam a unidade no arquivo. Milímetros para fatiadores; metros para Blender, Unity e AR.")
                        .fixedSize()
                        Menu("Exportar") {
                            ForEach(ExportFormat.allCases) { format in
                                // Exporta a malha já editada (cortes e partes excluídas)
                                Button(format.displayName) { export(editor.mesh, format: format) }
                            }
                        }
                        .fixedSize()
                        if let url = job.outputURL {
                            Button("Mostrar no Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        }
                    }
                }
                .padding()
                .background(.bar)
            }
        }
        .navigationTitle(job.name)
        .navigationSubtitle("\(job.request.mode.title) • \(job.createdAt.formatted(date: .numeric, time: .shortened))")
        .toolbar {
            ToolbarItemGroup {
                Button("Renomear", systemImage: "pencil") {
                    newName = job.name
                    renaming = true
                }
                .help("O novo nome vai para o iPhone na próxima vez que ele conectar")
                if job.canReprocess && job.outputURL != nil {
                    Button("Reprocessar", systemImage: "arrow.clockwise") { server.reprocess(job) }
                }
                if !job.imagesDeleted && job.outputURL != nil && job.receivedImages > 0 {
                    Button("Apagar fotos", systemImage: "rectangle.stack.badge.minus") { confirmFreeSpace = true }
                        .help("Apaga as fotos e mantém o modelo 3D, para liberar espaço")
                        .disabled(job.isRunning)
                }
                Button("Excluir trabalho", systemImage: "trash") { confirmDelete = true }
                    .disabled(job.isRunning)
            }
        }
        .confirmationDialog("Excluir \"\(job.name)\"?", isPresented: $confirmDelete) {
            Button("Excluir o trabalho e todos os arquivos", role: .destructive) {
                UnsavedEditsGuard.shared.editor = nil
                server.delete(job, keepFiles: false)
            }
            if job.outputURL != nil && !job.imagesDeleted {
                Button("Manter o trabalho e apagar só as fotos (\(sizeText))") { server.deleteImages(of: job) }
            }
            Button("Tirar da lista e manter os arquivos") { UnsavedEditsGuard.shared.editor = nil
                server.delete(job, keepFiles: true) }
        } message: {
            Text("Fotos e arquivos intermediários ocupam \(sizeText). Excluir tudo também apaga o modelo 3D guardado no Mac; arquivos já exportados não são afetados.")
        }
        .confirmationDialog("Apagar as fotos de \"\(job.name)\"?", isPresented: $confirmFreeSpace) {
            Button("Apagar fotos (\(sizeText))", role: .destructive) { server.deleteImages(of: job) }
        } message: {
            Text("O modelo 3D continua disponível para ver e exportar, mas não será possível reprocessar este trabalho.")
        }
        .task(id: job.outputURL) { await load() }
        .onChange(of: job.name) { UnsavedEditsGuard.shared.jobName = job.name }
        .alert("Renomear trabalho", isPresented: $renaming) {
            TextField("Nome", text: $newName)
            Button("Cancelar", role: .cancel) {}
            Button("Salvar") { server.rename(job, to: newName) }
        } message: {
            Text("\(job.request.mode.title) • \(job.createdAt.formatted(date: .numeric, time: .shortened))")
        }
    }

    private var sizeText: String {
        ByteCountFormatter.string(fromByteCount: job.imagesSize(), countStyle: .file)
    }

    private func load() async {
        guard let url = job.outputURL else {
            editor = nil
            return
        }
        let dir = job.folder
        if let loaded = try? await Task.detached(priority: .userInitiated, operation: {
            // Versão editada salva, se houver; senão o original já alinhado (tapete ou gravidade)
            try ScanMesh.loadForEditing(model: url, folder: dir)
        }).value {
            let newEditor = MeshEditor(mesh: loaded.mesh, saveFolder: dir, isEdited: loaded.isEdited)
            if !loaded.isEdited {
                newEditor.scaleNote = ScaleSource.note(model: url, mode: job.request.mode,
                                                       images: PhotogrammetryEngine.imageURLs(in: job.imagesFolder))
            }
            editor = newEditor
            UnsavedEditsGuard.shared.editor = newEditor
            UnsavedEditsGuard.shared.jobName = job.name
        }
    }

    /// Apaga a versão editada e volta ao modelo original.
    private func revert() {
        MeshArchive.delete(in: job.folder)
        editor = nil
        Task { await load() }
    }

    private func export(_ mesh: ScanMesh, format: ExportFormat) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Exportar aqui"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        exportMessage = "Exportando…"
        // Arquivos exportados com o nome do trabalho
        var renamed = mesh
        renamed.name = job.name
        let named = renamed
        let options = ExportOptions(unitlessUnit: unit)
        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try MeshExporter.export(named, format: format, to: dir, options: options)
                }.value
                exportMessage = "Salvo: \(url.lastPathComponent)"
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                exportMessage = error.localizedDescription
            }
        }
    }
}
