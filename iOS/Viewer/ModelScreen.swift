import SwiftUI
import SceneKit
import QuickLook

/// Visualizador 3D do modelo, com ferramentas de limpeza e exportação.
struct ModelScreen: View {
    @Environment(ScanLibrary.self) private var library
    let project: ScanProject
    let modelURL: URL

    @State private var editor: MeshEditor?
    @State private var showExport = false
    @State private var arPreviewURL: URL?
    @State private var errorMessage: String?
    @State private var confirmLeave = false
    @State private var saveError: String?
    @State private var confirmDeleteModel = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let editor {
                    InteractiveSceneView(editor: editor)
                } else if let errorMessage {
                    ContentUnavailableView("Erro ao abrir", systemImage: "exclamationmark.triangle", description: Text(errorMessage))
                } else {
                    ProgressView("Carregando modelo…")
                }
            }
            if let editor {
                MeshEditPanel(editor: editor) { revert() }
                    .padding()
                    .background(.bar)
            }
        }
        // Com alterações não salvas, o "voltar" pergunta antes de sair
        .navigationBarBackButtonHidden(editor?.isDirty == true)
        .toolbar {
            if editor?.isDirty == true {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Voltar", systemImage: "chevron.backward") { confirmLeave = true }
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if modelURL.pathExtension.lowercased() == "usdz" {
                    Button("AR", systemImage: "arkit") { arPreviewURL = modelURL }
                }
                Button("Exportar", systemImage: "square.and.arrow.up") { showExport = true }
                    .disabled(editor == nil)
                if hasPhotos {
                    Menu("Mais", systemImage: "ellipsis.circle") {
                        Button("Apagar modelo e reprocessar…", systemImage: "arrow.triangle.2.circlepath", role: .destructive) {
                            confirmDeleteModel = true
                        }
                    }
                }
            }
        }
        .quickLookPreview($arPreviewURL)
        .confirmationDialog("Apagar o modelo 3D?", isPresented: $confirmDeleteModel, titleVisibility: .visible) {
            Button("Apagar só o modelo (manter as fotos)", role: .destructive) {
                library.deleteModel(of: project)
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("As fotos continuam no aparelho: você pode processar de novo (aqui ou no Mac), trocar o algoritmo ou adicionar mais fotos antes. Os arquivos já exportados não são apagados.")
        }
        .confirmationDialog("Salvar as alterações no modelo?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Salvar") {
                do { try editor?.save(); dismiss() } catch { saveError = error.localizedDescription }
            }
            Button("Descartar alterações", role: .destructive) {
                editor?.discardUnsaved()
                dismiss()
            }
            Button("Continuar editando", role: .cancel) {}
        } message: {
            Text("Se sair sem salvar, as edições feitas desde o último salvamento serão perdidas.")
        }
        .alert("Não foi possível salvar", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK") {}
        } message: { Text(saveError ?? "") }
        .sheet(isPresented: $showExport) {
            if let editor {
                // Exporta a malha já editada (cortes e partes excluídas)
                ExportSheet(mesh: editor.mesh.renamed(project.name), directory: library.exportsFolder(for: project))
            }
        }
        .task { await load() }
    }

    private var hasPhotos: Bool {
        !PhotogrammetryEngine.imageURLs(in: library.imagesFolder(for: project)).isEmpty
    }

    private func load() async {
        let url = modelURL
        let folder = library.modelFolder(for: project)
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                // Versão editada salva, se houver; senão o original já alinhado (tapete ou gravidade)
                try ScanMesh.loadForEditing(model: url, folder: folder)
            }.value
            let new = MeshEditor(mesh: loaded.mesh, saveFolder: folder, isEdited: loaded.isEdited)
            // Um modelo editado pode ter tido a escala mudada à mão: não afirma de onde ela veio
            if !loaded.isEdited {
                new.scaleNote = ScaleSource.note(model: url, mode: project.mode,
                                                 images: PhotogrammetryEngine.imageURLs(in: library.imagesFolder(for: project)))
            }
            editor = new
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Apaga a versão editada e volta ao modelo original.
    private func revert() {
        MeshArchive.delete(in: library.modelFolder(for: project))
        editor = nil
        Task { await load() }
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
