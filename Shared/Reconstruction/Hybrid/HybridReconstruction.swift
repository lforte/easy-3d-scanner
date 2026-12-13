import Foundation
import ImageIO
import simd

/// Ajustes do protótipo híbrido.
nonisolated struct HybridSettings: Sendable {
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

/// Relatório de uma reconstrução híbrida.
nonisolated struct HybridReport: Sendable {
    var stageTimes: [(stage: String, seconds: Double)] = []
    var frameCount = 0
    var framesWithDepth = 0
    var registeredFrames = 0
    var sfmPoints = 0
    var reprojectionError: Double?
    var scale: Float = 0
    var scaleSpread: Float = 0
    var scaleInliers = 0
    var scaleSamples = 0
    /// A escala veio da consistência da profundidade entre fotos (fonte de poses sem pontos 3D).
    var scaleFromDepthConsistency = false
    /// As poses já vieram em metros (ORB + ICP na profundidade): a escala não foi ajustada.
    var metricPoses = false
    /// Fonte das poses (COLMAP, fotogrametria da Apple, ORB + ICP no aparelho).
    var poseSource: String?
    /// Desvio entre a profundidade TrueDepth e a superfície fundida (mediana, metros): mede se as
    /// poses da fotogrametria + escala casam com a profundidade.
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
        if metricPoses {
            if let e = reprojectionError {
                lines.append(String(format: "Pontos de interesse: %d observações, erro de reprojeção mediano %.2f px", sfmPoints, e))
            }
        } else {
            var sfm = "Fotogrametria: \(sfmPoints) pontos 3D"
            if let e = reprojectionError { sfm += String(format: ", erro de reprojeção médio %.2f px", e) }
            lines.append(sfm)
        }
        if let poseSource { lines.append("Poses: \(poseSource)") }
        if metricPoses {
            lines.append("Escala: poses já em metros (calculadas com a profundidade TrueDepth)")
        } else if scaleFromDepthConsistency {
            lines.append(String(format: "Escala: ×%.3f pela consistência da profundidade (erro médio %.1f mm em %d pares de fotos)",
                                scale, scaleSpread * 1000, scaleSamples))
        } else {
            lines.append(String(format: "Escala: %.4f m/unidade (desvio %.1f%%, %d de %d observações)",
                                scale, scaleSpread * 100, scaleInliers, scaleSamples))
        }
        if let r = depthResidual { lines.append(String(format: "Profundidade × superfície: %.2f mm (mediana)", r * 1000)) }
        lines.append(String(format: "Malha: %d triângulos, voxel %.1f mm", triangles, voxelSize * 1000))
        lines.append(String(format: "Textura: %d fotos, %.0f%% da superfície", texturePhotos, textureCoverage * 100))
        let times = stageTimes.map { String(format: "%@ %.1f s", $0.stage, $0.seconds) }.joined(separator: " · ")
        lines.append(String(format: "Tempo total: %.1f s (%@)", totalSeconds, times))
        return lines.joined(separator: "\n")
    }
}

nonisolated struct HybridResult: Sendable {
    /// Malha final: em pé, base na origem, metros, texturizada quando possível.
    var mesh: ScanMesh
    /// Malha no referencial da fotogrametria (escala métrica), antes de pôr em pé.
    var worldMesh: ScanMesh
    /// Câmera → mundo de cada foto, em metros.
    var poses: [simd_float4x4?]
    var report: HybridReport
}

nonisolated enum HybridReconstructionError: LocalizedError {
    case noDepthPhotos
    case tooFewPoses(Int)
    case noScale
    case emptyMesh

    var errorDescription: String? {
        switch self {
        case .noDepthPhotos: return "As fotos não têm profundidade TrueDepth embutida."
        case .tooFewPoses(let n): return "A fotogrametria registrou só \(n) fotos."
        case .noScale: return "Não foi possível ajustar a escala pela profundidade."
        case .emptyMesh: return "A fusão não gerou superfície."
        }
    }
}

/// Protótipo híbrido de reconstrução TrueDepth:
///
/// 1. **Captura**: fotos HEIC com a profundidade TrueDepth, os intrínsecos e a gravidade (já gravados pelo app);
/// 2. **Poses** pela fotogrametria (COLMAP no Mac), que não se perde como o rastreamento quadro a quadro,
///    com a escala métrica ajustada pela profundidade TrueDepth;
/// 3. **Malha**: fusão TSDF das profundidades na GPU (Metal) + Surface Nets (marching cubes dual);
/// 4. **Textura**: a melhor foto para cada parte (seleção de vistas por MRF e nivelamento de cor,
///    a ideia do mvs-texturing), em vez da média borrada das cores.
nonisolated enum HybridReconstruction {

    typealias Progress = (Double, String) -> Void
    /// Calcula as poses (sem escala) a partir das fotos, dos quadros sem distorção e dos quadros recortados ao objeto.
    typealias PoseSolver = (_ images: [URL], _ frames: [DepthFrame?], _ foreground: [DepthFrame?]) async throws -> SfMPoses

    static func run(images: [URL], name: String, settings: HybridSettings = HybridSettings(),
                    solver: PoseSolver, textureFolder: URL? = nil,
                    progress: Progress = { _, _ in }) async throws -> HybridResult {
        var report = HybridReport()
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
        guard report.framesWithDepth > 0 else { throw HybridReconstructionError.noDepthPhotos }
        let foreground = frames.map { frame -> DepthFrame? in
            guard var f = frame else { return nil }
            guard f.isolateForeground(band: settings.foregroundBand, maxDepth: settings.maxDepth) != nil else { return nil }
            if let top = settings.keepTopHeight { f.keepTop(height: top) }
            return f
        }
        lap("Leitura")

        // 2. Poses pela fotogrametria + escala pela profundidade
        progress(0.08, "Calculando as posições da câmera")
        let sfm = try await solver(images, frames, foreground)
        report.registeredFrames = sfm.poses.compactMap { $0 }.count
        report.sfmPoints = sfm.pointCount
        report.reprojectionError = sfm.meanReprojectionError
        guard report.registeredFrames >= 3 else { throw HybridReconstructionError.tooFewPoses(report.registeredFrames) }
        lap("Poses")
        report.poseSource = sfm.source
        let fit: SfMScale.Fit
        if sfm.isMetric {
            fit = SfMScale.Fit(scale: 1, spread: 0, inliers: 0, samples: 0)
            report.metricPoses = true
        } else if sfm.observations.allSatisfy(\.isEmpty) {
            // Fonte de poses sem pontos 3D (fotogrametria da Apple): ela usa a profundidade, mas a escala
            // saiu 5–10% maior na captura real; ajusta pela consistência da profundidade entre fotos.
            guard let f = SfMScale.fitByDepthConsistency(poses: sfm.poses, frames: foreground) else {
                throw HybridReconstructionError.noScale
            }
            fit = f
            report.scaleFromDepthConsistency = true
        } else {
            guard let f = SfMScale.fit(sfm, frames: frames) else { throw HybridReconstructionError.noScale }
            fit = f
        }
        report.scale = fit.scale
        report.scaleSpread = fit.spread
        report.scaleInliers = fit.inliers
        report.scaleSamples = fit.samples
        let poses = SfMScale.scaled(sfm.poses, by: fit.scale).enumerated().map { i, p in frames[i] == nil ? nil : p }

        // 3. Fusão TSDF
        progress(0.55, "Fundindo a profundidade")
        var points: [SIMD3<Float>] = []
        for (i, pose) in poses.enumerated() {
            guard let pose, let f = foreground[i] else { continue }
            let cloud = f.pointCloud(stride: 8)
            points += cloud.points.map { pose.transformPoint($0) }
        }
        guard let bounds = robustBounds(points, padding: 0.02) else { throw HybridReconstructionError.emptyMesh }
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
        guard worldMesh.triangles.count >= 4 else { throw HybridReconstructionError.emptyMesh }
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
        return HybridResult(mesh: mesh, worldMesh: worldMesh, poses: poses, report: report)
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

    /// Caixa que contém quase todos os pontos (ignora 0,5% de cada lado por eixo), com folga.
    static func robustBounds(_ points: [SIMD3<Float>], padding: Float) -> (min: SIMD3<Float>, max: SIMD3<Float>)? {
        guard points.count >= 10 else { return nil }
        var lo = SIMD3<Float>.zero, hi = SIMD3<Float>.zero
        for axis in 0..<3 {
            let values = points.map { $0[axis] }.sorted()
            let cut = values.count / 200
            lo[axis] = values[cut] - padding
            hi[axis] = values[values.count - 1 - cut] + padding
        }
        return (lo, hi)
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
                                 report: inout HybridReport) -> simd_float4x4 {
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
