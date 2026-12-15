import Foundation
import ImageIO
import simd

/// Ajustes da reconstrução por reprojeção.
nonisolated struct ReprojectionSettings: Sendable {
    /// Espessura da faixa de profundidade mantida a partir do ponto mais próximo (metros).
    var foregroundBand: Float = 0.25
    var maxDepth: Float = 1.2
    /// Mantém só esta altura a partir do topo (metros); `nil` = objeto inteiro. A cabeça (28 cm) é o
    /// padrão: o tronco se mexe em relação a ela quando a pessoa segura o celular.
    var keepTopHeight: Float? = 0.28
    /// Limite de voxels do TSDF (12 bytes por voxel na GPU).
    var maxVoxels = 4_000_000
    var minVoxelSize: Float = 0.001
    /// Fusão na GPU (Metal); `false` = versão em CPU (referência).
    var useGPU = true
    var keepLargestPart = true
    var makeTexture = true
    var texture = PhotoTexturer.Settings()
}

/// Tempos e números de cada etapa, para o relatório.
nonisolated struct ReprojectionReport: Sendable {
    var stageTimes: [(stage: String, seconds: Double)] = []
    var frameCount = 0
    var framesWithDepth = 0
    var registeredFrames = 0
    /// Observações de pontos de interesse usadas no ajuste das poses.
    var observations = 0
    /// Erro de reprojeção mediano (pixels do mapa de profundidade).
    var reprojectionError: Double = 0
    /// Desvio entre a profundidade TrueDepth e a superfície fundida (mediana, metros): mede se as
    /// poses casam com a profundidade.
    var depthResidual: Float?
    var voxelSize: Float = 0
    var triangles = 0
    var textureCoverage: Double = 0
    var texturePhotos = 0
    var messages: [String] = []

    var totalSeconds: Double { stageTimes.reduce(0) { $0 + $1.seconds } }

    /// Tempo total e de cada etapa, uma linha por etapa (para mostrar na tela).
    var timingLines: [String] {
        [String(format: "Total: %.1f s", totalSeconds)] + stageTimes.map { String(format: "%@: %.1f s", $0.stage, $0.seconds) }
    }

    var summary: String {
        var lines: [String] = []
        lines.append("Fotos: \(frameCount) (com profundidade: \(framesWithDepth), com pose: \(registeredFrames))")
        lines.append(String(format: "Pontos de interesse: %d observações, erro de reprojeção mediano %.2f px", observations, reprojectionError))
        if let r = depthResidual { lines.append(String(format: "Profundidade × superfície: %.2f mm (mediana)", r * 1000)) }
        lines.append(String(format: "Malha: %d triângulos, voxel %.1f mm", triangles, voxelSize * 1000))
        lines.append(String(format: "Textura: %d fotos, %.0f%% da superfície", texturePhotos, textureCoverage * 100))
        let times = stageTimes.map { String(format: "%@ %.1f s", $0.stage, $0.seconds) }.joined(separator: " · ")
        lines.append(String(format: "Tempo total: %.1f s (%@)", totalSeconds, times))
        return lines.joined(separator: "\n")
    }
}

nonisolated struct ReprojectionResult: Sendable {
    /// Malha final: em pé, base na origem, metros, texturizada quando possível.
    var mesh: ScanMesh
    /// Malha no referencial da primeira foto, antes de pôr em pé.
    var worldMesh: ScanMesh
    /// Câmera → mundo de cada foto, em metros.
    var poses: [simd_float4x4?]
    var report: ReprojectionReport
}

/// Reconstrução TrueDepth por pontos de interesse em todos os pares de fotos, sem a fotogrametria da
/// Apple (que exige LiDAR no iPhone). É o método mais rápido do app no aparelho:
///
/// 1. **Leitura**: fotos HEIC com a profundidade TrueDepth, os intrínsecos e a gravidade;
/// 2. **Poses** (`FeaturePoseSolver`): ORB em todos os pares + RANSAC 3D + ajuste global por reprojeção,
///    já em metros;
/// 3. **Malha**: fusão TSDF das profundidades na GPU (Metal) + Surface Nets (marching cubes dual);
/// 4. **Textura**: a melhor foto para cada parte (seleção de vistas por MRF e nivelamento de cor,
///    a ideia do mvs-texturing), em vez da média borrada das cores.
nonisolated enum ReprojectionReconstruction {

    typealias Progress = (Double, String) -> Void

    static func run(images: [URL], name: String, settings: ReprojectionSettings = ReprojectionSettings(),
                    textureFolder: URL? = nil,
                    progress: Progress = { _, _ in }) throws -> ReprojectionResult {
        var report = ReprojectionReport()
        report.frameCount = images.count
        var clock = Date()
        func lap(_ stage: String) {
            report.stageTimes.append((stage, Date().timeIntervalSince(clock)))
            clock = Date()
        }

        // 1. Quadros (profundidade sem distorção + cor reduzida + intrínsecos + gravidade)
        progress(0.02, "Lendo as fotos")
        var frames = [DepthFrame?](repeating: nil, count: images.count)
        frames.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: images.count) { i in
                out[i] = CaptureFrameIO.loadFrame(from: images[i])
            }
        }
        report.framesWithDepth = frames.compactMap { $0 }.count
        guard report.framesWithDepth > 0 else { throw DepthFusionError.noDepthPhotos }
        let foreground = frames.map { frame -> DepthFrame? in
            guard var f = frame else { return nil }
            guard f.isolateForeground(band: settings.foregroundBand, maxDepth: settings.maxDepth) != nil else { return nil }
            if let top = settings.keepTopHeight { f.keepTop(height: top) }
            return f
        }
        lap("Leitura")

        // 2. Poses pelos pontos de interesse (em metros)
        progress(0.08, "Calculando as posições da câmera")
        let solved = try FeaturePoseSolver.solve(foreground: foreground,
                                                 progress: { f, s in progress(0.08 + 0.45 * f, s) })
        let poses = solved.poses.enumerated().map { i, p in frames[i] == nil ? nil : p }
        report.registeredFrames = poses.compactMap { $0 }.count
        report.observations = solved.observationCount
        report.reprojectionError = solved.reprojectionError
        guard report.registeredFrames >= 3 else { throw DepthFusionError.tooFewFrames(report.registeredFrames) }
        lap("Poses")

        // 3. Fusão TSDF
        progress(0.55, "Fundindo a profundidade")
        var points: [SIMD3<Float>] = []
        for (i, pose) in poses.enumerated() {
            guard let pose, let f = foreground[i] else { continue }
            let cloud = f.pointCloud(stride: 8)
            points += cloud.points.map { pose.transformPoint($0) }
        }
        guard let bounds = DepthFusionSupport.robustBounds(points, padding: 0.02) else { throw DepthFusionError.emptyMesh }
        let layout = TSDFVolume.fitting(min: bounds.min, max: bounds.max, maxVoxels: settings.maxVoxels,
                                        minVoxelSize: settings.minVoxelSize)
        var volume: TSDFVolume
        if settings.useGPU, let gpu = try? MetalTSDFIntegrator(layout: layout) {
            for (i, pose) in poses.enumerated() {
                guard let pose, let f = foreground[i] else { continue }
                try gpu.integrate(f, cameraToWorld: pose)
            }
            volume = gpu.makeVolume()
            lap("Fusão TSDF (GPU)")
        } else {
            volume = layout
            for (i, pose) in poses.enumerated() {
                guard let pose, let f = foreground[i] else { continue }
                volume.integrate(f, cameraToWorld: pose)
            }
            lap("Fusão TSDF (CPU)")
        }
        report.voxelSize = volume.voxelSize
        var worldMesh = volume.extractMesh(name: name)
        if settings.keepLargestPart { worldMesh = worldMesh.largestConnectedComponent() }
        guard worldMesh.triangles.count >= 4 else { throw DepthFusionError.emptyMesh }
        report.triangles = worldMesh.triangles.count
        report.depthResidual = depthResidual(volume: volume, frames: foreground, poses: poses)
        lap("Malha")

        // Orientação final (em pé, frente para +Z, base na origem)
        let upright = uprightTransform(mesh: worldMesh, poses: poses, frames: frames, report: &report)

        // 4. Textura
        var mesh = worldMesh
        if settings.makeTexture {
            progress(0.7, "Texturizando")
            do {
                let sizes = images.map(photoSize)
                let textured = try PhotoTexturer.texture(
                    mesh: worldMesh, poses: poses, settings: settings.texture,
                    camera: { i in
                        guard let f = frames[i], let s = sizes[i] else { return nil }
                        return TextureCamera(intrinsics: f.intrinsics, width: f.width, height: f.height, rgb: f.rgb,
                                             imageWidth: s.x, imageHeight: s.y, lens: f.lens)
                    },
                    image: { CaptureFrameIO.loadPhoto(from: images[$0]) },
                    progress: { f, s in progress(0.7 + 0.29 * f, s) })
                if let textured {
                    let folder = textureFolder ?? FileManager.default.temporaryDirectory
                        .appendingPathComponent("textura-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let url = folder.appendingPathComponent("\(MeshExporter.sanitized(name))_atlas.png")
                    try textured.atlas.writePNG(to: url)
                    mesh = textured.mesh
                    mesh.textureURL = url
                    report.textureCoverage = textured.coverage
                    report.texturePhotos = textured.usedPhotos
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                report.messages.append("Não foi possível criar a textura: \(error.localizedDescription)")
            }
            lap("Textura")
        }
        mesh.apply(transform: upright)
        progress(1, "Pronto")
        return ReprojectionResult(mesh: mesh, worldMesh: worldMesh, poses: poses, report: report)
    }

    // MARK: - Auxiliares

    /// Tamanho da foto em resolução cheia (sem aplicar a orientação EXIF).
    static func photoSize(_ url: URL) -> SIMD2<Int>? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0 else { return nil }
        return SIMD2(w, h)
    }

    /// Mediana de |TSDF| (em metros) no ponto medido de cada pixel (1 a cada 4), voxel mais próximo.
    /// Perto de zero quando todas as profundidades caem sobre a mesma superfície.
    static func depthResidual(volume: TSDFVolume, frames: [DepthFrame?], poses: [simd_float4x4?]) -> Float? {
        var values: [Float] = []
        for (i, pose) in poses.enumerated() {
            guard let pose, let f = frames[i] else { continue }
            for p in f.pointCloud(stride: 4).points {
                let q = (pose.transformPoint(p) - volume.origin) / volume.voxelSize
                let x = Int(q.x.rounded()), y = Int(q.y.rounded()), z = Int(q.z.rounded())
                guard x >= 0, y >= 0, z >= 0, x < volume.dims.x, y < volume.dims.y, z < volume.dims.z else { continue }
                let s = volume.sample(x, y, z)
                guard s.weight >= 3, abs(s.tsdf) < 1 else { continue }
                values.append(abs(s.tsdf) * volume.truncation)
            }
        }
        guard values.count > 100 else { return nil }
        values.sort()
        return values[values.count / 2]
    }

    /// Em pé pela gravidade (com o sinal conferido pelo "para cima" EXIF das fotos), frente para +Z e
    /// base centrada na origem.
    static func uprightTransform(mesh: ScanMesh, poses: [simd_float4x4?], frames: [DepthFrame?],
                                 report: inout ReprojectionReport) -> simd_float4x4 {
        var rotation: simd_quatf?
        var rotations: [simd_quatf] = [], translations: [SIMD3<Float>] = [], vectors: [SIMD3<Float>] = []
        for (i, pose) in poses.enumerated() {
            guard let pose, let g = frames[i]?.gravity, simd_length(g) > 0.1 else { continue }
            rotations.append(simd_quatf(pose.upperLeft3x3))
            translations.append(pose.translation)
            vectors.append(simd_normalize(g))
        }
        if vectors.count >= 5, let result = UprightEstimator.estimate(rotations: rotations, translations: translations, gravity: vectors) {
            rotation = result.rotation
            report.messages.append("Modelo em pé pela gravidade de \(result.cameraCount) fotos.")
        }
        // "Para cima" médio das fotos (orientação EXIF), no mundo
        var exifUp = SIMD3<Float>.zero
        for (i, pose) in poses.enumerated() {
            guard let pose, let f = frames[i] else { continue }
            exifUp += pose.upperLeft3x3 * SIMD3(f.imageUp.x, f.imageUp.y, 0)
        }
        if let r = rotation, simd_length(exifUp) > 0, r.act(simd_normalize(exifUp)).y < -0.3 {
            rotation = simd_quatf(angle: .pi, axis: SIMD3(0, 0, 1)) * r
            report.messages.append("Orientação corrigida pelo \"para cima\" das fotos.")
        }
        if rotation == nil, simd_length(exifUp) > 0 {
            rotation = simd_quatf(from: simd_normalize(exifUp), to: SIMD3(0, 1, 0))
            report.messages.append("Modelo em pé pelo \"para cima\" das fotos.")
        }
        let q = rotation ?? simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
        // Gira em torno de Y para a primeira câmera ficar em +Z
        var yaw: Float = 0
        if let first = poses.first(where: { $0 != nil }) ?? nil, !mesh.positions.isEmpty {
            let center = mesh.positions.reduce(.zero, +) / Float(mesh.positions.count)
            let toCamera = q.act(first.translation - center)
            if toCamera.x * toCamera.x + toCamera.z * toCamera.z > 1e-8 { yaw = atan2(toCamera.x, toCamera.z) }
        }
        var m = simd_float4x4(simd_quatf(angle: -yaw, axis: SIMD3(0, 1, 0)) * q)
        var probe = mesh
        probe.apply(transform: m)
        let b = probe.bounds
        m.columns.3 -= SIMD4((b.min.x + b.max.x) / 2, b.min.y, (b.min.z + b.max.z) / 2, 0)
        return m
    }
}
