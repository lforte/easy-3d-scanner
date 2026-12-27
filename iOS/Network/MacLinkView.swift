import SwiftUI

/// Tela para conectar o iPhone/iPad ao Easy 3D Scanner Studio no Mac.
struct MacLinkView: View {
    @Environment(MacLinkClient.self) private var macLink
    @Environment(ScanLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Abra o **Easy 3D Scanner Studio** no Mac, na mesma rede Wi‑Fi, de preferência a de 5 GHz. As fotos são enviadas ao Mac, que faz a reconstrução em qualidade máxima e devolve o modelo pronto.")
                        .font(.callout)
                    Label(macLink.status, systemImage: macLink.isConnected ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                        .foregroundStyle(macLink.isConnected ? .green : .secondary)
                    if macLink.isConnected, let network = macLink.network {
                        Label(macLink.isPeerToPeer ? "Wi‑Fi direto com o Mac (sem roteador)" : network.title,
                              systemImage: network.isSlow && !macLink.isPeerToPeer ? "wifi.exclamationmark" : "wifi")
                            .font(.callout)
                            .foregroundStyle(network.isSlow && !macLink.isPeerToPeer ? .orange : .secondary)
                        if network.isSlow && !macLink.isPeerToPeer {
                            Text(LinkNetworkInfo.slowAdvice).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Macs encontrados") {
                    if macLink.discovered.isEmpty {
                        HStack {
                            ProgressView()
                            Text("Procurando…").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(macLink.discovered) { mac in
                        Button {
                            Task {
                                await macLink.connect(to: mac)
                                library.applyRemoteNames(await macLink.sync(library.syncInfo()))
                            }
                        } label: {
                            HStack {
                                Label(mac.name, systemImage: "desktopcomputer")
                                Spacer()
                                if macLink.connectedName == mac.name {
                                    Image(systemName: "checkmark").foregroundStyle(.green)
                                }
                            }
                        }
                    }
                }
                if macLink.isConnected {
                    Section {
                        NavigationLink {
                            RemoteJobsView()
                        } label: {
                            Label("Restaurar / sincronizar trabalhos do Mac", systemImage: "arrow.down.circle")
                        }
                        .disabled(!macLink.canRestore)
                    } footer: {
                        Text(macLink.canRestore
                             ? "Baixa para este aparelho os trabalhos guardados no Mac (fotos e modelo), ou completa os que estão faltando arquivos."
                             : "Atualize o Easy 3D Scanner Studio no Mac para restaurar trabalhos.")
                    }
                    Section {
                        Button("Desconectar", role: .destructive) { macLink.disconnect() }
                    }
                }
            }
            .navigationTitle("Processar no Mac")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("OK") { dismiss() } }
            }
        }
    }
}
