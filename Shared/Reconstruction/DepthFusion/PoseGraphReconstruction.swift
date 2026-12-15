import Foundation
import simd

/// Ajustes da reconstrução por ICP + grafo de poses.
nonisolated struct PoseGraphSettings: Sendable {
    /// Recorte do objeto, ICP e TSDF da fusão de profundidade.
    var depth = DepthFusionSettings()
    var orb = ORBDetector.Parameters()
    var matcher = FeatureMatcher.Parameters()
    var ransac = RigidRANSAC.Parameters()
    /// Cada foto é ligada às `sequentialNeighbors` seguintes.
    var sequentialNeighbors = 3
    /// Fechamentos de laço testados por foto (os mais parecidos pela pose aproximada).
    var loopCandidatesPerFrame = 3
    /// Diferença máxima de ângulo de vista para tentar um laço.
    var loopMaxAngleDegrees: Float = 30
    /// Distância mínima na sequência para uma ligação contar como laço.
    var loopMinGap = 5
    /// Pares de pontos por ligação no grafo de poses.
    var edgeSamples = 400
    /// Só a parte de cima do objeto (metros abaixo do ponto mais alto). O padrão (28 cm) guarda cabeça
    /// e pescoço: na captura real a pessoa segura o celular e o tronco se mexe em relação à cabeça, o
    /// que duplicava o rosto. Objetos com menos de 28 cm de altura ficam inteiros.
    /// `nil` = objeto inteiro (dentro da faixa de profundidade).
    var keepTopHeight: Float? = 0.28
    /// Maior raio de busca do ICP quando o palpite vem dos pontos de interesse (metros).
    var fineICPStartDistance: Float = 0.01
    /// Peso dos pares de pontos de interesse (ponto-a-ponto, mais ruidosos que os do ICP).
    var featureEdgeWeight: Float = 0.2
    /// Critérios mais rígidos para aceitar um laço.
    var loopMinInlierFraction: Float = 0.4
    var loopMaxRMSE: Float = 0.003
    /// Laços por aparência: compara as fotos a cada `appearanceStride` (casamento + RANSAC) sem
    /// depender das poses encadeadas, que derivam numa volta de 360° (a pessoa girando na cadeira).
    var appearanceStride = 3
    var appearanceMinInliers = 20
    /// Ângulo máximo (graus) entre a gravidade prevista por uma ligação e a medida na outra foto.
    var maxGravityErrorDegrees: Float = 12
    /// Espaço livre: fração máxima de pontos que caem na frente da superfície vista pela outra foto
    /// (lugar que ela viu vazio) e a folga usada nessa conta (metros).
    var maxFreeSpaceViolation: Float = 0.1
    var freeSpaceMargin: Float = 0.015
    /// Quantas fotos precisam ver um voxel para ele virar superfície (tira pontos soltos e lascas).
    var meshMinWeight: Float = 3
    var poseGraph = PoseGraphOptimizer.Parameters()
    var texture = PhotoTexturer.Settings()
    /// Gera a textura (etapa 6). Sem ela a malha sai com cor por vértice do TSDF.
    var makeTexture = true
}

/// Tempos e números de cada etapa, para o relatório.
nonisolated struct PoseGraphReport: Sendable {
    var stageTimes: [(stage: String, seconds: Double)] = []
    var frameCount = 0
    var framesWithObject = 0
    var registeredFrames = 0
    var usedProvidedPoses = false
    var meanFeatures: Double = 0
    var sequentialPairsTried = 0
    var sequentialEdges = 0
    var featureInitializedEdges = 0
    var meanRansacInliers: Double = 0
    var loopPairsTried = 0
    var loopEdges = 0
    /// Ligações descartadas por girar a gravidade de forma incoerente.
    var gravityRejected = 0
    var poseGraph: PoseGraphOptimizer.Report?
    var voxelSize: Float = 0
    var triangles = 0
    var textureCoverage: Double = 0
    var texturePhotos = 0
    var messages: [String] = []

    var totalSeconds: Double { stageTimes.reduce(0) { $0 + $1.seconds } }

    /// Texto curto em pt-BR com os números principais.
    var summary: String {
        var lines: [String] = []
        lines.append("Fotos: \(frameCount) (\(framesWithObject) com objeto, \(registeredFrames) alinhadas)")
        lines.append(usedProvidedPoses ? "Alinhamento inicial: poses da câmera (ARKit)" : "Alinhamento inicial: sem poses do ARKit (pontos de interesse + centroide)")
        lines.append(String(format: "Pontos de interesse: %.0f por foto; inliers do RANSAC: %.1f por par", meanFeatures, meanRansacInliers))
        lines.append("Ligações sequenciais: \(sequentialEdges) de \(sequentialPairsTried) (\(featureInitializedEdges) iniciadas pelos pontos de interesse)")
        lines.append("Laços: \(loopEdges) aceitos de \(loopPairsTried) testados")
        if gravityRejected > 0 { lines.append("Ligações recusadas pela gravidade: \(gravityRejected)") }
        if let g = poseGraph {
            lines.append(String(format: "Grafo de poses: erro %.2f → %.2f mm; %d laços mantidos, %d removidos",
                                g.initialRMSE * 1000, g.finalRMSE * 1000, g.keptLoops, g.removedLoops))
        }
        lines.append(String(format: "Malha: %d triângulos, voxel %.2f mm", triangles, voxelSize * 1000))
        lines.append(String(format: "Textura: %d fotos, %.0f%% da superfície", texturePhotos, textureCoverage * 100))
        for t in stageTimes { lines.append(String(format: "  %@: %.2f s", t.stage, t.seconds)) }
        lines.append(String(format: "Total: %.1f s", totalSeconds))
        return lines.joined(separator: "\n")
    }
}

nonisolated struct PoseGraphResult: Sendable {
    /// Malha final (em pé, base na origem, metros), texturizada quando possível.
    var mesh: ScanMesh
    /// Malha no referencial do mundo das poses.
    var worldMesh: ScanMesh
    /// Pose de cada foto (câmera → mundo), `nil` = não alinhada.
    var poses: [simd_float4x4?]
    var report: PoseGraphReport
}

/// Reconstrução TrueDepth por ICP + grafo de poses, em 6 etapas. Aproveita mais fotos que a
/// `ReprojectionReconstruction` quando há poucos pontos de interesse (nuca, cabelo), porque o ICP usa a
/// forma e não só a textura; em troca é mais lenta:
///
/// 1. **Alinhamento aproximado** ("rough alignment"): poses da câmera do ARKit quando a captura
///    as traz (`IMG_xxxx.pose.json`); senão, uma estimativa pelo centroide do objeto;
/// 2. **Detecção de pontos de interesse** ("feature detection"): ORB (FAST + BRIEF girado), só
///    onde há profundidade do objeto;
/// 3. **Casamento** ("feature matching"): Hamming com razão de Lowe e verificação mútua, depois
///    RANSAC 3D–3D com a profundidade dos pontos (dá o movimento entre as fotos);
/// 4. **Alinhamento das nuvens** ("cloud alignment"): ICP ponto-a-plano em cada ligação, a partir
///    do RANSAC ou do alinhamento aproximado, fechamentos de laço e otimização global (grafo de poses);
/// 5. **Malha** ("meshing"): fusão TSDF com as poses otimizadas + Surface Nets (marching cubes dual);
/// 6. **Textura** ("texturing"): melhor foto por triângulo, ilhas recortadas da foto em resolução
///    cheia e nivelamento de brilho nas emendas.
nonisolated enum PoseGraphReconstruction {

    typealias Progress = (Double, String) -> Void

    /// Dados de uma foto usados no alinhamento (a profundidade cheia é relida na fusão).
    struct PreparedFrame: Sendable {
        var cloud: PointCloud
        var features: FeatureSet
        /// Ponto 3D (câmera) de cada ponto de interesse; `nil` sem profundidade confiável.
        var featurePoints: [SIMD3<Float>?]
        var gravity: SIMD3<Float>?
        var imageUp: SIMD2<Float>
        var providedPose: simd_float4x4?
        var centroid: SIMD3<Float>
        /// Profundidade reduzida (1 a cada `coarseStep` pixels) para a checagem de espaço livre.
        var coarseDepth: [Float] = []
        var coarseWidth = 0
        var coarseHeight = 0
        var coarseIntrinsics = PinholeIntrinsics(fx: 1, fy: 1, cx: 0, cy: 0)
    }

    static let coarseStep = 4

    /// Fonte dos quadros: profundidade + cor, pose do ARKit (opcional) e fotos para a textura.
    struct FrameSource: Sendable {
        var count: Int
        var depthFrame: @Sendable (Int) -> DepthFrame?
        var providedPose: @Sendable (Int) -> simd_float4x4? = { _ in nil }
        var textureCamera: @Sendable (Int) -> TextureCamera? = { _ in nil }
        var photo: @Sendable (Int) -> RGBAImage? = { _ in nil }

        /// Fotos HEIC (com profundidade embutida) de uma captura TrueDepth.
        static func images(_ images: [URL], correctingLens lens: Bool = true) -> FrameSource {
            FrameSource(count: images.count,
                        depthFrame: { CaptureFrameIO.loadFrame(from: images[$0], correctingLens: lens) },
                        providedPose: { PoseGraphReconstruction.providedPose(forImage: images[$0]) },
                        textureCamera: { CaptureFrameIO.textureCamera(from: images[$0], correctingLens: lens) },
                        photo: { CaptureFrameIO.loadPhoto(from: images[$0]) })
        }
    }

    /// Roda a pipeline nas fotos HEIC (com profundidade embutida) de uma captura TrueDepth.
    static func run(images: [URL], name: String, settings: PoseGraphSettings = PoseGraphSettings(),
                    textureFolder: URL? = nil, progress: Progress = { _, _ in }) throws -> PoseGraphResult {
        try run(source: .images(images, correctingLens: settings.depth.correctLensDistortion), name: name,
                settings: settings, textureFolder: textureFolder, progress: progress)
    }

    static func run(source: FrameSource, name: String, settings: PoseGraphSettings = PoseGraphSettings(),
                    textureFolder: URL? = nil, progress: Progress = { _, _ in }) throws -> PoseGraphResult {
        var report = PoseGraphReport()
        report.frameCount = source.count
        var clock = Date()
        func lap(_ stage: String) {
            let now = Date()
            report.stageTimes.append((stage, now.timeIntervalSince(clock)))
            clock = now
        }

        // Leitura + etapa 2 (pontos de interesse), em paralelo
        progress(0.02, "Lendo fotos e detectando pontos de interesse")
        let frames = prepareFrames(source: source, settings: settings)
        try Task.checkCancellation()
        report.framesWithObject = frames.compactMap { $0 }.count
        let withFeatures = frames.compactMap { $0?.features.count }
        report.meanFeatures = withFeatures.isEmpty ? 0 : Double(withFeatures.reduce(0, +)) / Double(withFeatures.count)
        lap("Leitura + detecção de pontos de interesse (ORB)")

        // Etapa 1: alinhamento aproximado
        let rough = roughPoses(frames)
        report.usedProvidedPoses = frames.allSatisfy { $0 == nil || $0?.providedPose != nil } && report.framesWithObject > 0
        lap("Alinhamento aproximado")

        // Etapas 3–4: ligações sequenciais
        progress(0.25, "Casando pontos de interesse")
        var targets = [ICPTarget?](repeating: nil, count: frames.count)
        func target(_ i: Int) -> ICPTarget? {
            if let t = targets[i] { return t }
            guard let f = frames[i] else { return nil }
            let t = ICPTarget(cloud: f.cloud, distances: settings.depth.icp.maxDistances)
            targets[i] = t
            return t
        }
        var edges: [PairResult] = []
        var ransacInliers: [Int] = []
        let valid = frames.indices.filter { frames[$0] != nil }
        // Velocidade constante: último movimento entre vizinhas diretas (a pessoa gira devagar e
        // sempre no mesmo sentido), palpite para os pares sem pontos de interesse (nuca, cabelo).
        var velocity: (from: Int, to: Int, transform: simd_float4x4)?
        for (n, a) in valid.enumerated() {
            try Task.checkCancellation()
            progress(0.25 + 0.2 * Double(n) / Double(max(1, valid.count)), "Alinhando fotos vizinhas (\(n + 1) de \(valid.count))")
            for b in valid[(n + 1)...].prefix(settings.sequentialNeighbors) {
                report.sequentialPairsTried += 1
                var guess: simd_float4x4?
                if let v = velocity, v.to - v.from > 0 {
                    let steps = max(1, (b - a + (v.to - v.from) / 2) / (v.to - v.from))
                    guess = (0..<steps).reduce(matrix_identity_float4x4) { m, _ in m * v.transform }
                }
                guard let tgt = target(a),
                      let pair = alignPair(i: a, j: b, frames: frames, target: tgt, rough: rough, settings: settings,
                                           extraGuess: guess, minInliers: settings.depth.minInlierFraction,
                                           maxRMSE: settings.depth.maxRMSE) else { continue }
                if let r = pair.ransacInliers { ransacInliers.append(r) }
                if pair.fromFeatures { report.featureInitializedEdges += 1 }
                if b == valid[n + 1] { velocity = (a, b, pair.transform) }
                edges.append(PairResult(i: a, j: b, relative: pair.transform, isSequential: true,
                                        ransacPairs: pair.ransacPairs, confidence: confidence(pair)))
            }
        }
        report.sequentialEdges = edges.count
        lap("Casamento + ICP das fotos vizinhas")

        // Etapa 4: fechamentos de laço por aparência (independe das poses encadeadas)
        progress(0.45, "Procurando fechamentos de laço")
        var tried = Set(edges.map { SIMD2(Int32($0.i), Int32($0.j)) })
        let appearance = appearanceCandidates(frames: frames, settings: settings)
        for (n, c) in appearance.enumerated() where !tried.contains(SIMD2(Int32(c.i), Int32(c.j))) {
            try Task.checkCancellation()
            progress(0.45 + 0.07 * Double(n) / Double(max(1, appearance.count)), "Testando laços (\(n + 1) de \(appearance.count))")
            tried.insert(SIMD2(Int32(c.i), Int32(c.j)))
            report.loopPairsTried += 1
            guard let tgt = target(c.i),
                  let pair = alignPair(i: c.i, j: c.j, frames: frames, target: tgt, rough: rough, settings: settings,
                                       minInliers: settings.loopMinInlierFraction, maxRMSE: settings.loopMaxRMSE),
                  pair.fromFeatures else { continue }
            edges.append(PairResult(i: c.i, j: c.j, relative: pair.transform, isSequential: false,
                                    ransacPairs: pair.ransacPairs, confidence: confidence(pair)))
            report.loopEdges += 1
        }

        // Gravidade: a ligação i–j tem que levar a gravidade medida na foto j até a medida na foto i
        let gravity = GravityCheck.estimate(frames: frames, edges: edges)
        func gravityOK(_ e: PairResult) -> Bool {
            guard let gravity, let gi = frames[e.i]?.gravity, let gj = frames[e.j]?.gravity else { return true }
            return gravity.error(relative: e.relative, gi: gi, gj: gj) <= settings.maxGravityErrorDegrees * .pi / 180
        }
        if gravity != nil {
            let before = edges.count
            edges.removeAll { !gravityOK($0) }
            report.gravityRejected += before - edges.count
        }

        // Poses iniciais pela árvore das ligações mais confiáveis (maior parte conectada)
        var poses = spanningPoses(count: frames.count, edges: edges)
        var component = poses.indices.filter { poses[$0] != nil }
        guard component.count >= 3 else { throw DepthFusionError.tooFewFrames(component.count) }

        // Laços pela pose: fotos com vista parecida pelas poses da árvore
        let candidates = loopCandidates(poses: poses, frames: frames, settings: settings)
        for (n, c) in candidates.enumerated() where !tried.contains(SIMD2(Int32(c.i), Int32(c.j))) {
            try Task.checkCancellation()
            progress(0.52 + 0.13 * Double(n) / Double(max(1, candidates.count)), "Testando laços (\(n + 1) de \(candidates.count))")
            tried.insert(SIMD2(Int32(c.i), Int32(c.j)))
            report.loopPairsTried += 1
            guard let pi = poses[c.i], let pj = poses[c.j], let tgt = target(c.i) else { continue }
            let chained = pi.rigidInverse * pj
            guard let pair = alignPair(i: c.i, j: c.j, frames: frames, target: tgt, rough: rough, settings: settings,
                                       extraGuess: chained, minInliers: settings.loopMinInlierFraction,
                                       maxRMSE: settings.loopMaxRMSE) else { continue }
            let e = PairResult(i: c.i, j: c.j, relative: pair.transform, isSequential: false,
                               ransacPairs: pair.ransacPairs, confidence: confidence(pair))
            guard gravityOK(e) else { report.gravityRejected += 1; continue }
            edges.append(e)
            report.loopEdges += 1
        }
        report.meanRansacInliers = ransacInliers.isEmpty ? 0 : Double(ransacInliers.reduce(0, +)) / Double(ransacInliers.count)
        lap("Fechamentos de laço")

        // Etapa 4: grafo de poses
        progress(0.65, "Otimizando as poses (grafo de poses)")
        let index = Dictionary(uniqueKeysWithValues: component.enumerated().map { ($1, $0) })
        var graphEdges: [PoseGraphEdge] = []
        for e in edges {
            guard let gi = index[e.i], let gj = index[e.j], let tgt = target(e.i), let fj = frames[e.j] else { continue }
            var icpEdge = correspondences(source: fj.cloud, target: tgt, transform: e.relative,
                                          samples: settings.edgeSamples, radius: settings.depth.icp.maxDistances.last ?? 0.005)
            icpEdge.i = gi
            icpEdge.j = gj
            icpEdge.relative = e.relative
            icpEdge.isSequential = e.isSequential
            if icpEdge.pointsJ.count >= 30 { graphEdges.append(icpEdge) }
            if !e.ransacPairs.isEmpty {
                graphEdges.append(PoseGraphEdge(i: gi, j: gj, relative: e.relative,
                                                pointsI: e.ransacPairs.map(\.target), normalsI: e.ransacPairs.map { _ in .zero },
                                                pointsJ: e.ransacPairs.map(\.source), isSequential: e.isSequential,
                                                weight: settings.featureEdgeWeight, isICP: false))
            }
        }
        var compact = component.map { poses[$0]! }
        let graph = PoseGraphOptimizer.optimize(poses: &compact, edges: graphEdges, fixed: 0, parameters: settings.poseGraph)
        report.poseGraph = graph
        for (k, f) in component.enumerated() { poses[f] = graph.kept[k] ? compact[k] : nil }
        if debugEnabled {
            for e in graphEdges where e.isICP {
                print(String(format: "DEBUG aresta %d-%d seq=%d rmse=%.2f mm", component[e.i], component[e.j], e.isSequential ? 1 : 0,
                             PoseGraphOptimizer.edgeRMSE(e, poses: compact) * 1000))
            }
        }
        // Fotos que só se ligavam por ligações erradas saem em vez de entortar o modelo
        component = component.indices.filter { graph.kept[$0] }.map { component[$0] }
        report.registeredFrames = component.count
        if component.count < report.framesWithObject {
            report.messages.append("\(report.framesWithObject - component.count) foto(s) não alinharam com segurança e foram descartadas.")
        }
        lap("Grafo de poses")

        // Etapa 5: TSDF + malha
        progress(0.7, "Fundindo profundidade (TSDF)")
        var model = VoxelAccumulator(voxelSize: 0.004)
        for f in component { if let fr = frames[f], let p = poses[f] { model.add(fr.cloud.transformed(by: p)) } }
        guard let bounds = DepthFusionSupport.robustBounds(model.cloud().points, padding: 0.01) else { throw DepthFusionError.emptyMesh }
        var volume = TSDFVolume.fitting(min: bounds.min, max: bounds.max, maxVoxels: settings.depth.maxVoxels,
                                        minVoxelSize: settings.depth.minVoxelSize)
        for (n, f) in component.enumerated() {
            try Task.checkCancellation()
            progress(0.7 + 0.1 * Double(n) / Double(component.count), "Fundindo profundidade (\(n + 1) de \(component.count))")
            guard let pose = poses[f], var frame = source.depthFrame(f) else { continue }
            frame.isolateForeground(band: settings.depth.foregroundBand, maxDepth: settings.depth.maxDepth)
            if let top = settings.keepTopHeight { frame.keepTop(height: top) }
            volume.integrate(frame, cameraToWorld: pose)
        }
        report.voxelSize = volume.voxelSize
        lap("Fusão TSDF")
        var worldMesh = volume.extractMesh(name: name, minWeight: min(settings.meshMinWeight, Float(max(1, component.count / 4))))
        if settings.depth.keepLargestPart { worldMesh = worldMesh.largestConnectedComponent() }
        guard worldMesh.triangles.count >= 4 else { throw DepthFusionError.emptyMesh }
        report.triangles = worldMesh.triangles.count
        lap("Malha (Surface Nets)")

        // Orientação final (em pé)
        let orientation = DepthFusionSupport.outputTransform(mesh: worldMesh, poses: poses,
                                                              gravity: frames.map { $0?.gravity },
                                                              imageUp: frames.map { $0?.imageUp ?? SIMD2(0, -1) })
        report.messages.append(orientation.message)
        // Confere o sinal com o "para cima" das fotos (orientação EXIF): a gravidade pode escolher a
        // combinação de eixos invertida e deixar o modelo de cabeça para baixo.
        var upright = orientation.transform
        var exifUp = SIMD3<Float>.zero
        for (f, pose) in poses.enumerated() {
            guard let pose, let frame = frames[f] else { continue }
            exifUp += pose.upperLeft3x3 * SIMD3(frame.imageUp.x, frame.imageUp.y, 0)
        }
        if simd_length(exifUp) > 0, (upright.upperLeft3x3 * simd_normalize(exifUp)).y < -0.3 {
            upright = simd_float4x4(simd_quatf(angle: .pi, axis: SIMD3(0, 0, 1))) * upright
            report.messages.append("Orientação corrigida pelo \"para cima\" das fotos (a gravidade indicava o modelo invertido).")
        }
        var probe = worldMesh
        probe.apply(transform: upright)
        let shift = DepthFusionSupport.floorShift(probe)
        var outputTransform = upright
        outputTransform.columns.3 -= SIMD4(shift, 0)

        // Etapa 6: textura
        var mesh = worldMesh
        if settings.makeTexture {
            progress(0.82, "Texturizando")
            do {
                if let textured = try PhotoTexturer.texture(mesh: worldMesh, poses: poses, settings: settings.texture,
                                                            camera: source.textureCamera,
                                                            image: source.photo,
                                                            progress: { f, s in progress(0.82 + 0.17 * f, s) }) {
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
        mesh.apply(transform: outputTransform)
        progress(1, "Pronto")
        return PoseGraphResult(mesh: mesh, worldMesh: worldMesh, poses: poses, report: report)
    }

    // MARK: - Leitura e pontos de interesse

    static func prepareFrames(source: FrameSource, settings: PoseGraphSettings) -> [PreparedFrame?] {
        var out = [PreparedFrame?](repeating: nil, count: source.count)
        out.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let result = buffer
            DispatchQueue.concurrentPerform(iterations: source.count) { i in
                guard let frame = source.depthFrame(i) else { return }
                result[i] = prepare(frame, providedPose: source.providedPose(i), settings: settings)
            }
        }
        return out
    }

    /// Recorta o objeto, gera a nuvem e detecta os pontos de interesse de uma foto.
    static func prepare(_ input: DepthFrame, providedPose: simd_float4x4? = nil,
                        settings: PoseGraphSettings) -> PreparedFrame? {
        var frame = input
        guard frame.isolateForeground(band: settings.depth.foregroundBand, maxDepth: settings.depth.maxDepth) != nil else { return nil }
        if let top = settings.keepTopHeight { frame.keepTop(height: top) }
        let cloud = frame.pointCloud(stride: settings.depth.icpStride)
        guard cloud.count >= 200, !frame.rgb.isEmpty else { return nil }
        let gray = GrayImage(rgb: frame.rgb, width: frame.width, height: frame.height)
        let depth = frame.depth, w = frame.width, h = frame.height
        // Só onde há profundidade do objeto (com uma margem: cantos na silhueta contra o fundo são instáveis)
        let features = ORBDetector.detect(gray, parameters: settings.orb) { x, y in
            guard x >= 2, y >= 2, x < w - 2, y < h - 2 else { return false }
            return depth[y * w + x] > 0 && depth[(y - 2) * w + x] > 0 && depth[(y + 2) * w + x] > 0
                && depth[y * w + x - 2] > 0 && depth[y * w + x + 2] > 0
        }
        let points = features.keypoints.map { kp -> SIMD3<Float>? in
            featureDepth(frame, at: kp.position).map { frame.intrinsics.unproject(u: kp.position.x, v: kp.position.y, depth: $0) }
        }
        let centroid = cloud.points.reduce(.zero, +) / Float(cloud.count)
        var prepared = PreparedFrame(cloud: cloud, features: features, featurePoints: points, gravity: frame.gravity,
                                     imageUp: frame.imageUp, providedPose: providedPose, centroid: centroid)
        // Profundidade reduzida: o pixel (x, y) reduzido é o (s·x + s/2, s·y + s/2) original
        let s = coarseStep, cw = w / s, ch = h / s
        var coarse = [Float](repeating: 0, count: cw * ch)
        for y in 0..<ch { for x in 0..<cw { coarse[y * cw + x] = depth[(y * s + s / 2) * w + x * s + s / 2] } }
        let k = frame.intrinsics, half = Float(s) / 2
        prepared.coarseDepth = coarse
        prepared.coarseWidth = cw
        prepared.coarseHeight = ch
        prepared.coarseIntrinsics = PinholeIntrinsics(fx: k.fx / Float(s), fy: k.fy / Float(s),
                                                      cx: (k.cx - half) / Float(s), cy: (k.cy - half) / Float(s))
        return prepared
    }

    /// Mediana da profundidade 3×3 em volta do ponto, `nil` se faltar medida ou houver salto.
    static func featureDepth(_ frame: DepthFrame, at p: SIMD2<Float>) -> Float? {
        let x = Int(p.x.rounded()), y = Int(p.y.rounded())
        guard x >= 1, y >= 1, x < frame.width - 1, y < frame.height - 1 else { return nil }
        var values: [Float] = []
        for dy in -1...1 { for dx in -1...1 { values.append(frame.depth[(y + dy) * frame.width + x + dx]) } }
        guard values.allSatisfy({ $0 > 0 }) else { return nil }
        values.sort()
        let median = values[4]
        guard values[8] - values[0] < 0.01 * median * 2 else { return nil }
        return median
    }

    /// Pose da câmera gravada ao lado da foto (`IMG_xxxx.pose.json`: matriz 4×4 câmera → mundo,
    /// por colunas, no referencial da câmera X direita, Y baixo, Z frente), se houver.
    static func providedPose(forImage url: URL) -> simd_float4x4? {
        let sidecar = url.deletingPathExtension().appendingPathExtension("pose.json")
        guard let data = try? Data(contentsOf: sidecar),
              let values = try? JSONDecoder().decode([Float].self, from: data), values.count == 16 else { return nil }
        return simd_float4x4(SIMD4(values[0], values[1], values[2], values[3]), SIMD4(values[4], values[5], values[6], values[7]),
                             SIMD4(values[8], values[9], values[10], values[11]), SIMD4(values[12], values[13], values[14], values[15]))
    }

    // MARK: - Etapa 1: alinhamento aproximado

    /// Poses aproximadas: as do ARKit, quando todas as fotos as têm; senão, câmera parada e o objeto
    /// deslocado pelo centroide (o caso do TrueDepth: aparelho fixo e a pessoa girando a cabeça).
    static func roughPoses(_ frames: [PreparedFrame?]) -> [simd_float4x4?] {
        if frames.allSatisfy({ $0 == nil || $0?.providedPose != nil }), frames.contains(where: { $0 != nil }) {
            return frames.map { $0?.providedPose }
        }
        guard let reference = frames.first(where: { $0 != nil })??.centroid else { return frames.map { _ in nil } }
        return frames.map { f in
            guard let f else { return nil }
            var m = matrix_identity_float4x4
            m.columns.3 = SIMD4(reference - f.centroid, 1)
            return m
        }
    }

    // MARK: - Etapas 3–4: um par de fotos

    struct PairResult {
        var i: Int
        var j: Int
        /// Leva a câmera j para a câmera i.
        var relative: simd_float4x4
        var isSequential: Bool
        var ransacPairs: [(source: SIMD3<Float>, target: SIMD3<Float>)]
        /// Confiança para montar a árvore de poses iniciais: inliers do RANSAC (pontos de interesse
        /// confirmados pelo ICP) ou, sem eles, a fração de inliers do ICP (< 1, sempre menor).
        var confidence: Float = 0
    }

    struct PairAlignment {
        var transform: simd_float4x4
        var fromFeatures: Bool
        var ransacInliers: Int?
        var ransacPairs: [(source: SIMD3<Float>, target: SIMD3<Float>)]
        var inlierFraction: Float
    }

    /// Alinha a foto `j` à foto `i`: casamento + RANSAC dá um palpite, o ICP refina. Também tenta a
    /// partir das poses aproximadas e de `extraGuess`; fica com o melhor resultado aceitável.
    static func alignPair(i: Int, j: Int, frames: [PreparedFrame?], target: ICPTarget, rough: [simd_float4x4?],
                          settings: PoseGraphSettings, extraGuess: simd_float4x4? = nil,
                          minInliers: Float, maxRMSE: Float) -> PairAlignment? {
        guard let fi = frames[i], let fj = frames[j] else { return nil }
        // (palpite, veio dos pontos de interesse, maior raio de busca do ICP)
        var guesses: [(simd_float4x4, Bool, Float)] = []

        // Pontos de interesse com profundidade nos dois lados
        let matches = FeatureMatcher.match(fj.features, fi.features, parameters: settings.matcher)
        var src: [SIMD3<Float>] = [], dst: [SIMD3<Float>] = []
        for m in matches {
            guard let a = fj.featurePoints[m.query], let b = fi.featurePoints[m.train] else { continue }
            src.append(a)
            dst.append(b)
        }
        var ransac: RigidRANSAC.Result?
        if let r = RigidRANSAC.estimate(source: src, target: dst, parameters: settings.ransac, seed: UInt64(i * 7919 + j)) {
            ransac = r
            guesses.append((r.transform, true, settings.fineICPStartDistance))
        }
        if let extraGuess { guesses.append((extraGuess, false, settings.fineICPStartDistance * 2)) }
        // Palpites "grossos" (pose aproximada e identidade, com todos os raios do ICP): só se os
        // palpites bons (pontos de interesse, velocidade constante, pose encadeada) falharem. Numa
        // cabeça quase redonda o ICP com raio grande escorrega e devolve uma rotação errada que
        // ainda parece boa pelo erro.
        let fineGuesses = guesses.count
        if let ri = rough[i], let rj = rough[j] { guesses.append((ri.rigidInverse * rj, false, .infinity)) }
        guesses.append((matrix_identity_float4x4, false, .infinity))

        var best: (result: PointToPlaneICP.Result, fromFeatures: Bool)?
        for (n, (guess, fromFeatures, start)) in guesses.enumerated() {
            if n == fineGuesses && best != nil { break }
            guard let r = PointToPlaneICP.align(source: fj.cloud, target: target, initial: guess, parameters: settings.depth.icp,
                                                maxStartDistance: start),
                  r.inlierFraction >= minInliers, r.rmse <= maxRMSE,
                  freeSpaceViolation(source: fj.cloud, into: fi, transform: r.transform,
                                     margin: settings.freeSpaceMargin) <= settings.maxFreeSpaceViolation else { continue }
            if best == nil || score(r) > score(best!.result) { best = (r, fromFeatures) }
            // Palpite dos pontos de interesse já bom: não precisa tentar os outros
            if fromFeatures && r.inlierFraction > 0.6 { break }
        }
        if debugEnabled {
            let stats = guesses.map { g -> String in
                guard let r = PointToPlaneICP.align(source: fj.cloud, target: target, initial: g.0, parameters: settings.depth.icp,
                                                    maxStartDistance: g.2) else { return "falhou" }
                return String(format: "in=%.2f rmse=%.2fmm", r.inlierFraction, r.rmse * 1000)
            }
            print("DEBUG par \(i)-\(j) casamentos=\(src.count) ransac=\(ransac?.inliers.count ?? 0) \(best == nil ? "REJEITADO" : "ok") \(stats)")
        }
        guard let best else { return nil }
        var pairs: [(source: SIMD3<Float>, target: SIMD3<Float>)] = []
        if let ransac {
            // Pares do RANSAC que continuam concordando com o resultado do ICP
            for k in ransac.inliers where simd_distance(best.result.transform.transformPoint(src[k]), dst[k]) < settings.ransac.inlierThreshold {
                pairs.append((src[k], dst[k]))
            }
        }
        return PairAlignment(transform: best.result.transform, fromFeatures: best.fromFeatures,
                             ransacInliers: ransac?.inliers.count, ransacPairs: pairs,
                             inlierFraction: best.result.inlierFraction)
    }

    /// Fração dos pontos da foto `j` (levados para a câmera `i`) que ficam na frente da superfície
    /// que a foto `i` mediu, num lugar que ela viu vazio: alinhamento fisicamente impossível.
    static func freeSpaceViolation(source: PointCloud, into target: PreparedFrame, transform: simd_float4x4,
                                   margin: Float) -> Float {
        guard target.coarseWidth > 0, !source.isEmpty else { return 0 }
        let step = max(1, source.count / 800)
        var tested = 0, bad = 0
        var k = 0
        while k < source.count {
            defer { k += step }
            let p = transform.transformPoint(source.points[k])
            guard p.z > 0.05 else { continue }
            let uv = target.coarseIntrinsics.project(p)
            let x = Int(uv.x.rounded()), y = Int(uv.y.rounded())
            guard x >= 0, y >= 0, x < target.coarseWidth, y < target.coarseHeight else { continue }
            let d = target.coarseDepth[y * target.coarseWidth + x]
            guard d > 0 else { continue }
            tested += 1
            if p.z < d - margin { bad += 1 }
        }
        return tested >= 50 ? Float(bad) / Float(tested) : 0
    }

    static let debugEnabled = ProcessInfo.processInfo.environment["EASY3D_DEBUG"] != nil

    private static func score(_ r: PointToPlaneICP.Result) -> Float {
        r.inlierFraction * (1 - min(1, r.rmse / 0.004) * 0.5)
    }

    /// Pares (ponto da origem, ponto e normal do alvo) depois do alinhamento, para o grafo de poses.
    static func correspondences(source: PointCloud, target: ICPTarget, transform: simd_float4x4,
                                samples: Int, radius: Float) -> PoseGraphEdge {
        var edge = PoseGraphEdge(i: 0, j: 0, relative: transform, pointsI: [], normalsI: [], pointsJ: [], isSequential: true)
        guard let grid = target.grids.last, !source.isEmpty else { return edge }
        let r = transform.upperLeft3x3
        let step = max(1, source.count / max(1, samples * 2))
        var i = 0
        while i < source.count && edge.pointsJ.count < samples {
            defer { i += step }
            let p = transform.transformPoint(source.points[i])
            guard let m = grid.nearest(to: p, within: radius) else { continue }
            if target.cloud.isBoundary.count == target.cloud.count && target.cloud.isBoundary[m.index] { continue }
            let n = target.cloud.normals[m.index]
            if source.hasNormals && simd_dot(r * source.normals[i], n) < 0.5 { continue }
            edge.pointsJ.append(source.points[i])
            edge.pointsI.append(target.cloud.points[m.index])
            edge.normalsI.append(n)
        }
        return edge
    }

    /// Confiança de uma ligação (veja `PairResult.confidence`).
    static func confidence(_ pair: PairAlignment) -> Float {
        pair.fromFeatures ? Float(max(pair.ransacPairs.count, 1)) + 1 : pair.inlierFraction
    }

    /// Poses iniciais pela árvore das ligações mais confiáveis (Kruskal, da mais confiável para a
    /// menos), a partir da primeira foto da maior parte conectada. Assim a volta de 360° fecha pelo
    /// laço do rosto (muitos pontos de interesse) e as ligações fracas da nuca só entram quando não
    /// há outro caminho. As fotos fora dessa parte ficam `nil`.
    static func spanningPoses(count: Int, edges: [PairResult]) -> [simd_float4x4?] {
        var parent = Array(0..<count)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        var adjacency = [[(other: Int, transform: simd_float4x4)]](repeating: [], count: count)
        for e in edges.sorted(by: { $0.confidence > $1.confidence }) {
            let a = find(e.i), b = find(e.j)
            guard a != b else { continue }
            parent[a] = b
            adjacency[e.i].append((e.j, e.relative))            // pose_j = pose_i · rel
            adjacency[e.j].append((e.i, e.relative.rigidInverse))
        }
        var sizes = [Int: Int]()
        for v in 0..<count where !adjacency[v].isEmpty { sizes[find(v), default: 0] += 1 }
        guard let root = sizes.max(by: { $0.value < $1.value })?.key,
              let start = (0..<count).first(where: { !adjacency[$0].isEmpty && find($0) == root }) else {
            return Array(repeating: nil, count: count)
        }
        var poses: [simd_float4x4?] = Array(repeating: nil, count: count)
        poses[start] = matrix_identity_float4x4
        var queue = [start], head = 0
        while head < queue.count {
            let a = queue[head]; head += 1
            for (b, t) in adjacency[a] where poses[b] == nil {
                poses[b] = poses[a]! * t
                queue.append(b)
            }
        }
        return poses
    }

    /// Laços por aparência: compara os pontos de interesse das fotos a cada `appearanceStride`
    /// (distantes na sequência) e devolve, para cada foto, os pares com mais inliers do RANSAC.
    static func appearanceCandidates(frames: [PreparedFrame?], settings: PoseGraphSettings) -> [(i: Int, j: Int)] {
        let stride = max(1, settings.appearanceStride)
        let picked = frames.indices.filter { $0 % stride == 0 && frames[$0] != nil }
        var pairs: [(i: Int, j: Int)] = []
        for (n, i) in picked.enumerated() {
            for j in picked[(n + 1)...] where j - i >= max(settings.loopMinGap, settings.sequentialNeighbors + 1) { pairs.append((i, j)) }
        }
        var inliers = [Int](repeating: 0, count: pairs.count)
        inliers.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: pairs.count) { k in
                let (i, j) = pairs[k]
                guard let fi = frames[i], let fj = frames[j] else { return }
                var src: [SIMD3<Float>] = [], dst: [SIMD3<Float>] = []
                for m in FeatureMatcher.match(fj.features, fi.features, parameters: settings.matcher) {
                    guard let a = fj.featurePoints[m.query], let b = fi.featurePoints[m.train] else { continue }
                    src.append(a)
                    dst.append(b)
                }
                guard src.count >= settings.appearanceMinInliers else { return }
                var ransac = settings.ransac
                ransac.iterations = 300
                out[k] = RigidRANSAC.estimate(source: src, target: dst, parameters: ransac, seed: UInt64(i * 7919 + j))?.inliers.count ?? 0
            }
        }
        // Por foto j, os melhores pares, espalhados na sequência
        var out: [(i: Int, j: Int)] = []
        let byJ = Dictionary(grouping: pairs.indices.filter { inliers[$0] >= settings.appearanceMinInliers }, by: { pairs[$0].j })
        for j in byJ.keys.sorted() {
            var chosen: [Int] = []
            for k in byJ[j]!.sorted(by: { inliers[$0] > inliers[$1] }) where chosen.allSatisfy({ abs($0 - pairs[k].i) >= settings.loopMinGap }) {
                chosen.append(pairs[k].i)
                if chosen.count >= settings.loopCandidatesPerFrame { break }
            }
            out += chosen.map { ($0, j) }
        }
        if debugEnabled { print("DEBUG laços por aparência: \(out.map { "\($0.i)-\($0.j)" }.joined(separator: " "))") }
        return out
    }

    /// Pares de fotos distantes na sequência mas com vista parecida (pela pose encadeada).
    static func loopCandidates(poses: [simd_float4x4?], frames: [PreparedFrame?],
                               settings: PoseGraphSettings) -> [(i: Int, j: Int)] {
        let maxAngle = settings.loopMaxAngleDegrees * .pi / 180
        var out: [(i: Int, j: Int)] = []
        for j in poses.indices {
            guard let pj = poses[j] else { continue }
            var list: [(i: Int, angle: Float)] = []
            for i in 0..<j where j - i >= settings.loopMinGap {
                guard let pi = poses[i] else { continue }
                let rel = pi.rigidInverse * pj
                let angle = simd_quatf(rel.upperLeft3x3).angle
                let a = abs(angle > .pi ? 2 * .pi - angle : angle)
                if a < maxAngle && simd_length(rel.translation) < 0.2 { list.append((i, a)) }
            }
            // Mais parecidas primeiro, espalhadas na sequência
            list.sort { $0.angle < $1.angle }
            var chosen: [Int] = []
            for c in list where chosen.allSatisfy({ abs($0 - c.i) >= settings.loopMinGap }) {
                chosen.append(c.i)
                if chosen.count >= settings.loopCandidatesPerFrame { break }
            }
            out += chosen.map { ($0, j) }
        }
        return out
    }
}

/// Coerência das ligações com a gravidade. A gravidade vem no referencial do aparelho (CoreMotion);
/// o referencial da câmera é uma rotação de eixos dele (uma das 24 trocas de eixo com sinal), que é
/// estimada pelas ligações com muitos pontos de interesse. Uma ligação certa leva a gravidade
/// medida na foto j até a medida na foto i: `R_ij · (M g_j) ≈ M g_i`.
nonisolated struct GravityCheck: Sendable {
    var deviceToCamera: simd_float3x3

    /// Ângulo (radianos) entre a gravidade prevista pela ligação e a medida.
    func error(relative: simd_float4x4, gi: SIMD3<Float>, gj: SIMD3<Float>) -> Float {
        let a = relative.upperLeft3x3 * simd_normalize(deviceToCamera * gj)
        let b = simd_normalize(deviceToCamera * gi)
        return acos(max(-1, min(1, simd_dot(a, b))))
    }

    /// Escolhe a troca de eixos que melhor explica as ligações confiáveis; `nil` se faltar
    /// gravidade ou se nenhuma explicar bem (aí a checagem fica desligada).
    static func estimate(frames: [PoseGraphReconstruction.PreparedFrame?], edges: [PoseGraphReconstruction.PairResult]) -> GravityCheck? {
        let confident = edges.filter { $0.confidence >= 20 && frames[$0.i]?.gravity != nil && frames[$0.j]?.gravity != nil }
        guard confident.count >= 5 else { return nil }
        var best: (check: GravityCheck, error: Float)?
        for m in axisRotations {
            let check = GravityCheck(deviceToCamera: m)
            var errors = confident.map { check.error(relative: $0.relative, gi: frames[$0.i]!.gravity!, gj: frames[$0.j]!.gravity!) }
            errors.sort()
            let median = errors[errors.count / 2]
            if best == nil || median < best!.error { best = (check, median) }
        }
        guard let best, best.error < 4 * .pi / 180 else { return nil }
        return best.check
    }

    /// As 24 rotações que trocam os eixos (com sinal).
    static let axisRotations: [simd_float3x3] = {
        var out: [simd_float3x3] = []
        let perms = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        for perm in perms {
            for signs in 0..<8 {
                var cols = [SIMD3<Float>](repeating: .zero, count: 3)
                for c in 0..<3 {
                    var v = SIMD3<Float>.zero
                    v[perm[c]] = (signs >> c) & 1 == 0 ? 1 : -1
                    cols[c] = v
                }
                let m = simd_float3x3(cols[0], cols[1], cols[2])
                if m.determinant > 0 { out.append(m) }
            }
        }
        return out
    }()
}
