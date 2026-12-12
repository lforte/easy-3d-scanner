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

    /// Pasta temporária onde a captura grava quando está acrescentando fotos a um projeto existente
    /// (as fotos novas são renumeradas e movidas para `Images/` ao terminar).
    func stagingFolder(for project: ScanProject) -> URL { folder(for: project).appendingPathComponent("NewImages", isDirectory: true) }

    /// Projeto que está recebendo mais fotos agora (a captura grava em `stagingFolder`).
    @ObservationIgnored private var appendingProjectID: UUID?

    /// Pasta onde as telas de captura devem gravar as fotos deste projeto.
    func captureFolder(for project: ScanProject) -> URL {
        appendingProjectID == project.id ? stagingFolder(for: project) : imagesFolder(for: project)
    }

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

    /// Apaga só o modelo 3D (original, versão editada e alinhamento) e mantém as fotos, para
    /// reprocessar (no aparelho ou no Mac) ou acrescentar fotos. Os arquivos já exportados ficam.
    func deleteModel(of project: ScanProject) {
        guard var p = projects.first(where: { $0.id == project.id }) else { return }
        try? FileManager.default.removeItem(at: modelFolder(for: p))
        try? FileManager.default.createDirectory(at: modelFolder(for: p), withIntermediateDirectories: true)
        p.modelFile = nil
        save(p)
    }

    /// Começa a acrescentar fotos: as telas de captura passam a gravar numa pasta separada.
    func beginAppendingPhotos(to project: ScanProject) {
        try? FileManager.default.removeItem(at: stagingFolder(for: project))
        try? FileManager.default.createDirectory(at: stagingFolder(for: project), withIntermediateDirectories: true)
        appendingProjectID = project.id
    }

    /// Termina de acrescentar fotos. Com `keep`, as fotos novas (e seus arquivos de gravidade/tapete)
    /// são renumeradas depois das existentes e movidas para `Images/`; senão são descartadas.
    /// Devolve o projeto atualizado.
    @discardableResult
    func finishAppendingPhotos(to project: ScanProject, keep: Bool) -> ScanProject {
        appendingProjectID = nil
        let staging = stagingFolder(for: project)
        let images = imagesFolder(for: project)
        defer { try? FileManager.default.removeItem(at: staging) }
        guard var p = projects.first(where: { $0.id == project.id }) else { return project }
        if keep {
            let fm = FileManager.default
            try? fm.createDirectory(at: images, withIntermediateDirectories: true)
            let existing = (try? fm.contentsOfDirectory(atPath: images.path)) ?? []
            let offset = (existing.compactMap { Self.photoNumber($0)?.number }.max() ?? -1) + 1
            let added = ((try? fm.contentsOfDirectory(atPath: staging.path)) ?? []).sorted()
            for name in added {
                var target: String
                if let (number, rest) = Self.photoNumber(name) {
                    target = String(format: "IMG_%04d", number + offset) + rest
                } else {
                    target = name
                }
                // Nunca sobrescreve uma foto existente
                var suffix = 1
                while fm.fileExists(atPath: images.appendingPathComponent(target).path) {
                    target = "\(suffix)_" + name
                    suffix += 1
                }
                try? fm.moveItem(at: staging.appendingPathComponent(name), to: images.appendingPathComponent(target))
            }
        }
        p.imageCount = PhotogrammetryEngine.imageURLs(in: images).count
        save(p)
        return p
    }

    /// "IMG_0012.HEIC" → (12, ".HEIC"); "IMG_0012.gravity.json" → (12, ".gravity.json").
    static func photoNumber(_ name: String) -> (number: Int, rest: String)? {
        guard name.hasPrefix("IMG_") else { return nil }
        let digits = name.dropFirst(4).prefix { $0.isNumber }
        guard !digits.isEmpty, let n = Int(digits) else { return nil }
        return (n, String(name.dropFirst(4 + digits.count)))
    }

    // MARK: - Restaurar do Mac

    /// O que falta no aparelho para ter o trabalho do Mac completo.
    struct RestorePlan {
        var project: ScanProject?
        var missingImages: [String]
        var missingModel: [String]
        var isComplete: Bool { project != nil && missingImages.isEmpty && missingModel.isEmpty }
    }

    func restorePlan(for remote: LinkRemoteJob) -> RestorePlan {
        let project = projects.first { $0.id == remote.jobID }
        var localImages = Set<String>()
        if let project {
            localImages = Set((try? FileManager.default.contentsOfDirectory(atPath: imagesFolder(for: project).path)) ?? [])
        }
        let missingImages = remote.imageFiles.filter { !localImages.contains($0) }
        // Um modelo que já existe no aparelho (talvez reprocessado ou editado aqui) não é substituído
        let missingModel = project?.hasModel == true ? [] : remote.modelFiles
        return RestorePlan(project: project, missingImages: missingImages, missingModel: missingModel)
    }

    /// Projeto que recebe os arquivos do trabalho do Mac (o mesmo ID dos dois lados); cria se não existir.
    func projectForRestore(_ remote: LinkRemoteJob) -> ScanProject {
        if let existing = projects.first(where: { $0.id == remote.jobID }) { return existing }
        let project = ScanProject(id: remote.jobID, name: remote.name, mode: remote.mode, createdAt: remote.createdAt,
                                  nameModifiedAt: remote.nameModifiedAt)
        for dir in [imagesFolder(for: project), modelFolder(for: project), exportsFolder(for: project)] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        save(project)
        return project
    }

    /// Grava um arquivo baixado do Mac na pasta certa do projeto.
    func storeDownloaded(_ file: LinkDownloadFile, data: Data, in project: ScanProject) throws {
        let name = URL(fileURLWithPath: file.fileName).lastPathComponent
        let folder = file.isModel ? modelFolder(for: project) : imagesFolder(for: project)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent(name), options: .atomic)
    }

    /// Atualiza o projeto depois do download: modelo (se chegou), contagem de fotos e nome.
    func finishRestore(_ project: ScanProject, from remote: LinkRemoteJob) {
        guard var p = projects.first(where: { $0.id == project.id }) else { return }
        if p.modelFile == nil, let model = remote.modelFile,
           FileManager.default.fileExists(atPath: modelFolder(for: p).appendingPathComponent(model).path) {
            p.modelFile = model
        }
        p.imageCount = PhotogrammetryEngine.imageURLs(in: imagesFolder(for: p)).count
        if let date = remote.nameModifiedAt, date > (p.nameModifiedAt ?? p.createdAt) {
            p.name = remote.name
            p.nameModifiedAt = date
        }
        save(p)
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

    /// Salva uma malha texturizada como OBJ (+ MTL + PNG) no projeto (protótipo híbrido em teste).
    func storeTexturedMesh(_ mesh: ScanMesh, in project: ScanProject) throws -> ScanProject {
        var p = project
        let folder = modelFolder(for: p)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var named = mesh
        named.name = "modelo"
        _ = try MeshExporter.export(named, format: .obj, to: folder)
        // O .zip gerado para compartilhar não é necessário aqui
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("modelo_obj.zip"))
        p.modelFile = "modelo.obj"
        save(p)
        return p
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
