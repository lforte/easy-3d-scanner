import SwiftUI
import SceneKit
import QuickLook

/// Visualizador 3D do modelo, com ferramentas de limpeza e exportação.
struct ModelScreen: View {
    @Environment(ScanLibrary.self) private var library
    let project: ScanProject
    let modelURL: URL

    @State private var original: ScanMesh?
    @State private var mesh: ScanMesh?
    @State private var scene: SCNScene?
    @State private var floorCut: Float = 0
    @State private var showExport = false
    @State private var arPreviewURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let scene {
                    SceneView(scene: scene, options: [.allowsCameraControl, .autoenablesDefaultLighting])
                        .background(Color(.secondarySystemBackground))
                } else if let errorMessage {
                    ContentUnavailableView("Erro ao abrir", systemImage: "exclamationmark.triangle", description: Text(errorMessage))
                } else {
                    ProgressView("Carregando modelo…")
                }
            }
            if let mesh { toolbar(mesh) }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if modelURL.pathExtension.lowercased() == "usdz" {
                    Button("AR", systemImage: "arkit") { arPreviewURL = modelURL }
                }
                Button("Exportar", systemImage: "square.and.arrow.up") { showExport = true }
                    .disabled(mesh == nil)
            }
        }
        .quickLookPreview($arPreviewURL)
        .sheet(isPresented: $showExport) {
            if let mesh {
                ExportSheet(mesh: mesh, directory: library.exportsFolder(for: project))
            }
        }
        .task { await load() }
    }

    private func toolbar(_ mesh: ScanMesh) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let s = mesh.size * 100
            Text(String(format: "%.1f × %.1f × %.1f cm  •  %d vértices  •  %d faces",
                        s.x, s.y, s.z, mesh.positions.count, mesh.triangles.count))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            HStack {
                Text("Cortar base").font(.caption)
                Slider(value: $floorCut, in: 0...0.2) { editing in
                    if !editing { applyEdits() }
                }
                Text("\(Int(floorCut * 100)) cm").font(.caption.monospacedDigit()).frame(width: 44)
            }
            HStack {
                Button("Remover fragmentos", systemImage: "scissors") {
                    update(mesh.largestConnectedComponent())
                }
                Spacer()
                Button("Desfazer", systemImage: "arrow.uturn.backward") {
                    floorCut = 0
                    if let original { update(original) }
                }
            }
            .buttonStyle(.bordered)
            .font(.footnote)
        }
        .padding()
        .background(.bar)
    }

    private func load() async {
        let url = modelURL
        let textureDir = library.modelFolder(for: project)
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                let mesh = try MeshLoader.load(url: url, textureDirectory: textureDir)
                // Capturado com o tapete: escala real, Y para cima e tapete/piso removidos
                if let alignment = MatAlignment.load(forModel: url) { return mesh.aligned(by: alignment) }
                return mesh
            }.value
            original = loaded
            update(loaded)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func applyEdits() {
        guard let original else { return }
        let base = original.bounds.min.y
        update(floorCut > 0 ? original.removingGeometry(below: base + floorCut) : original)
    }

    private func update(_ newMesh: ScanMesh) {
        mesh = newMesh
        scene = ScanMeshScene.makeScene(for: newMesh)
    }
}

/// Folha de exportação para os formatos suportados.
struct ExportSheet: View {
    let mesh: ScanMesh
    let directory: URL
    @Environment(\.dismiss) private var dismiss

    @State private var exporting: ExportFormat?
    @State private var exported: [ExportFormat: URL] = [:]
    @State private var errorMessage: String?
    @AppStorage("exportUnit") private var unit: LengthUnit = .meters

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
                Section {
                    Picker("Unidade do OBJ e do PLY", selection: $unit) {
                        ForEach(LengthUnit.allCases) { Text($0.title).tag($0) }
                    }
                } footer: {
                    Text("OBJ e PLY não guardam a unidade no arquivo. Use milímetros para fatiadores e metros para Blender, Unity e AR. STL e 3MF são sempre em milímetros.")
                }
                .onChange(of: unit) {
                    // Arquivos já gerados ficaram na unidade antiga
                    for f in ExportFormat.allCases where f.usesSelectableUnit { exported[f] = nil }
                }
                ForEach(ExportFormat.allCases) { format in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(format.displayName).font(.headline)
                            Text(format.summary).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let url = exported[format] {
                            ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                        } else if exporting == format {
                            ProgressView()
                        } else {
                            Button("Gerar") { export(format) }
                                .buttonStyle(.bordered)
                                .disabled(exporting != nil || (format.requiresTriangles && mesh.isPointCloud))
                        }
                    }
                }
            }
            .navigationTitle("Exportar")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("OK") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func export(_ format: ExportFormat) {
        exporting = format
        errorMessage = nil
        let mesh = mesh, directory = directory
        let options = ExportOptions(unitlessUnit: unit)
        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try MeshExporter.export(mesh, format: format, to: directory, options: options)
                }.value
                exported[format] = url
            } catch {
                errorMessage = error.localizedDescription
            }
            exporting = nil
        }
    }
}
