import Foundation
import simd

/// Arquivo do modelo editado (`modelo.editado.e3dm`), gravado ao lado do modelo original.
///
/// Guarda a malha exatamente como ficou no editor (já alinhada, cortada e limpa), sem perder textura,
/// cores e UVs. O original nunca é alterado: "Restaurar original" só apaga este arquivo.
///
/// Formato: "E3DM" + versão (u32) + tamanho do cabeçalho JSON (u32) + JSON + blocos binários
/// (posições, normais, cores, UVs, triângulos), na ordem e nos tamanhos indicados no cabeçalho.
nonisolated enum MeshArchive {
    static let fileName = "modelo.editado.e3dm"
    static let textureName = "modelo.editado_textura.png"

    private struct Header: Codable {
        var name: String
        var positions: Int
        var normals: Int
        var colors: Int
        var uvs: Int
        var triangles: Int
        var texture: String?
    }

    enum ArchiveError: LocalizedError {
        case invalid
        var errorDescription: String? { "O arquivo do modelo editado está corrompido." }
    }

    static func url(in folder: URL) -> URL { folder.appendingPathComponent(fileName) }

    static func exists(in folder: URL) -> Bool { FileManager.default.fileExists(atPath: url(in: folder).path) }

    static func delete(in folder: URL) {
        try? FileManager.default.removeItem(at: url(in: folder))
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(textureName))
    }

    static func save(_ mesh: ScanMesh, in folder: URL) throws {
        var textureFile: String?
        if let tex = mesh.textureURL {
            let dest = folder.appendingPathComponent(textureName)
            if tex.standardizedFileURL != dest.standardizedFileURL {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: tex, to: dest)
            }
            textureFile = textureName
        }
        let header = Header(name: mesh.name, positions: mesh.positions.count, normals: mesh.normals.count,
                            colors: mesh.colors.count, uvs: mesh.uvs.count, triangles: mesh.triangles.count,
                            texture: textureFile)
        let json = try JSONEncoder().encode(header)
        var data = Data("E3DM".utf8)
        append(UInt32(1), to: &data)
        append(UInt32(json.count), to: &data)
        data.append(json)
        appendArray(mesh.positions, to: &data)
        appendArray(mesh.normals, to: &data)
        appendArray(mesh.colors, to: &data)
        appendArray(mesh.uvs, to: &data)
        appendArray(mesh.triangles, to: &data)
        try data.write(to: url(in: folder), options: .atomic)
    }

    static func load(from folder: URL) throws -> ScanMesh {
        let data = try Data(contentsOf: url(in: folder))
        guard data.count > 12, data.prefix(4) == Data("E3DM".utf8) else { throw ArchiveError.invalid }
        var offset = 8
        let jsonLength = Int(read(UInt32.self, from: data, at: &offset))
        guard data.count >= offset + jsonLength else { throw ArchiveError.invalid }
        let header = try JSONDecoder().decode(Header.self, from: data.subdata(in: offset..<offset + jsonLength))
        offset += jsonLength
        var mesh = ScanMesh(name: header.name)
        mesh.positions = try readArray(SIMD3<Float>.self, count: header.positions, from: data, at: &offset)
        mesh.normals = try readArray(SIMD3<Float>.self, count: header.normals, from: data, at: &offset)
        mesh.colors = try readArray(SIMD3<Float>.self, count: header.colors, from: data, at: &offset)
        mesh.uvs = try readArray(SIMD2<Float>.self, count: header.uvs, from: data, at: &offset)
        mesh.triangles = try readArray(SIMD3<UInt32>.self, count: header.triangles, from: data, at: &offset)
        if let tex = header.texture {
            let url = folder.appendingPathComponent(tex)
            if FileManager.default.fileExists(atPath: url.path) { mesh.textureURL = url }
        }
        return mesh
    }

    // MARK: Binário

    private static func append<T>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
    }

    private static func appendArray<T>(_ array: [T], to data: inout Data) {
        array.withUnsafeBytes { data.append(contentsOf: $0) }
    }

    private static func read<T>(_ type: T.Type, from data: Data, at offset: inout Int) -> T {
        let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
        offset += MemoryLayout<T>.size
        return value
    }

    private static func readArray<T>(_ type: T.Type, count: Int, from data: Data, at offset: inout Int) throws -> [T] {
        let bytes = count * MemoryLayout<T>.stride
        guard count >= 0, data.count >= offset + bytes else { throw ArchiveError.invalid }
        guard count > 0 else { return [] }
        let array = [T](unsafeUninitializedCapacity: count) { buffer, initialized in
            data.withUnsafeBytes { raw in
                _ = memcpy(buffer.baseAddress!, raw.baseAddress! + offset, bytes)
            }
            initialized = count
        }
        offset += bytes
        return array
    }
}

nonisolated extension ScanMesh {
    /// Carrega o modelo para visualizar/editar: a versão editada salva, se existir; senão o original
    /// com o alinhamento (tapete ou gravidade) aplicado.
    static func loadForEditing(model url: URL, folder: URL) throws -> (mesh: ScanMesh, isEdited: Bool) {
        if MeshArchive.exists(in: folder), let edited = try? MeshArchive.load(from: folder) {
            return (edited, true)
        }
        let mesh = try MeshLoader.load(url: url, textureDirectory: folder)
        if let alignment = MatAlignment.load(forModel: url) { return (mesh.aligned(by: alignment), false) }
        return (mesh, false)
    }
}
