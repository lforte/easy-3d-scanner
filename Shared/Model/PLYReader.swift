import Foundation
import simd

/// Leitor de PLY (binário little-endian ou ASCII) com posições, normais, cores e faces.
/// Usado para reabrir as malhas do LiDAR/TrueDepth preservando as cores por vértice.
nonisolated enum PLYReader {

    enum PLYError: LocalizedError {
        case invalid
        var errorDescription: String? { "Arquivo PLY inválido ou não suportado." }
    }

    private struct Property { let name: String; let type: String; let isList: Bool; let countType: String }
    private struct Element { let name: String; let count: Int; var props: [Property] }

    static func read(url: URL) throws -> ScanMesh {
        let data = try Data(contentsOf: url)
        guard let headerEnd = data.range(of: Data("end_header\n".utf8)) else { throw PLYError.invalid }
        guard let header = String(data: data[..<headerEnd.lowerBound], encoding: .ascii) else { throw PLYError.invalid }

        var elements: [Element] = []
        var binary = true
        for line in header.split(separator: "\n") {
            let t = line.split(separator: " ").map(String.init)
            guard let first = t.first else { continue }
            switch first {
            case "format":
                guard t.count > 1 else { throw PLYError.invalid }
                if t[1] == "ascii" { binary = false } else if t[1] != "binary_little_endian" { throw PLYError.invalid }
            case "element":
                guard t.count > 2, let n = Int(t[2]) else { throw PLYError.invalid }
                elements.append(Element(name: t[1], count: n, props: []))
            case "property":
                guard !elements.isEmpty else { throw PLYError.invalid }
                if t.count > 4, t[1] == "list" {
                    elements[elements.count - 1].props.append(Property(name: t[4], type: t[3], isList: true, countType: t[2]))
                } else if t.count > 2 {
                    elements[elements.count - 1].props.append(Property(name: t[2], type: t[1], isList: false, countType: ""))
                }
            default: break
            }
        }

        var mesh = ScanMesh(name: url.deletingPathExtension().lastPathComponent)
        var cursor = headerEnd.upperBound
        var asciiTokens: [Substring] = []
        var asciiIndex = 0
        if !binary {
            asciiTokens = (String(data: data[cursor...], encoding: .ascii) ?? "").split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" })
        }

        func next(_ type: String) throws -> Double {
            if !binary {
                guard asciiIndex < asciiTokens.count, let v = Double(asciiTokens[asciiIndex]) else { throw PLYError.invalid }
                asciiIndex += 1
                return v
            }
            let size: Int
            let v: Double
            switch type {
            case "char", "int8": size = 1; v = Double(Int8(bitPattern: data[cursor]))
            case "uchar", "uint8": size = 1; v = Double(data[cursor])
            case "short", "int16": size = 2; v = Double(Int16(bitPattern: data.readLE(UInt16.self, at: cursor - data.startIndex)))
            case "ushort", "uint16": size = 2; v = Double(data.readLE(UInt16.self, at: cursor - data.startIndex))
            case "int", "int32": size = 4; v = Double(Int32(bitPattern: data.readLE(UInt32.self, at: cursor - data.startIndex)))
            case "uint", "uint32": size = 4; v = Double(data.readLE(UInt32.self, at: cursor - data.startIndex))
            case "float", "float32": size = 4; v = Double(Float(bitPattern: data.readLE(UInt32.self, at: cursor - data.startIndex)))
            case "double", "float64": size = 8; v = Double(bitPattern: data.readLE(UInt64.self, at: cursor - data.startIndex))
            default: throw PLYError.invalid
            }
            guard cursor + size <= data.endIndex else { throw PLYError.invalid }
            cursor += size
            return v
        }

        for el in elements {
            for _ in 0..<el.count {
                var pos = SIMD3<Float>.zero, nrm = SIMD3<Float>.zero, col = SIMD3<Float>.zero
                var hasN = false, hasC = false
                for p in el.props {
                    if p.isList {
                        let n = Int(try next(p.countType))
                        var idx: [UInt32] = []
                        for _ in 0..<n { idx.append(UInt32(try next(p.type))) }
                        if el.name == "face", idx.count >= 3 {
                            for k in 1..<(idx.count - 1) { mesh.triangles.append(SIMD3(idx[0], idx[k], idx[k + 1])) }
                        }
                        continue
                    }
                    let v = try next(p.type)
                    let isByte = p.type == "uchar" || p.type == "uint8"
                    switch p.name {
                    case "x": pos.x = Float(v)
                    case "y": pos.y = Float(v)
                    case "z": pos.z = Float(v)
                    case "nx": nrm.x = Float(v); hasN = true
                    case "ny": nrm.y = Float(v)
                    case "nz": nrm.z = Float(v)
                    case "red": col.x = Float(isByte ? v / 255 : v); hasC = true
                    case "green": col.y = Float(isByte ? v / 255 : v)
                    case "blue": col.z = Float(isByte ? v / 255 : v)
                    default: break
                    }
                }
                if el.name == "vertex" {
                    mesh.positions.append(pos)
                    if hasN { mesh.normals.append(nrm) }
                    if hasC { mesh.colors.append(col) }
                }
            }
        }
        if !mesh.hasNormals && !mesh.isPointCloud { mesh.computeNormals() }
        return mesh
    }
}
