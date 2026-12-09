import SwiftUI

/// Tela inicial: escolha do modo de escaneamento e biblioteca de modelos.
struct HomeView: View {
    @Environment(ScanLibrary.self) private var library
    @Environment(MacLinkClient.self) private var macLink

    @State private var capturing: ScanProject?
    @State private var path: [ScanProject] = []
    @State private var showMacLink = false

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
                                    Button("Apagar", systemImage: "trash", role: .destructive) {
                                        library.delete(project)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Easy 3D Scanner")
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
