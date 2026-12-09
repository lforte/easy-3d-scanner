import Foundation

/// Exportador Wavefront OBJ + MTL.
/// Cores por vértice são gravadas na extensão "v x y z r g b" (lida por MeshLab, Blender 4+, CloudCompare).
nonisolated enum OBJExporter {

    static func make(_ mesh: ScanMesh, mtlName: String, textureName: String?,
                     options: ExportOptions) -> (obj: String, mtl: String) {
        let s = options.scale * options.unitlessUnit.factor
        let colors = options.includeColors && mesh.hasColors
        let uvs = textureName != nil && mesh.hasUVs
        let normals = mesh.hasNormals

        var o = String()
        o.reserveCapacity(mesh.positions.count * 60 + mesh.triangles.count * 30)
        o += "# Gerado pelo Easy 3D Scanner\n"
        o += "# Unidade: \(options.unitlessUnit.symbol)\n"
        o += "mtllib \(mtlName)\n"
        o += "o \(MeshExporter.sanitized(mesh.name))\n"

        for (i, p) in mesh.positions.enumerated() {
            o += "v \((p.x * s).fmt) \((p.y * s).fmt) \((p.z * s).fmt)"
            if colors {
                let c = mesh.colors[i]
                o += " \(c.x.fmt) \(c.y.fmt) \(c.z.fmt)"
            }
            o += "\n"
        }
        if uvs { for t in mesh.uvs { o += "vt \(t.x.fmt) \(t.y.fmt)\n" } }
        if normals { for n in mesh.normals { o += "vn \(n.x.fmt) \(n.y.fmt) \(n.z.fmt)\n" } }

        o += "usemtl material0\n"
        if mesh.isPointCloud {
            // Nuvem de pontos: elementos "p" (pontos)
            for i in mesh.positions.indices { o += "p \(i + 1)\n" }
        } else {
            for t in mesh.triangles {
                let a = Int(t.x) + 1, b = Int(t.y) + 1, c = Int(t.z) + 1
                switch (uvs, normals) {
                case (true, true): o += "f \(a)/\(a)/\(a) \(b)/\(b)/\(b) \(c)/\(c)/\(c)\n"
                case (true, false): o += "f \(a)/\(a) \(b)/\(b) \(c)/\(c)\n"
                case (false, true): o += "f \(a)//\(a) \(b)//\(b) \(c)//\(c)\n"
                case (false, false): o += "f \(a) \(b) \(c)\n"
                }
            }
        }

        var m = "# Gerado pelo Easy 3D Scanner\nnewmtl material0\n"
        m += "Ka 1 1 1\nKd 1 1 1\nKs 0 0 0\nd 1\nillum 1\n"
        if let tex = textureName { m += "map_Kd \(tex)\n" }
        return (o, m)
    }
}
