import Foundation
import simd

/// Exportador PLY binário (little-endian). Suporta malha ou nuvem de pontos, com normais e cores.
nonisolated enum PLYExporter {

    static func make(_ mesh: ScanMesh, options: ExportOptions) -> Data {
        let colors = options.includeColors && mesh.hasColors
        let normals = mesh.hasNormals

        var header = "ply\nformat binary_little_endian 1.0\ncomment Gerado pelo Easy 3D Scanner\ncomment Unidade: \(options.unitlessUnit.symbol)\n"
        header += "element vertex \(mesh.positions.count)\n"
        header += "property float x\nproperty float y\nproperty float z\n"
        if normals { header += "property float nx\nproperty float ny\nproperty float nz\n" }
        if colors { header += "property uchar red\nproperty uchar green\nproperty uchar blue\n" }
        if !mesh.isPointCloud {
            header += "element face \(mesh.triangles.count)\nproperty list uchar int vertex_indices\n"
        }
        header += "end_header\n"

        var w = BinaryWriter(capacity: header.utf8.count + mesh.positions.count * 27 + mesh.triangles.count * 13)
        w.bytes(Data(header.utf8))
        let s = options.scale * options.unitlessUnit.factor
        for i in mesh.positions.indices {
            let p = mesh.positions[i] * s
            w.f32(p.x); w.f32(p.y); w.f32(p.z)
            if normals {
                let n = mesh.normals[i]
                w.f32(n.x); w.f32(n.y); w.f32(n.z)
            }
            if colors {
                let c = simd_clamp(mesh.colors[i], .zero, .one) * 255
                w.u8(UInt8(c.x.rounded())); w.u8(UInt8(c.y.rounded())); w.u8(UInt8(c.z.rounded()))
            }
        }
        for t in mesh.triangles {
            w.u8(3)
            w.u32(t.x); w.u32(t.y); w.u32(t.z)
        }
        return w.data
    }
}
