import Foundation
import SceneKit
import simd

/// Constrói uma cena SceneKit a partir de uma `ScanMesh`, com suporte a cores por vértice,
/// textura e nuvem de pontos (o RealityKit ainda não exibe cores por vértice sem shaders próprios).
nonisolated enum ScanMeshScene {

    static func makeScene(for mesh: ScanMesh) -> SCNScene {
        let scene = SCNScene()
        let node = SCNNode(geometry: geometry(for: mesh))
        // Centraliza e coloca o objeto "em pé" sobre a origem
        let b = mesh.bounds
        let center = (b.min + b.max) / 2
        node.position = SCNVector3(-center.x, -b.min.y, -center.z)
        scene.rootNode.addChildNode(node)

        // Câmera enquadrando o objeto
        let radius = max(simd_length(b.max - b.min) / 2, 0.01)
        let camera = SCNCamera()
        camera.zNear = Double(radius) * 0.01
        camera.zFar = Double(radius) * 100
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, (b.max.y - b.min.y) * 0.6, radius * 2.6)
        cameraNode.look(at: SCNVector3(0, (b.max.y - b.min.y) * 0.4, 0))
        cameraNode.name = "camera"
        scene.rootNode.addChildNode(cameraNode)

        // Luz ambiente + direcional suave
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 500
        scene.rootNode.addChildNode(ambient)
        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.intensity = 700
        key.eulerAngles = SCNVector3(-Float.pi / 4, Float.pi / 4, 0)
        scene.rootNode.addChildNode(key)
        return scene
    }

    static func geometry(for mesh: ScanMesh) -> SCNGeometry {
        var sources = [SCNGeometrySource(vertices: mesh.positions.map { SCNVector3($0.x, $0.y, $0.z) })]
        if mesh.hasNormals {
            sources.append(SCNGeometrySource(normals: mesh.normals.map { SCNVector3($0.x, $0.y, $0.z) }))
        }
        if mesh.hasTexture {
            // SceneKit usa origem da textura no canto superior esquerdo
            sources.append(SCNGeometrySource(textureCoordinates: mesh.uvs.map { CGPoint(x: CGFloat($0.x), y: CGFloat(1 - $0.y)) }))
        }
        if mesh.hasColors {
            let data = mesh.colors.withUnsafeBufferPointer { buf in
                Data(bytes: buf.baseAddress!, count: buf.count * MemoryLayout<SIMD3<Float>>.stride)
            }
            sources.append(SCNGeometrySource(data: data, semantic: .color, vectorCount: mesh.colors.count,
                                             usesFloatComponents: true, componentsPerVector: 3,
                                             bytesPerComponent: 4, dataOffset: 0,
                                             dataStride: MemoryLayout<SIMD3<Float>>.stride))
        }

        let element: SCNGeometryElement
        if mesh.isPointCloud {
            let idx = (0..<UInt32(mesh.positions.count)).map { $0 }
            element = SCNGeometryElement(indices: idx, primitiveType: .point)
            element.pointSize = 3
            element.minimumPointScreenSpaceRadius = 1
            element.maximumPointScreenSpaceRadius = 4
        } else {
            let idx = mesh.triangles.flatMap { [$0.x, $0.y, $0.z] }
            element = SCNGeometryElement(indices: idx, primitiveType: .triangles)
        }

        let geometry = SCNGeometry(sources: sources, elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .lambert
        material.isDoubleSided = true
        if mesh.hasTexture, let url = mesh.textureURL {
            material.diffuse.contents = url
        } else if !mesh.hasColors {
            material.diffuse.contents = CGColor(gray: 0.75, alpha: 1)
        }
        geometry.materials = [material]
        return geometry
    }
}
