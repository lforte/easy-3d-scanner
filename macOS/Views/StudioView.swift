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

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("Conexão") {
                    Label(server.statusMessage, systemImage: server.isListening ? "dot.radiowaves.left.and.right" : "wifi.exclamationmark")
                        .font(.callout)
                    ForEach(server.connectedDevices, id: \.self) { Label($0, systemImage: "iphone") }
                }
                Section("Trabalhos") {
                    if server.jobs.isEmpty {
                        Text("Nenhum trabalho ainda").foregroundStyle(.secondary)
                    }
                    ForEach(server.jobs) { job in
                        JobRow(job: job).tag(job.id)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 280, ideal: 320)
            .toolbar {
                ToolbarItem {
                    Button("Processar pasta…", systemImage: "folder.badge.plus") { showFolderPicker = true }
                }
            }
        } detail: {
            if let job = server.jobs.first(where: { $0.id == selection }) {
                JobDetailView(job: job)
            } else {
                localPanel
            }
        }
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                server.processLocalFolder(url, mode: localMode, quality: localQuality, highSensitivity: highSensitivity)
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

private struct JobRow: View {
    let job: StudioJob
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(job.name).font(.headline)
            Text("\(job.source) • \(job.receivedImages) fotos").font(.caption).foregroundStyle(.secondary)
            if job.isRunning {
                ProgressView(value: max(0, min(1, job.fraction))) { Text(job.stage).font(.caption2) }
            } else {
                Text(job.stage).font(.caption).foregroundStyle(job.errorMessage == nil ? Color.secondary : Color.red)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Detalhe do trabalho: progresso, visualização 3D e exportação.
private struct JobDetailView: View {
    let job: StudioJob
    @State private var mesh: ScanMesh?
    @State private var scene: SCNScene?
    @State private var exportMessage: String?
    @AppStorage("exportUnit") private var unit: LengthUnit = .meters

    var body: some View {
        VStack(spacing: 0) {
            if let scene {
                SceneView(scene: scene, options: [.allowsCameraControl, .autoenablesDefaultLighting])
            } else if job.isRunning {
                VStack(spacing: 12) {
                    ProgressView(value: max(0, min(1, job.fraction))).frame(maxWidth: 400)
                    Text(job.stage)
                    if let r = job.remaining, r > 0 {
                        Text("Tempo restante: \(Duration.seconds(r).formatted(.units(allowed: [.hours, .minutes, .seconds])))")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = job.errorMessage {
                ContentUnavailableView("Falhou", systemImage: "exclamationmark.triangle", description: Text(error))
            } else {
                ContentUnavailableView("Aguardando", systemImage: "hourglass")
            }

            if let mesh {
                HStack {
                    let s = mesh.size * 100
                    Text(String(format: "%.1f × %.1f × %.1f cm • %d faces", s.x, s.y, s.z, mesh.triangles.count))
                        .font(.caption.monospacedDigit())
                    Spacer()
                    if let exportMessage { Text(exportMessage).font(.caption).foregroundStyle(.secondary) }
                    Picker("OBJ/PLY em", selection: $unit) {
                        ForEach(LengthUnit.allCases) { Text($0.title).tag($0) }
                    }
                    .help("OBJ e PLY não guardam a unidade no arquivo. Milímetros para fatiadores; metros para Blender, Unity e AR.")
                    .fixedSize()
                    Menu("Exportar") {
                        ForEach(ExportFormat.allCases) { format in
                            Button(format.displayName) { export(mesh, format: format) }
                        }
                    }
                    .fixedSize()
                    if let url = job.outputURL {
                        Button("Mostrar no Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                }
                .padding()
                .background(.bar)
            }
        }
        .navigationTitle(job.name)
        .task(id: job.outputURL) { await load() }
    }

    private func load() async {
        guard let url = job.outputURL else { return }
        let dir = job.folder
        if let loaded = try? await Task.detached(priority: .userInitiated, operation: {
            let mesh = try MeshLoader.load(url: url, textureDirectory: dir)
            // Capturado com o tapete: escala real, Y para cima e tapete/piso removidos
            if let alignment = MatAlignment.load(forModel: url) { return mesh.aligned(by: alignment) }
            return mesh
        }).value {
            mesh = loaded
            scene = ScanMeshScene.makeScene(for: loaded)
        }
    }

    private func export(_ mesh: ScanMesh, format: ExportFormat) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Exportar aqui"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        exportMessage = "Exportando…"
        let options = ExportOptions(unitlessUnit: unit)
        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try MeshExporter.export(mesh, format: format, to: dir, options: options)
                }.value
                exportMessage = "Salvo: \(url.lastPathComponent)"
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                exportMessage = error.localizedDescription
            }
        }
    }
}
