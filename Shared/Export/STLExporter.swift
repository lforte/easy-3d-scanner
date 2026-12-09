import Foundation
import simd

/// Exportador STL binário. Converte metros para milímetros (padrão dos fatiadores)
/// e converte o eixo Y-para-cima em Z-para-cima (padrão de impressão 3D).
nonisolated enum STLExporter {

    static func make(_ mesh: ScanMesh, options: ExportOptions) -> Data {
        let s = options.scale * 1000 // metros -> milímetros
        var w = BinaryWriter(capacity: 84 + mesh.triangles.count * 50)
        var header = Array("Easy 3D Scanner - STL binario (mm)".utf8)
        header += [UInt8](repeating: 0, count: 80 - header.count)
        w.bytes(header)
        w.u32(UInt32(mesh.triangles.count))

        func zUp(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x, -p.z, p.y) }

        for t in mesh.triangles {
            let a = zUp(mesh.positions[Int(t.x)] * s)
            let b = zUp(mesh.positions[Int(t.y)] * s)
            let c = zUp(mesh.positions[Int(t.z)] * s)
            var n = simd_cross(b - a, c - a)
            n = simd_length(n) > 0 ? simd_normalize(n) : .zero
            for v in [n, a, b, c] { w.f32(v.x); w.f32(v.y); w.f32(v.z) }
            w.u16(0)
        }
        return w.data
    }
}
