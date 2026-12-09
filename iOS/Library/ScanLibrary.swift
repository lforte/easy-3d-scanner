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

    var hasModel: Bool { modelFile != nil }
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
