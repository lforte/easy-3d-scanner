import Foundation

/// Formatos de exportação suportados pelo Easy 3D Scanner.
nonisolated enum ExportFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case obj, fbx, threeDS = "3ds", stl, threeMF = "3mf", ply

    var id: String { rawValue }
    var fileExtension: String { rawValue }

    var displayName: String {
        switch self {
        case .obj: return "OBJ (Wavefront)"
        case .fbx: return "FBX (Autodesk, binário)"
        case .threeDS: return "3DS (3D Studio)"
        case .stl: return "STL (impressão 3D)"
        case .threeMF: return "3MF (impressão 3D colorida)"
        case .ply: return "PLY (nuvem de pontos / malha)"
        }
    }

    var summary: String {
        switch self {
        case .obj: return "Malha + textura (.mtl/.png). Compatível com quase tudo. Unidade à escolha."
        case .fbx: return "Para Blender, Maya, Unity, Unreal."
        case .threeDS: return "Formato legado; divide malhas acima de 65 mil vértices."
        case .stl: return "Somente geometria, em milímetros. Ideal para fatiadores."
        case .threeMF: return "Geometria + cores por vértice, em milímetros."
        case .ply: return "Mantém cores por vértice; suporta nuvem de pontos. Unidade à escolha."
        }
    }

    /// Formatos sem unidade registrada no arquivo: usam `ExportOptions.unitlessUnit`.
    var usesSelectableUnit: Bool { self == .obj || self == .ply }

    /// Indica se o formato exige faces (STL/3MF/3DS/FBX não guardam nuvem de pontos).
    var requiresTriangles: Bool {
        switch self {
        case .ply, .obj: return false
        default: return true
        }
    }
}

/// Unidade de comprimento gravada nos formatos que não guardam unidade no arquivo (OBJ e PLY).
nonisolated enum LengthUnit: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Padrão de Blender, Unity, MeshLab e AR.
    case meters
    /// Padrão dos fatiadores de impressão 3D (Bambu Studio, PrusaSlicer, Cura).
    case millimeters

    var id: String { rawValue }
    var title: String {
        switch self {
        case .meters: return "Metros (Blender, Unity, AR)"
        case .millimeters: return "Milímetros (impressão 3D)"
        }
    }
    var symbol: String { self == .meters ? "m" : "mm" }
    /// Multiplicador a partir de metros (unidade interna da malha).
    var factor: Float { self == .meters ? 1 : 1000 }
}

/// Opções comuns aos exportadores.
nonisolated struct ExportOptions: Sendable {
    /// Fator de escala aplicado às posições (a malha está em metros).
    var scale: Float = 1
    /// Unidade do OBJ e do PLY. STL e 3MF são sempre em milímetros; o FBX grava a própria unidade.
    var unitlessUnit: LengthUnit = .meters
    /// Exporta cores por vértice quando disponíveis.
    var includeColors = true
    /// Exporta textura quando disponível.
    var includeTexture = true
}

/// Erros de exportação.
nonisolated enum ExportError: LocalizedError {
    case emptyMesh
    case needsTriangles(ExportFormat)
    var errorDescription: String? {
        switch self {
        case .emptyMesh: return "A malha está vazia."
        case .needsTriangles(let f): return "O formato \(f.displayName) precisa de uma malha com faces, não de uma nuvem de pontos."
        }
    }
}

/// Ponto de entrada único para exportação.
nonisolated enum MeshExporter {

    /// Exporta a malha para `directory`. Quando o formato gera vários arquivos
    /// (OBJ + MTL + PNG, FBX/3DS + textura) eles também são empacotados num .zip.
    /// - Returns: URL do arquivo principal a ser compartilhado (o .zip quando houver vários arquivos).
    static func export(_ mesh: ScanMesh, format: ExportFormat, to directory: URL,
                       options: ExportOptions = ExportOptions()) throws -> URL {
        guard !mesh.positions.isEmpty else { throw ExportError.emptyMesh }
        if format.requiresTriangles && mesh.isPointCloud { throw ExportError.needsTriangles(format) }

        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = sanitized(mesh.name)
        let main = directory.appendingPathComponent("\(base).\(format.fileExtension)")

        // Textura copiada ao lado do modelo, com nome curto (exigência do 3DS: 8.3)
        var textureName: String?
        var extraFiles: [URL] = []
        if options.includeTexture, mesh.hasTexture, let tex = mesh.textureURL,
           [.obj, .fbx, .threeDS].contains(format) {
            let name = format == .threeDS ? "TEXTURE.PNG" : "\(base)_textura.png"
            let dst = directory.appendingPathComponent(name)
            if tex.standardizedFileURL != dst.standardizedFileURL {
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: tex, to: dst)
            }
            textureName = name
            extraFiles.append(dst)
        }

        switch format {
        case .obj:
            let mtlName = "\(base).mtl"
            let (obj, mtl) = OBJExporter.make(mesh, mtlName: mtlName, textureName: textureName, options: options)
            try obj.write(to: main, atomically: true, encoding: .utf8)
            let mtlURL = directory.appendingPathComponent(mtlName)
            try mtl.write(to: mtlURL, atomically: true, encoding: .utf8)
            extraFiles.insert(mtlURL, at: 0)
        case .ply:
            try PLYExporter.make(mesh, options: options).write(to: main)
        case .stl:
            try STLExporter.make(mesh, options: options).write(to: main)
        case .threeMF:
            try ThreeMFExporter.make(mesh, options: options).write(to: main)
        case .threeDS:
            try ThreeDSExporter.make(mesh, textureName: textureName, options: options).write(to: main)
        case .fbx:
            try FBXExporter.make(mesh, textureName: textureName, options: options).write(to: main)
        }

        guard !extraFiles.isEmpty else { return main }
        var zip = ZipWriter()
        for url in [main] + extraFiles {
            zip.add(path: url.lastPathComponent, data: try Data(contentsOf: url))
        }
        let zipURL = directory.appendingPathComponent("\(base)_\(format.fileExtension).zip")
        try zip.finalize().write(to: zipURL)
        return zipURL
    }

    /// Remove caracteres problemáticos para nomes de arquivo.
    static func sanitized(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let s = String(name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return s.isEmpty ? "scan" : s
    }
}

/// Formatação numérica compacta e independente de localidade (sempre com ponto decimal).
/// `description` do Swift gera a menor representação exata e não depende do idioma do aparelho.
nonisolated extension Float {
    var fmt: String { isFinite ? description : "0" }
}
