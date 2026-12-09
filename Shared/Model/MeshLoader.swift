import Foundation
import ModelIO
import simd
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Carrega arquivos 3D (USDZ gerado pela fotogrametria, OBJ, PLY, STL) e converte para `ScanMesh`
/// usando o ModelIO da Apple.
nonisolated enum MeshLoader {

    enum LoaderError: LocalizedError {
        case unreadable(URL)
        case empty(URL)
        var errorDescription: String? {
            switch self {
            case .unreadable(let u): return "Não foi possível ler o arquivo \(u.lastPathComponent)."
            case .empty(let u): return "O arquivo \(u.lastPathComponent) não contém geometria."
            }
        }
    }

    /// Lê o arquivo e achata todas as malhas em uma única `ScanMesh` (com transformações aplicadas).
    /// - Parameter textureDirectory: pasta onde a textura difusa será salva como PNG, se existir.
    static func load(url: URL, textureDirectory: URL? = nil) throws -> ScanMesh {
        // PLY: leitor próprio (preserva cores por vértice e nuvens de pontos)
        if url.pathExtension.lowercased() == "ply" { return try PLYReader.read(url: url) }
        guard MDLAsset.canImportFileExtension(url.pathExtension) else { throw LoaderError.unreadable(url) }
        let asset = MDLAsset(url: url)
        asset.loadTextures()
        let meshes = asset.childObjects(of: MDLMesh.self).compactMap { $0 as? MDLMesh }
        guard !meshes.isEmpty else { throw LoaderError.empty(url) }

        var parts: [ScanMesh] = []
        var textureURL: URL?
        for mdl in meshes {
            var part = extract(mdl)
            let m = MDLTransform.globalTransform(with: mdl, atTime: 0)
            if m != matrix_identity_float4x4 { part.apply(transform: m) }
            parts.append(part)
            if textureURL == nil, let dir = textureDirectory {
                textureURL = saveBaseColorTexture(of: mdl, to: dir, name: url.deletingPathExtension().lastPathComponent)
            }
        }

        // Une as partes preservando UVs (necessário para malhas texturizadas da fotogrametria)
        var out = ScanMesh(name: url.deletingPathExtension().lastPathComponent)
        let keepUV = parts.allSatisfy(\.hasUVs)
        let keepN = parts.allSatisfy(\.hasNormals)
        let keepC = parts.allSatisfy(\.hasColors)
        for p in parts {
            let base = UInt32(out.positions.count)
            out.positions += p.positions
            if keepUV { out.uvs += p.uvs }
            if keepN { out.normals += p.normals }
            if keepC { out.colors += p.colors }
            out.triangles += p.triangles.map { $0 &+ SIMD3<UInt32>(repeating: base) }
        }
        if !out.hasNormals { out.computeNormals() }
        out.textureURL = textureURL
        return out
    }

    // MARK: - Extração de atributos

    private static func extract(_ mdl: MDLMesh) -> ScanMesh {
        var mesh = ScanMesh(name: mdl.name.isEmpty ? "mesh" : mdl.name)
        let n = mdl.vertexCount
        mesh.positions = readFloat3(mdl, MDLVertexAttributePosition, count: n) ?? []
        mesh.normals = readFloat3(mdl, MDLVertexAttributeNormal, count: n) ?? []
        mesh.colors = readFloat3(mdl, MDLVertexAttributeColor, count: n) ?? []
        if let uv = readFloat2(mdl, MDLVertexAttributeTextureCoordinate, count: n) {
            // ModelIO usa origem no canto inferior esquerdo, igual OBJ/FBX: mantemos.
            mesh.uvs = uv
        }

        for case let sub as MDLSubmesh in mdl.submeshes ?? [] where sub.geometryType == .triangles {
            let buffer = sub.indexBuffer
            let map = buffer.map()
            let count = sub.indexCount
            var idx = [UInt32](repeating: 0, count: count)
            switch sub.indexType {
            case .uInt8:
                let p = map.bytes.assumingMemoryBound(to: UInt8.self)
                for i in 0..<count { idx[i] = UInt32(p[i]) }
            case .uInt16:
                let p = map.bytes.assumingMemoryBound(to: UInt16.self)
                for i in 0..<count { idx[i] = UInt32(p[i]) }
            default:
                let p = map.bytes.assumingMemoryBound(to: UInt32.self)
                for i in 0..<count { idx[i] = p[i] }
            }
            var i = 0
            while i + 2 < count {
                mesh.triangles.append(SIMD3(idx[i], idx[i + 1], idx[i + 2]))
                i += 3
            }
        }
        return mesh
    }

    private static func readFloat3(_ mdl: MDLMesh, _ name: String, count: Int) -> [SIMD3<Float>]? {
        guard let data = mdl.vertexAttributeData(forAttributeNamed: name) else { return nil }
        var out = [SIMD3<Float>](repeating: .zero, count: count)
        for i in 0..<count {
            let p = data.dataStart.advanced(by: i * data.stride)
            switch data.format {
            case .float3, .float4:
                let f = p.assumingMemoryBound(to: Float.self)
                out[i] = SIMD3(f[0], f[1], f[2])
            case .uChar3Normalized, .uChar4Normalized:
                let u = p.assumingMemoryBound(to: UInt8.self)
                out[i] = SIMD3(Float(u[0]), Float(u[1]), Float(u[2])) / 255
            case .half3, .half4:
                let h = p.assumingMemoryBound(to: Float16.self)
                out[i] = SIMD3(Float(h[0]), Float(h[1]), Float(h[2]))
            default:
                return nil
            }
        }
        return out
    }

    private static func readFloat2(_ mdl: MDLMesh, _ name: String, count: Int) -> [SIMD2<Float>]? {
        guard let data = mdl.vertexAttributeData(forAttributeNamed: name) else { return nil }
        var out = [SIMD2<Float>](repeating: .zero, count: count)
        for i in 0..<count {
            let p = data.dataStart.advanced(by: i * data.stride)
            switch data.format {
            case .float2, .float3, .float4:
                let f = p.assumingMemoryBound(to: Float.self)
                out[i] = SIMD2(f[0], f[1])
            case .half2:
                let h = p.assumingMemoryBound(to: Float16.self)
                out[i] = SIMD2(Float(h[0]), Float(h[1]))
            default:
                return nil
            }
        }
        return out
    }

    // MARK: - Textura

    /// Salva a textura "baseColor" do primeiro material como PNG.
    private static func saveBaseColorTexture(of mdl: MDLMesh, to dir: URL, name: String) -> URL? {
        for case let sub as MDLSubmesh in mdl.submeshes ?? [] {
            guard let prop = sub.material?.property(with: .baseColor),
                  prop.type == .texture,
                  let tex = prop.textureSamplerValue?.texture,
                  let cg = tex.imageFromTexture()?.takeUnretainedValue() else { continue }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("\(name)_textura.png")
            if writePNG(cg, to: url) { return url }
        }
        return nil
    }

    static func writePNG(_ image: CGImage, to url: URL) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest)
    }
}
