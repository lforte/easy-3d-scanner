import SwiftUI

/// Lista os trabalhos guardados no Mac e baixa para este aparelho o que falta de cada um
/// (fotos e modelo). Serve para restaurar trabalhos depois de reinstalar o app ou trocar de
/// aparelho, e para completar projetos que só foram processados no Mac.
struct RemoteJobsView: View {
    @Environment(MacLinkClient.self) private var macLink
    @Environment(ScanLibrary.self) private var library

    @State private var jobs: [LinkRemoteJob]?
    @State private var errorMessage: String?
    /// Fotos ocupam muito espaço; sem elas o modelo vem, mas não dá para reprocessar no aparelho.
    @AppStorage("restoreIncludesPhotos") private var includePhotos = true
    @State private var downloading: UUID?
    @State private var progress: (done: Int, total: Int) = (0, 0)
    @State private var task: Task<Void, Never>?

    var body: some View {
        List {
            Section {
                Toggle("Incluir as fotos", isOn: $includePhotos)
            } footer: {
                Text("Com as fotos, o trabalho pode ser reprocessado ou receber mais fotos neste aparelho. Sem elas, só o modelo 3D é baixado.")
            }

            if let errorMessage {
                Section { Text(errorMessage).foregroundStyle(.red) }
            }

            if let jobs {
                if jobs.isEmpty {
                    ContentUnavailableView("Nenhum trabalho no Mac", systemImage: "tray")
                } else {
                    Section {
                        ForEach(jobs) { row($0) }
                    } header: {
                        Text("Trabalhos no Mac")
                    } footer: {
                        Text("Um modelo que já existe neste aparelho nunca é substituído: só o que falta é baixado.")
                    }
                }
            } else if errorMessage == nil {
                HStack {
                    ProgressView()
                    Text("Consultando o Mac…").foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Trabalhos no Mac")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Baixar tudo") { downloadAll() }
                    .disabled(downloading != nil || pending.isEmpty)
            }
        }
        .task { await load() }
        .refreshable { await load() }
        .onDisappear { task?.cancel() }
    }

    // MARK: - Linhas

    private func row(_ job: LinkRemoteJob) -> some View {
        let plan = library.restorePlan(for: job)
        let missing = missingFiles(job, plan)
        return HStack(spacing: 12) {
            Image(systemName: job.mode.systemImage)
                .font(.title3)
                .frame(width: 36, height: 36)
                .background(.tint.opacity(0.15), in: .rect(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(job.name).font(.headline)
                Text("\(job.mode.title) • \(job.createdAt.formatted(date: .numeric, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary)
                Text(status(job, plan, missing))
                    .font(.caption)
                    .foregroundStyle(missing.isEmpty ? Color.green : Color.secondary)
            }
            Spacer()
            if downloading == job.jobID {
                VStack {
                    ProgressView(value: Double(progress.done), total: Double(max(1, progress.total)))
                        .frame(width: 60)
                    Text("\(progress.done)/\(progress.total)").font(.caption2).monospacedDigit()
                }
            } else if !missing.isEmpty {
                Button(plan.project == nil ? "Restaurar" : "Completar") { download([job]) }
                    .buttonStyle(.bordered)
                    .disabled(downloading != nil)
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
    }

    private func status(_ job: LinkRemoteJob, _ plan: ScanLibrary.RestorePlan, _ missing: [String]) -> String {
        if missing.isEmpty {
            return plan.project == nil ? "Nada para baixar" : "Neste aparelho"
        }
        var parts: [String] = []
        let photos = includePhotos ? plan.missingImages.filter { !CaptureSidecars.isSidecar($0) }.count : 0
        if photos > 0 { parts.append("\(photos) fotos") }
        if !plan.missingModel.isEmpty { parts.append("modelo 3D") }
        let size = ByteCountFormatter.string(fromByteCount: estimatedBytes(job, plan), countStyle: .file)
        let what = parts.joined(separator: " + ")
        return (plan.project == nil ? "Só no Mac: " : "Falta: ") + what + " (\(size))"
    }

    // MARK: - Download

    private func missingFiles(_ job: LinkRemoteJob, _ plan: ScanLibrary.RestorePlan) -> [String] {
        (includePhotos ? plan.missingImages : []) + plan.missingModel
    }

    private func estimatedBytes(_ job: LinkRemoteJob, _ plan: ScanLibrary.RestorePlan) -> Int64 {
        var bytes = plan.missingModel.isEmpty ? 0 : job.modelBytes
        if includePhotos, !job.imageFiles.isEmpty {
            bytes += job.imageBytes * Int64(plan.missingImages.count) / Int64(job.imageFiles.count)
        }
        return bytes
    }

    private var pending: [LinkRemoteJob] {
        (jobs ?? []).filter { !missingFiles($0, library.restorePlan(for: $0)).isEmpty }
    }

    private func load() async {
        errorMessage = nil
        do {
            jobs = try await macLink.remoteJobs()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func downloadAll() { download(pending) }

    private func download(_ list: [LinkRemoteJob]) {
        errorMessage = nil
        task = Task {
            for job in list {
                let plan = library.restorePlan(for: job)
                let files = missingFiles(job, plan)
                guard !files.isEmpty else { continue }
                let project = library.projectForRestore(job)
                downloading = job.jobID
                progress = (0, files.count)
                do {
                    try await macLink.download(files, of: job.jobID) { file, data, count in
                        try library.storeDownloaded(file, data: data, in: project)
                        progress = (count, files.count)
                    }
                    library.finishRestore(project, from: job)
                } catch {
                    // O que já chegou fica salvo: tocar de novo baixa só o restante
                    library.finishRestore(project, from: job)
                    if !(error is CancellationError) { errorMessage = error.localizedDescription }
                    break
                }
            }
            downloading = nil
        }
    }
}
