import Foundation
import simd

/// Exportador 3MF (pacote ZIP com XML), padrão moderno de impressão 3D.
/// Unidade em milímetros, Z para cima. Cores por vértice via extensão "materials" (colorgroup).
nonisolated enum ThreeMFExporter {

    static func make(_ mesh: ScanMesh, options: ExportOptions) -> Data {
        let s = options.scale * 1000
        let colors = options.includeColors && mesh.hasColors

        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model unit="millimeter" xml:lang="pt-BR" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" xmlns:m="http://schemas.microsoft.com/3dmanufacturing/material/2015/02">
        <metadata name="Application">Easy 3D Scanner</metadata>
        <resources>

        """
        xml.reserveCapacity(mesh.positions.count * 70 + mesh.triangles.count * 60)
        if colors {
            xml += "<m:colorgroup id=\"2\">\n"
            for c in mesh.colors { xml += "<m:color color=\"\(hex(c))\"/>\n" }
            xml += "</m:colorgroup>\n"
        }
        xml += "<object id=\"1\" type=\"model\" name=\"\(escape(mesh.name))\">\n<mesh>\n<vertices>\n"
        for p in mesh.positions {
            // Y-para-cima -> Z-para-cima
            let q = SIMD3<Float>(p.x, -p.z, p.y) * s
            xml += "<vertex x=\"\(q.x.fmt)\" y=\"\(q.y.fmt)\" z=\"\(q.z.fmt)\"/>\n"
        }
        xml += "</vertices>\n<triangles>\n"
        for t in mesh.triangles {
            if colors {
                xml += "<triangle v1=\"\(t.x)\" v2=\"\(t.y)\" v3=\"\(t.z)\" pid=\"2\" p1=\"\(t.x)\" p2=\"\(t.y)\" p3=\"\(t.z)\"/>\n"
            } else {
                xml += "<triangle v1=\"\(t.x)\" v2=\"\(t.y)\" v3=\"\(t.z)\"/>\n"
            }
        }
        xml += "</triangles>\n</mesh>\n</object>\n</resources>\n<build>\n<item objectid=\"1\"/>\n</build>\n</model>\n"

        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        <Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/>
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Target="/3D/3dmodel.model" Id="rel0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/>
        </Relationships>
        """

        var zip = ZipWriter()
        zip.add(path: "[Content_Types].xml", data: Data(contentTypes.utf8))
        zip.add(path: "_rels/.rels", data: Data(rels.utf8))
        zip.add(path: "3D/3dmodel.model", data: Data(xml.utf8))
        return zip.finalize()
    }

    private static func hex(_ c: SIMD3<Float>) -> String {
        let v = simd_clamp(c, .zero, .one) * 255
        return String(format: "#%02X%02X%02XFF", Int(v.x.rounded()), Int(v.y.rounded()), Int(v.z.rounded()))
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
