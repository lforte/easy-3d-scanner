import Foundation
import simd

/// Exportador FBX binário (versão 7.4), sem depender do FBX SDK da Autodesk.
///
/// A estrutura segue a mesma usada pelo exportador oficial do Blender, garantindo
/// leitura no Blender, Maya, 3ds Max, Unity e Unreal. Grava malha, normais,
/// cores por vértice, UVs e textura difusa. Unidade: centímetros (padrão FBX), Y para cima.
nonisolated enum FBXExporter {

    // MARK: - Modelo de nós FBX

    enum Prop {
        case bool(Bool), i16(Int16), i32(Int32), i64(Int64), f64(Double)
        case string(String), raw(Data)
        case f64Array([Double]), i32Array([Int32])
    }

    final class Node {
        let name: String
        var props: [Prop]
        var children: [Node]
        init(_ name: String, _ props: [Prop] = [], _ children: [Node] = []) {
            self.name = name
            self.props = props
            self.children = children
        }
    }

    // MARK: - Constantes do formato

    private static let version: UInt32 = 7400
    private static let fileID: [UInt8] = [0x28, 0xb3, 0x2a, 0xeb, 0xb6, 0x24, 0xcc, 0xc2, 0xbf, 0xc8, 0xb0, 0x2a, 0xa9, 0x2b, 0xfc, 0xf1]
    private static let footID: [UInt8] = [0xfa, 0xbc, 0xab, 0x09, 0xd0, 0xc8, 0xd4, 0x66, 0xb1, 0x76, 0xfb, 0x83, 0x1c, 0xf7, 0x26, 0x7e]
    private static let footMagic: [UInt8] = [0xf8, 0x5a, 0x8c, 0x6a, 0xde, 0xf5, 0xd9, 0x7e, 0xec, 0xe9, 0x0c, 0xe3, 0x75, 0x8f, 0x29, 0x0b]
    private static let creationTime = "1970-01-01 10:00:00:000"

    // MARK: - Exportação

    static func make(_ mesh: ScanMesh, textureName: String?, options: ExportOptions) -> Data {
        let name = MeshExporter.sanitized(mesh.name)
        let s = Double(options.scale) * 100 // metros -> centímetros
        let geomID: Int64 = 1_000_001, modelID: Int64 = 1_000_002, matID: Int64 = 1_000_003
        let texID: Int64 = 1_000_004, videoID: Int64 = 1_000_005
        let useColors = options.includeColors && mesh.hasColors
        let useUV = textureName != nil && mesh.hasUVs

        // --- Geometria
        var vertices = [Double]()
        vertices.reserveCapacity(mesh.positions.count * 3)
        for p in mesh.positions { vertices += [Double(p.x) * s, Double(p.y) * s, Double(p.z) * s] }

        var polyIndex = [Int32]()
        var cornerVertex = [Int32]() // índice do vértice para cada "canto" de polígono
        polyIndex.reserveCapacity(mesh.triangles.count * 3)
        for t in mesh.triangles {
            polyIndex += [Int32(t.x), Int32(t.y), ~Int32(t.z)] // último índice negado (fim do polígono)
            cornerVertex += [Int32(t.x), Int32(t.y), Int32(t.z)]
        }

        let geometry = Node("Geometry", [.i64(geomID), .string("\(name)\u{0}\u{1}Geometry"), .string("Mesh")], [
            Node("Properties70"),
            Node("GeometryVersion", [.i32(124)]),
            Node("Vertices", [.f64Array(vertices)]),
            Node("PolygonVertexIndex", [.i32Array(polyIndex)])
        ])
        var layerElements: [(String, Int32)] = []

        if mesh.hasNormals {
            var normals = [Double]()
            normals.reserveCapacity(cornerVertex.count * 3)
            for v in cornerVertex {
                let n = mesh.normals[Int(v)]
                normals += [Double(n.x), Double(n.y), Double(n.z)]
            }
            geometry.children.append(Node("LayerElementNormal", [.i32(0)], [
                Node("Version", [.i32(101)]),
                Node("Name", [.string("")]),
                Node("MappingInformationType", [.string("ByPolygonVertex")]),
                Node("ReferenceInformationType", [.string("Direct")]),
                Node("Normals", [.f64Array(normals)])
            ]))
            layerElements.append(("LayerElementNormal", 0))
        }
        if useColors {
            var colors = [Double]()
            colors.reserveCapacity(mesh.colors.count * 4)
            for c in mesh.colors { colors += [Double(c.x), Double(c.y), Double(c.z), 1] }
            geometry.children.append(Node("LayerElementColor", [.i32(0)], [
                Node("Version", [.i32(101)]),
                Node("Name", [.string("Col")]),
                Node("MappingInformationType", [.string("ByPolygonVertex")]),
                Node("ReferenceInformationType", [.string("IndexToDirect")]),
                Node("Colors", [.f64Array(colors)]),
                Node("ColorIndex", [.i32Array(cornerVertex)])
            ]))
            layerElements.append(("LayerElementColor", 0))
        }
        if useUV {
            var uv = [Double]()
            uv.reserveCapacity(mesh.uvs.count * 2)
            for t in mesh.uvs { uv += [Double(t.x), Double(t.y)] }
            geometry.children.append(Node("LayerElementUV", [.i32(0)], [
                Node("Version", [.i32(101)]),
                Node("Name", [.string("UVMap")]),
                Node("MappingInformationType", [.string("ByPolygonVertex")]),
                Node("ReferenceInformationType", [.string("IndexToDirect")]),
                Node("UV", [.f64Array(uv)]),
                Node("UVIndex", [.i32Array(cornerVertex)])
            ]))
            layerElements.append(("LayerElementUV", 0))
        }
        geometry.children.append(Node("LayerElementMaterial", [.i32(0)], [
            Node("Version", [.i32(101)]),
            Node("Name", [.string("")]),
            Node("MappingInformationType", [.string("AllSame")]),
            Node("ReferenceInformationType", [.string("IndexToDirect")]),
            Node("Materials", [.i32Array([0])])
        ]))
        layerElements.append(("LayerElementMaterial", 0))
        geometry.children.append(Node("Layer", [.i32(0)],
            [Node("Version", [.i32(100)])] + layerElements.map { el in
                Node("LayerElement", [], [Node("Type", [.string(el.0)]), Node("TypedIndex", [.i32(el.1)])])
            }))

        // --- Modelo e material
        let model = Node("Model", [.i64(modelID), .string("\(name)\u{0}\u{1}Model"), .string("Mesh")], [
            Node("Version", [.i32(232)]),
            Node("Properties70"),
            Node("MultiLayer", [.i32(0)]),
            Node("MultiTake", [.i32(0)]),
            Node("Shading", [.bool(true)]),
            Node("Culling", [.string("CullingOff")])
        ])
        let material = Node("Material", [.i64(matID), .string("material0\u{0}\u{1}Material"), .string("")], [
            Node("Version", [.i32(102)]),
            Node("ShadingModel", [.string("lambert")]),
            Node("MultiLayer", [.i32(0)]),
            Node("Properties70", [], [
                p70("DiffuseColor", "Color", "", "A", [.f64(0.8), .f64(0.8), .f64(0.8)])
            ])
        ])

        var objects = [geometry, model, material]
        var connections = [
            Node("C", [.string("OO"), .i64(modelID), .i64(0)]),
            Node("C", [.string("OO"), .i64(geomID), .i64(modelID)]),
            Node("C", [.string("OO"), .i64(matID), .i64(modelID)])
        ]
        var counts: [(String, Int32)] = [("GlobalSettings", 1), ("Model", 1), ("Geometry", 1), ("Material", 1)]

        if let tex = textureName, useUV {
            objects.append(Node("Video", [.i64(videoID), .string("textura\u{0}\u{1}Video"), .string("Clip")], [
                Node("Type", [.string("Clip")]),
                Node("Properties70", [], [p70("Path", "KString", "XRefUrl", "", [.string(tex)])]),
                Node("UseMipMap", [.i32(0)]),
                Node("Filename", [.string(tex)]),
                Node("RelativeFilename", [.string(tex)])
            ]))
            objects.append(Node("Texture", [.i64(texID), .string("textura\u{0}\u{1}Texture"), .string("")], [
                Node("Type", [.string("TextureVideoClip")]),
                Node("Version", [.i32(202)]),
                Node("TextureName", [.string("textura\u{0}\u{1}Texture")]),
                Node("Properties70", [], [p70("UseMaterial", "bool", "", "", [.i32(1)])]),
                Node("Media", [.string("textura\u{0}\u{1}Video")]),
                Node("FileName", [.string(tex)]),
                Node("RelativeFilename", [.string(tex)]),
                Node("ModelUVTranslation", [.f64(0), .f64(0)]),
                Node("ModelUVScaling", [.f64(1), .f64(1)]),
                Node("Texture_Alpha_Source", [.string("None")]),
                Node("Cropping", [.i32(0), .i32(0), .i32(0), .i32(0)])
            ]))
            connections.append(Node("C", [.string("OP"), .i64(texID), .i64(matID), .string("DiffuseColor")]))
            connections.append(Node("C", [.string("OO"), .i64(videoID), .i64(texID)]))
            counts += [("Texture", 1), ("Video", 1)]
        }

        // --- Documento completo
        let root: [Node] = [
            Node("FBXHeaderExtension", [], [
                Node("FBXHeaderVersion", [.i32(1003)]),
                Node("FBXVersion", [.i32(Int32(version))]),
                Node("EncryptionType", [.i32(0)]),
                Node("Creator", [.string("Easy 3D Scanner")])
            ]),
            Node("FileId", [.raw(Data(fileID))]),
            Node("CreationTime", [.string(creationTime)]),
            Node("Creator", [.string("Easy 3D Scanner")]),
            Node("GlobalSettings", [], [
                Node("Version", [.i32(1000)]),
                Node("Properties70", [], [
                    p70("UpAxis", "int", "Integer", "", [.i32(1)]),
                    p70("UpAxisSign", "int", "Integer", "", [.i32(1)]),
                    p70("FrontAxis", "int", "Integer", "", [.i32(2)]),
                    p70("FrontAxisSign", "int", "Integer", "", [.i32(1)]),
                    p70("CoordAxis", "int", "Integer", "", [.i32(0)]),
                    p70("CoordAxisSign", "int", "Integer", "", [.i32(1)]),
                    p70("OriginalUpAxis", "int", "Integer", "", [.i32(1)]),
                    p70("OriginalUpAxisSign", "int", "Integer", "", [.i32(1)]),
                    p70("UnitScaleFactor", "double", "Number", "", [.f64(1)]),
                    p70("OriginalUnitScaleFactor", "double", "Number", "", [.f64(1)])
                ])
            ]),
            Node("Documents", [], [
                Node("Count", [.i32(1)]),
                Node("Document", [.i64(9_999_999), .string(""), .string("Scene")], [
                    Node("Properties70"),
                    Node("RootNode", [.i64(0)])
                ])
            ]),
            Node("References"),
            Node("Definitions", [], [
                Node("Version", [.i32(100)]),
                Node("Count", [.i32(counts.reduce(0) { $0 + $1.1 })])
            ] + counts.map { Node("ObjectType", [.string($0.0)], [Node("Count", [.i32($0.1)])]) }),
            Node("Objects", [], objects),
            Node("Connections", [], connections)
        ]

        // --- Serialização
        var w = BinaryWriter(capacity: vertices.count * 8 + polyIndex.count * 16 + 4096)
        w.bytes(Array("Kaydara FBX Binary  ".utf8) + [0x00, 0x1a, 0x00])
        w.u32(version)
        for node in root { write(node, to: &w) }
        w.zeros(13) // registro nulo que encerra a lista raiz
        w.bytes(footID)
        w.zeros(4)
        var pad = ((w.count + 15) & ~15) - w.count
        if pad == 0 { pad = 16 }
        w.zeros(pad)
        w.u32(version)
        w.zeros(120)
        w.bytes(footMagic)
        return w.data
    }

    /// Cria uma entrada "P" de um bloco Properties70.
    private static func p70(_ name: String, _ type: String, _ label: String, _ flags: String, _ values: [Prop]) -> Node {
        Node("P", [.string(name), .string(type), .string(label), .string(flags)] + values)
    }

    // MARK: - Codificação binária

    private static func write(_ node: Node, to w: inout BinaryWriter) {
        let start = w.count
        w.u32(0) // endOffset (corrigido depois)
        w.u32(UInt32(node.props.count))
        w.u32(0) // tamanho da lista de propriedades (corrigido depois)
        let nameBytes = Array(node.name.utf8)
        w.u8(UInt8(nameBytes.count))
        w.bytes(nameBytes)
        let propStart = w.count
        for p in node.props { write(p, to: &w) }
        w.patchU32(UInt32(w.count - propStart), at: start + 8)
        if !node.children.isEmpty || node.props.isEmpty {
            for c in node.children { write(c, to: &w) }
            w.zeros(13)
        }
        w.patchU32(UInt32(w.count), at: start)
    }

    private static func write(_ p: Prop, to w: inout BinaryWriter) {
        switch p {
        case .bool(let v): w.u8(UInt8(ascii: "C")); w.u8(v ? 1 : 0)
        case .i16(let v): w.u8(UInt8(ascii: "Y")); w.u16(UInt16(bitPattern: v))
        case .i32(let v): w.u8(UInt8(ascii: "I")); w.i32(v)
        case .i64(let v): w.u8(UInt8(ascii: "L")); w.i64(v)
        case .f64(let v): w.u8(UInt8(ascii: "D")); w.f64(v)
        case .string(let s):
            let b = Array(s.utf8)
            w.u8(UInt8(ascii: "S")); w.u32(UInt32(b.count)); w.bytes(b)
        case .raw(let d):
            w.u8(UInt8(ascii: "R")); w.u32(UInt32(d.count)); w.bytes(d)
        case .f64Array(let a):
            w.u8(UInt8(ascii: "d")); w.u32(UInt32(a.count)); w.u32(0); w.u32(UInt32(a.count * 8))
            for v in a { w.f64(v) }
        case .i32Array(let a):
            w.u8(UInt8(ascii: "i")); w.u32(UInt32(a.count)); w.u32(0); w.u32(UInt32(a.count * 4))
            for v in a { w.i32(v) }
        }
    }
}
