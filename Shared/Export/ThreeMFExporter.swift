import Foundation
import simd

/// Exportador 3MF (pacote ZIP com XML), padrão moderno de impressão 3D.
/// Unidade em milímetros, Z para cima. Cores por vértice via extensão "materials" (colorgroup).
nonisolated enum ThreeMFExporter {

    /// O XML com a geometria (o arquivo principal dentro do pacote).
    static func modelXML(_ mesh: ScanMesh, options: ExportOptions) -> String {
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
        // Nas emendas da textura o mesmo ponto aparece repetido; no 3MF ele precisa ser um vértice só, senão
        // o fatiador vê a malha aberta. As cores continuam uma por vértice original.
        let weld = mesh.weldedVertexIDs()
        var number = [UInt32](repeating: 0, count: weld.count), total: UInt32 = 0
        for i in weld.indices {
            if weld[i] == i { number[i] = total; total += 1 } else { number[i] = number[weld[i]] }
        }
        for (i, p) in mesh.positions.enumerated() where weld[i] == i {
            // Y-para-cima -> Z-para-cima
            let q = SIMD3<Float>(p.x, -p.z, p.y) * s
            xml += "<vertex x=\"\(q.x.fmt)\" y=\"\(q.y.fmt)\" z=\"\(q.z.fmt)\"/>\n"
        }
        xml += "</vertices>\n<triangles>\n"
        for t in mesh.triangles {
            let v = SIMD3(number[Int(t.x)], number[Int(t.y)], number[Int(t.z)])
            guard v.x != v.y, v.y != v.z, v.x != v.z else { continue } // face sem área: o padrão não aceita
            if colors {
                xml += "<triangle v1=\"\(v.x)\" v2=\"\(v.y)\" v3=\"\(v.z)\" pid=\"2\" p1=\"\(t.x)\" p2=\"\(t.y)\" p3=\"\(t.z)\"/>\n"
            } else {
                xml += "<triangle v1=\"\(v.x)\" v2=\"\(v.y)\" v3=\"\(v.z)\"/>\n"
            }
        }
        xml += "</triangles>\n</mesh>\n</object>\n</resources>\n<build>\n<item objectid=\"1\"/>\n</build>\n</model>\n"
        return xml
    }

    static func make(_ mesh: ScanMesh, options: ExportOptions) -> Data {
        let xml = modelXML(mesh, options: options)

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
