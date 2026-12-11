import Foundation
import Metal
import simd
#if canImport(StandardCyborgFusion)
import StandardCyborgFusion
#endif

/// Algoritmos de reconstrução local por profundidade que o usuário pode escolher.
nonisolated enum DepthFusionAlgorithm: String, CaseIterable, Identifiable, Sendable {
    /// ICP ponto-a-plano + volume TSDF + Surface Nets (implementação própria, em Swift).
    case easy3D
    /// StandardCyborgFusion (MIT): fusão de surfels na GPU + malha Poisson.
    case standardCyborg

    var id: String { rawValue }

    var title: String {
        switch self {
        case .easy3D: "Easy3D (ICP + TSDF)"
        case .standardCyborg: "StandardCyborg (surfels + Poisson)"
        }
    }

    var detail: String {
        switch self {
        case .easy3D: "Algoritmo próprio em Swift. Malha fiel aos dados, cor por vértice."
        case .standardCyborg: "Biblioteca de código aberto da Standard Cyborg. Superfície mais lisa e fechada."
        }
    }

    static var available: [DepthFusionAlgorithm] {
        StandardCyborgFusionEngine.isAvailable ? allCases : [.easy3D]
    }
}

/// Reconstrução com o StandardCyborgFusion a partir das mesmas fotos HEIC com profundidade.
///
/// Cada foto vira um quadro BPLY (o formato de quadro bruto da biblioteca: metadados JSON, cor e
/// profundidade em float) que é entregue ao `SCOfflineReconstructionManager`; a nuvem de surfels
/// resultante vira malha com o `SCMeshingOperation` (Poisson). As poses que a biblioteca devolve
/// por quadro permitem reaproveitar a orientação (gravidade/EXIF) do pipeline próprio.
nonisolated enum StandardCyborgFusionEngine {

    static var isAvailable: Bool {
        #if canImport(StandardCyborgFusion)
        return MTLCreateSystemDefaultDevice() != nil
        #else
        return false
        #endif
    }

    /// Converte coordenadas da nossa câmera (x à direita, y para baixo, z para a frente, no
    /// referencial dos pixels do mapa de profundidade) para as da câmera do StandardCyborg nos
    /// quadros BPLY (eixos x/y girados 90°). Medido com fotos reais: a nuvem de cada quadro cai
    /// sobre a malha fundida com erro médio de poucos milímetros.
    static let cameraConvention = simd_float4x4(columns: (
        SIMD4(0, -1, 0, 0),
        SIMD4(1, 0, 0, 0),
        SIMD4(0, 0, 1, 0),
        SIMD4(0, 0, 0, 1)
    ))

    #if canImport(StandardCyborgFusion)
    static func run(images: [URL], name: String, settings: DepthFusionSettings,
                    load: (URL) -> DepthFrame?,
                    progress: (Double, String) -> Void) throws -> DepthFusionResult {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw DepthFusionError.emptyMesh
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("scfusion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let manager = SCOfflineReconstructionManager(device: device, commandQueue: queue,
                                                     maxThreadCount: Int32(max(2, ProcessInfo.processInfo.activeProcessorCount)))

        var poses = [simd_float4x4?](repeating: nil, count: images.count)
        var gravity = [SIMD3<Float>?](repeating: nil, count: images.count)
        var imageUp = [SIMD2<Float>](repeating: SIMD2(0, -1), count: images.count)
        var loaded = 0
        for (i, url) in images.enumerated() {
            try Task.checkCancellation()
            progress(0.8 * Double(i + 1) / Double(images.count), "Fundindo surfels (\(i + 1) de \(images.count))")
            // O quadro vai inteiro: o ICP da biblioteca usa o fundo (parede, móveis) como referência
            // estável e perde o rastreamento quando ele é recortado; ela mesma descarta o que fica longe.
            guard let frame = load(url) else { continue }
            loaded += 1
            gravity[i] = frame.gravity
            imageUp[i] = frame.imageUp
            let file = folder.appendingPathComponent("frame.ply")
            try writeBPLY(frame, to: file, timestamp: Double(i))
            let metadata = manager.accumulateFromBPLY(withPath: file.path)
            switch metadata.result {
            case .succeeded, .poorTracking:
                // Apesar do nome, viewMatrix leva a câmera da biblioteca para o mundo dela
                // (conferido com poses verdadeiras no teste sintético)
                poses[i] = metadata.viewMatrix * cameraConvention
            default:
                break
            }
        }
        let accepted = poses.compactMap { $0 }.count
        guard accepted >= 3 else { throw DepthFusionError.tooFewFrames(accepted) }
        _ = manager.finalize()

        progress(0.85, "Gerando malha (Poisson)")
        try Task.checkCancellation()
        let cloud = folder.appendingPathComponent("cloud.ply")
        let meshURL = folder.appendingPathComponent("mesh.ply")
        guard manager.writePointCloud(toPLYFile: cloud.path) else { throw DepthFusionError.emptyMesh }
        let meshing = SCMeshingOperation(inputPLYPath: cloud.path, outputPLYPath: meshURL.path)
        meshing.start()
        var worldMesh = try PLYReader.read(url: meshURL)
        worldMesh.name = name
        if settings.keepLargestPart { worldMesh = worldMesh.largestConnectedComponent() }
        guard worldMesh.triangles.count >= 4 else { throw DepthFusionError.emptyMesh }

        progress(0.97, "Colocando em pé")
        var messages: [String] = []
        if loaded > accepted { messages.append("\(loaded - accepted) foto(s) não se encaixaram e foram ignoradas.") }
        let orientation = DepthFusionPipeline.outputTransform(mesh: worldMesh, poses: poses, gravity: gravity, imageUp: imageUp)
        messages.append(orientation.message)
        var mesh = worldMesh
        mesh.apply(transform: orientation.transform)
        let b = mesh.bounds
        let shift = SIMD3((b.min.x + b.max.x) / 2, b.min.y, (b.min.z + b.max.z) / 2)
        mesh.positions = mesh.positions.map { $0 - shift }
        var transform = orientation.transform
        transform.columns.3 -= SIMD4(shift, 0)
        messages.append("StandardCyborg: \(accepted) fotos alinhadas, malha Poisson.")
        return DepthFusionResult(mesh: mesh, worldMesh: worldMesh, poses: poses,
                                 outputTransform: transform, messages: messages)
    }
    #endif

    /// Grava o quadro no formato BPLY do StandardCyborg: cabeçalho PLY, metadados JSON, cores
    /// (r, g, b em float 0–1) e profundidade em metros (NaN onde não há medida).
    static func writeBPLY(_ f: DepthFrame, to url: URL, timestamp: Double) throws {
        let k = f.intrinsics
        // Intrínsecos já na resolução do mapa de profundidade (matriz em colunas)
        let camera: [String: Any] = [
            "nominalIntrinsicMatrix": [k.fx, 0, 0, 0, k.fy, 0, k.cx, k.cy, 1],
            "intrinsicMatrixReferenceSize": [Float(f.width), Float(f.height)],
            "focalLengthScaleFactor": 1.0,
            "extrinsicMatrix": [1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0],
        ]
        let meta: [String: Any] = ["color_space": "sRGB", "timestamp": timestamp,
                                   "camera_intrinsics": camera, "width": f.width, "height": f.height]
        let json = try JSONSerialization.data(withJSONObject: meta)
        let n = f.width * f.height
        let header = "ply\nformat binary_little_endian 1.0\ncomment StandardCyborgFusionVersion 1.0\n"
            + "element metadata \(json.count)\nproperty uchar char\n"
            + "element color \(n)\nproperty float r\nproperty float g\nproperty float b\n"
            + "element depth \(n)\nproperty float d\nend_header\n"
        var data = Data(header.utf8)
        data.reserveCapacity(data.count + json.count + n * 16)
        data.append(json)
        var colors = [Float](repeating: 0.5, count: n * 3)
        if f.rgb.count == n {
            for i in 0..<n {
                colors[i * 3] = Float(f.rgb[i].x) / 255
                colors[i * 3 + 1] = Float(f.rgb[i].y) / 255
                colors[i * 3 + 2] = Float(f.rgb[i].z) / 255
            }
        }
        colors.withUnsafeBytes { data.append(contentsOf: $0) }
        let depth = f.depth.map { $0 > 0 ? $0 : Float.nan }
        depth.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url)
    }
}
