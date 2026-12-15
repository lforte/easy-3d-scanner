import SwiftUI

/// Tela inicial: escolha do modo de escaneamento e biblioteca de modelos.
struct HomeView: View {
    @Environment(ScanLibrary.self) private var library
    @Environment(MacLinkClient.self) private var macLink

    @State private var capturing: ScanProject?
    @State private var path: [ScanProject] = []
    @State private var showMacLink = false
    @State private var renaming: ScanProject?
    @State private var deleting: ScanProject?

    private let caps = DeviceCapabilities.current
    private let columns = [GridItem(.adaptive(minimum: 160), spacing: 12)]

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("Novo escaneamento")
                        .font(.title2.bold())
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(ScanMode.allCases) { mode in
                            ModeCard(mode: mode, reason: caps.unavailableReason(mode)) {
                                capturing = library.create(mode: mode)
                            }
                        }
                    }

                    if !library.projects.isEmpty {
                        Text("Meus modelos")
                            .font(.title2.bold())
                        LazyVStack(spacing: 8) {
                            ForEach(library.projects) { project in
                                NavigationLink(value: project) {
                                    ProjectRow(project: project)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("Renomear", systemImage: "pencil") { renaming = project }
                                    Button("Apagar…", systemImage: "trash", role: .destructive) {
                                        deleting = project
                                    }
                                }
                            }
                        }
                    }
                }
                .padding()
            }
            .tituloDaVersao()
            .renameProjectAlert($renaming)
            .refreshable { await syncWithMac() }
            // Ao voltar para a lista, sincroniza com o Mac (nomes alterados lá aparecem aqui)
            .task(id: path.isEmpty && macLink.isConnected) {
                if path.isEmpty && macLink.isConnected { await syncWithMac() }
            }
            .confirmationDialog(deleting.map { "Apagar \"\($0.name)\"?" } ?? "",
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { project in
                Button("Apagar o projeto e todos os arquivos", role: .destructive) { library.delete(project) }
                if project.hasModel && library.size(of: library.imagesFolder(for: project)) > 0 {
                    Button("Apagar só o modelo 3D (manter as fotos)") { library.deleteModel(of: project) }
                    Button("Apagar só as fotos (manter o modelo 3D)") { library.deletePhotos(of: project) }
                }
                Button("Cancelar", role: .cancel) {}
            } message: { project in
                let photos = ByteCountFormatter.string(fromByteCount: library.size(of: library.imagesFolder(for: project)), countStyle: .file)
                let total = ByteCountFormatter.string(fromByteCount: library.size(of: library.folder(for: project)), countStyle: .file)
                Text("O projeto ocupa \(total) neste aparelho (fotos: \(photos)). Apagar tudo remove fotos, modelo e arquivos exportados, sem como desfazer. A cópia no Mac não é afetada.")
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showMacLink = true
                    } label: {
                        Label("Mac", systemImage: macLink.isConnected ? "macbook.and.iphone" : "macbook")
                    }
                    .tint(macLink.isConnected ? .green : .accentColor)
                }
            }
            .navigationDestination(for: ScanProject.self) { project in
                ProjectDetailView(projectID: project.id)
            }
            .sheet(isPresented: $showMacLink) {
                MacLinkView()
            }
            .fullScreenCover(item: $capturing) { project in
                CaptureContainerView(project: project) { result in
                    capturing = nil
                    if let result {
                        path = [result]
                    } else {
                        library.discardIfEmpty(project)
                    }
                }
            }
        }
    }
}

/// Cartão de seleção de modo.
private struct ModeCard: View {
    let mode: ScanMode
    let reason: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: mode.systemImage)
                    .font(.system(size: 30))
                    .foregroundStyle(.tint)
                Text(mode.title).font(.headline)
                Text(reason ?? mode.subtitle)
                    .font(.caption)
                    .foregroundStyle(reason == nil ? Color.secondary : Color.orange)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
            .padding()
            .background(.background.secondary, in: .rect(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .disabled(reason != nil)
        .opacity(reason == nil ? 1 : 0.55)
    }
}

extension HomeView {
    fileprivate func syncWithMac() async {
        library.applyRemoteNames(await macLink.sync(library.syncInfo()))
    }
}

/// Linha da biblioteca.
private struct ProjectRow: View {
    let project: ScanProject

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: project.mode.systemImage)
                .font(.title2)
                .frame(width: 44, height: 44)
                .background(.tint.opacity(0.15), in: .rect(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).font(.headline)
                Text(project.details).font(.caption2).foregroundStyle(.secondary)
                Text(project.hasModel ? "Modelo pronto" : "\(project.imageCount) fotos • aguardando processamento")
                    .font(.caption)
                    .foregroundStyle(project.hasModel ? Color.green : Color.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(.background.secondary, in: .rect(cornerRadius: 14))
    }
}

// Branch de teste: identifica esta versão na tela inicial para não confundir com as outras
extension View {
    @ViewBuilder func tituloDaVersao() -> some View {
        if #available(iOS 26.0, *) {
            self.navigationTitle("Easy 3d Scanner").navigationSubtitle("Filtro de Profundidade")
        } else {
            self.navigationTitle("Easy 3d Scanner - Filtro de Profundidade")
        }
    }
}
