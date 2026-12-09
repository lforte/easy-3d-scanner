import Foundation
import simd

/// Exportador 3D Studio (.3ds) binário.
///
/// Limitações do próprio formato: no máximo 65.535 vértices e faces por objeto
/// (malhas grandes são divididas automaticamente em vários objetos), sem cores
/// por vértice e nomes de textura no padrão 8.3.
nonisolated enum ThreeDSExporter {

    private static let maxPerObject = 65_000

    static func make(_ mesh: ScanMesh, textureName: String?, options: ExportOptions) -> Data {
        var w = BinaryWriter(capacity: mesh.positions.count * 20 + mesh.triangles.count * 10)
        let useUV = textureName != nil && mesh.hasUVs
        let materialName = "MATERIAL0"

        chunk(&w, 0x4D4D) { w in                       // MAIN3DS
            chunk(&w, 0x0002) { $0.u32(3) }            // versão
            chunk(&w, 0x3D3D) { w in                   // EDIT3DS
                chunk(&w, 0x3D3E) { $0.u32(3) }        // versão da malha
                chunk(&w, 0xAFFF) { w in               // material
                    chunk(&w, 0xA000) { $0.cString(materialName) }
                    chunk(&w, 0xA020) { w in           // cor difusa
                        chunk(&w, 0x0011) { $0.bytes([200, 200, 200]) }
                    }
                    if let tex = textureName {
                        chunk(&w, 0xA200) { w in       // mapa de textura
                            chunk(&w, 0x0030) { $0.u16(100) }
                            chunk(&w, 0xA300) { $0.cString(tex) }
                        }
                    }
                }
                for (index, part) in split(mesh).enumerated() {
                    chunk(&w, 0x4000) { w in           // objeto
                        w.cString(String(format: "OBJ%04d", index))
                        chunk(&w, 0x4100) { w in       // malha triangular
                            chunk(&w, 0x4110) { w in   // vértices (Z para cima)
                                w.u16(UInt16(part.vertices.count))
                                for vi in part.vertices {
                                    let p = mesh.positions[vi] * options.scale
                                    w.f32(p.x); w.f32(-p.z); w.f32(p.y)
                                }
                            }
                            if useUV {
                                chunk(&w, 0x4140) { w in
                                    w.u16(UInt16(part.vertices.count))
                                    for vi in part.vertices {
                                        let t = mesh.uvs[vi]
                                        w.f32(t.x); w.f32(t.y)
                                    }
                                }
                            }
                            chunk(&w, 0x4120) { w in   // faces
                                w.u16(UInt16(part.faces.count))
                                for f in part.faces {
                                    w.u16(f.0); w.u16(f.1); w.u16(f.2); w.u16(0x0007)
                                }
                                chunk(&w, 0x4130) { w in // faces associadas ao material
                                    w.cString(materialName)
                                    w.u16(UInt16(part.faces.count))
                                    for i in 0..<part.faces.count { w.u16(UInt16(i)) }
                                }
                            }
                        }
                    }
                }
            }
        }
        return w.data
    }

    /// Escreve um bloco (id + tamanho + conteúdo), corrigindo o tamanho no final.
    private static func chunk(_ w: inout BinaryWriter, _ id: UInt16, _ body: (inout BinaryWriter) -> Void) {
        let start = w.count
        w.u16(id)
        w.u32(0)
        body(&w)
        w.patchU32(UInt32(w.count - start), at: start + 2)
    }

    private struct Part {
        var vertices: [Int] = []
        var faces: [(UInt16, UInt16, UInt16)] = []
    }

    /// Divide a malha em partes que respeitam o limite de 16 bits do formato.
    private static func split(_ mesh: ScanMesh) -> [Part] {
        var parts: [Part] = []
        var current = Part()
        var remap: [Int: UInt16] = [:]
        for t in mesh.triangles {
            if current.vertices.count + 3 > maxPerObject || current.faces.count + 1 > maxPerObject {
                parts.append(current)
                current = Part()
                remap.removeAll(keepingCapacity: true)
            }
            var local: [UInt16] = []
            for vi in [Int(t.x), Int(t.y), Int(t.z)] {
                if let l = remap[vi] {
                    local.append(l)
                } else {
                    let l = UInt16(current.vertices.count)
                    remap[vi] = l
                    current.vertices.append(vi)
                    local.append(l)
                }
            }
            current.faces.append((local[0], local[1], local[2]))
        }
        if !current.faces.isEmpty { parts.append(current) }
        return parts
    }
}
