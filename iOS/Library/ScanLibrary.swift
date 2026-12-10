import Foundation
import Observation
import UIKit

/// Um projeto de escaneamento salvo no aparelho.
struct ScanProject: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var mode: ScanMode
    var createdAt = Date()
    /// Arquivo do modelo final (USDZ da fotogrametria ou PLY do LiDAR/TrueDepth), relativo à pasta do projeto.
    var modelFile: String?
    /// Quantidade de fotos capturadas (modos de fotogrametria).
    var imageCount = 0
    /// Quando o nome foi alterado pela última vez (na sincronização com o Mac, o mais recente vence).
    var nameModifiedAt: Date?

    var hasModel: Bool { modelFile != nil }

    /// Informação extra exibida abaixo do nome: tipo de escaneamento, data e hora.
    var details: String {
        "\(mode.title) • \(createdAt.formatted(date: .numeric, time: .shortened))"
    }
}

/// Armazena os projetos em Documentos/Scans/<id>/ (visível no app Arquivos).
///
/// Estrutura de cada projeto:
///   project.json   – metadados
///   Images/        – fotos capturadas
///   Model/         – modelo reconstruído
///   Exports/       – arquivos exportados
@Observable
final class ScanLibrary {
    private(set) var projects: [ScanProject] = []

    let root: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("Scans", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    init() { reload() }

    func folder(for project: ScanProject) -> URL { root.appendingPathComponent(project.id.uuidString, isDirectory: true) }
    func imagesFolder(for project: ScanProject) -> URL { folder(for: project).appendingPathComponent("Images", isDirectory: true) }
    func modelFolder(for project: ScanProject) -> URL { folder(for: project).appendingPathComponent("Model", isDirectory: true) }
    func exportsFolder(for project: ScanProject) -> URL { folder(for: project).appendingPathComponent("Exports", isDirectory: true) }

    func modelURL(for project: ScanProject) -> URL? {
        project.modelFile.map { modelFolder(for: project).appendingPathComponent($0) }
    }

    /// Cria um novo projeto com as pastas necessárias.
    func create(mode: ScanMode) -> ScanProject {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd/MM HH:mm"
        let project = ScanProject(name: "\(mode.title) \(formatter.string(from: Date()))", mode: mode)
        let fm = FileManager.default
        for dir in [imagesFolder(for: project), modelFolder(for: project), exportsFolder(for: project)] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        save(project)
        return project
    }

    func save(_ project: ScanProject) {
        let url = folder(for: project).appendingPathComponent("project.json")
        try? FileManager.default.createDirectory(at: folder(for: project), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(project) { try? data.write(to: url) }
        reload()
    }

    /// Muda o nome visível do projeto. O ID (que liga o projeto ao trabalho no Mac) não muda.
    func rename(_ project: ScanProject, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var p = projects.first(where: { $0.id == project.id }) else { return }
        p.name = trimmed
        p.nameModifiedAt = Date()
        save(p)
    }

    /// Dados enviados ao Mac na sincronização.
    func syncInfo() -> [LinkProjectInfo] {
        projects.map { p in
            LinkProjectInfo(jobID: p.id, name: p.name, nameModifiedAt: p.nameModifiedAt ?? p.createdAt,
                            mode: p.mode, createdAt: p.createdAt,
                            fingerprint: CaptureFingerprint.make(imagesFolder: imagesFolder(for: p)))
        }
    }

    /// Aplica os nomes que estavam mais novos no Mac.
    func applyRemoteNames(_ updates: [LinkProjectInfo]) {
        for update in updates {
            guard var p = projects.first(where: { $0.id == update.jobID }),
                  update.nameModifiedAt > (p.nameModifiedAt ?? p.createdAt) else { continue }
            p.name = update.name
            p.nameModifiedAt = update.nameModifiedAt
            save(p)
        }
    }

    /// Apaga as fotos (e dados da captura) mas mantém o modelo 3D, para liberar espaço.
    func deletePhotos(of project: ScanProject) {
        try? FileManager.default.removeItem(at: imagesFolder(for: project))
        try? FileManager.default.createDirectory(at: imagesFolder(for: project), withIntermediateDirectories: true)
        reload()
    }

    /// Espaço ocupado (bytes) por uma pasta, somando os arquivos dentro dela.
    func size(of folder: URL) -> Int64 {
        guard let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in items {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    func delete(_ project: ScanProject) {
        try? FileManager.default.removeItem(at: folder(for: project))
        reload()
    }

    /// Remove projetos sem modelo e sem fotos (capturas canceladas).
    func discardIfEmpty(_ project: ScanProject) {
        let images = PhotogrammetryEngine.imageURLs(in: imagesFolder(for: project))
        if project.modelFile == nil && images.isEmpty { delete(project) }
    }

    func reload() {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        projects = dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("project.json")) else { return nil }
            return try? JSONDecoder().decode(ScanProject.self, from: data)
        }.sorted { $0.createdAt > $1.createdAt }
    }

    /// Salva uma malha gerada diretamente (LiDAR/TrueDepth) como PLY no projeto.
    func storeMesh(_ mesh: ScanMesh, in project: ScanProject) throws -> ScanProject {
        var p = project
        let url = modelFolder(for: p).appendingPathComponent("modelo.ply")
        try FileManager.default.createDirectory(at: modelFolder(for: p), withIntermediateDirectories: true)
        try PLYExporter.make(mesh, options: ExportOptions()).write(to: url)
        p.modelFile = url.lastPathComponent
        save(p)
        return p
    }
}
