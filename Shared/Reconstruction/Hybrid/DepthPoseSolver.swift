import Foundation
import simd

/// Poses das fotos calculadas em Swift, sem `PhotogrammetrySession` e sem COLMAP: funciona em qualquer
/// iPhone com TrueDepth (inclusive sem LiDAR) e no Mac, com o mesmo código.
///
/// Estratégia padrão (`.features`), no estilo do COLMAP mas com a profundidade TrueDepth no lugar da
/// triangulação:
/// 1. pontos de interesse ORB em cada foto, só onde há profundidade do objeto (o detector, o casamento
///    e o RANSAC vêm da branch `teste/pipeline-3d-scanner`);
/// 2. casamento entre **todos** os pares de fotos; cada par é validado por RANSAC 3D–3D (pontos com
///    profundidade) e refinado pelo erro de reprojeção; ficam os pares com muitos pontos concordantes.
///    Isso acha sozinho os "laços" (a pessoa volta a olhar para a câmera) sem depender de poses encadeadas;
/// 3. poses iniciais pela árvore das ligações mais fortes;
/// 4. ajuste global de todas as poses pelo erro de reprojeção (`ReprojectionAdjustment`).
///
/// A estratégia `.icp` é o alinhamento original da branch do pipeline (vizinhas + ICP + grafo de poses),
/// mantida para comparação: numa cabeça o ICP "escorrega" (ver `ReprojectionAdjustment`).
///
/// As poses já saem em metros (vêm da própria profundidade TrueDepth), então não há ajuste de escala.
nonisolated enum DepthPoseSolver {

    enum Strategy: String, Sendable {
        /// Todos os pares por pontos de interesse + ajuste por reprojeção (padrão).
        case features
        /// Vizinhas + ICP + grafo de poses (branch do pipeline), com ajuste final por reprojeção.
        case icp
    }

    struct Settings: Sendable {
        var strategy = Strategy.features
        /// Estratégia `.features`: mínimo de casamentos com profundidade para testar um par…
        var minPairMatches = 20
        /// …e de observações concordantes (abaixo de `pairInlierPixels`, nos dois sentidos) para aceitá-lo.
        var minPairInliers = 30
        var pairInlierPixels: Float = 3
        /// Com mais fotos que isso, só testa pares até `maxPairGap` fotos de distância na sequência.
        var allPairsLimit = 160
        var maxPairGap = 60
        /// Usa 1 pixel a cada `icpStride` na nuvem do ICP.
        var icpStride = 2
        var icp = PointToPlaneICP.Parameters()
        /// Qualidade mínima para aceitar uma ligação entre fotos vizinhas.
        var minInlierFraction: Float = 0.3
        var maxRMSE: Float = 0.004
        /// Mais pontos que o padrão do detector: com movimento rápido entre fotos, os pares só se ligam
        /// com bastante pontos (na captura de 186 fotos: 118 → 167 fotos registradas).
        var orb: ORBDetector.Parameters = {
            var p = ORBDetector.Parameters()
            p.fastThreshold = 8
            p.perCell = 10
            p.maxFeatures = 3000
            return p
        }()
        var matcher = FeatureMatcher.Parameters()
        var ransac = RigidRANSAC.Parameters()
        /// Cada foto é ligada às `sequentialNeighbors` seguintes.
        var sequentialNeighbors = 3
        /// Fechamentos de laço testados por foto.
        var loopCandidatesPerFrame = 3
        var loopMaxAngleDegrees: Float = 30
        var loopMinGap = 5
        /// Critérios mais rígidos para aceitar um laço.
        var loopMinInlierFraction: Float = 0.4
        var loopMaxRMSE: Float = 0.003
        /// Pares de pontos por ligação no grafo de poses.
        var edgeSamples = 400
        /// Maior raio de busca do ICP quando o palpite vem dos pontos de interesse (metros).
        var fineICPStartDistance: Float = 0.01
        /// Peso dos pares de pontos de interesse (ponto-a-ponto, mais ruidosos que os do ICP).
        var featureEdgeWeight: Float = 0.2
        var poseGraph = PoseGraphOptimizer.Parameters()
        /// Ajuste final pelo erro de reprojeção dos pontos de interesse (ver `ReprojectionAdjustment`).
        var reprojectionRefinement = true
        /// Cada foto é comparada às `reprojectionNeighbors` seguintes (na ordem da captura)…
        var reprojectionNeighbors = 5
        /// …e a até `reprojectionViewPairs` fotos distantes com vista parecida.
        var reprojectionViewPairs = 4
        var reprojectionMaxAngleDegrees: Float = 35
        /// Passadas do ajuste (os pares com vista parecida são escolhidos de novo a cada passada).
        var reprojectionPasses = 2
        var reprojection = ReprojectionAdjustment.Parameters()
    }

    /// Números do alinhamento, para o relatório.
    struct Report: Sendable {
        var meanFeatures: Double = 0
        var sequentialPairsTried = 0
        var sequentialEdges = 0
        var featureInitializedEdges = 0
        var meanRansacInliers: Double = 0
        var loopPairsTried = 0
        var loopEdges = 0
        var graph: PoseGraphOptimizer.Report?
        var reprojection: ReprojectionAdjustment.Report?

        var lines: [String] {
            var out = [String(format: "Pontos de interesse (ORB): %.0f por foto; inliers do RANSAC: %.1f por par",
                              meanFeatures, meanRansacInliers),
                       "Ligações entre vizinhas: \(sequentialEdges) de \(sequentialPairsTried) (\(featureInitializedEdges) a partir do RANSAC)",
                       "Laços: \(loopEdges) aceitos de \(loopPairsTried) testados"]
            if let g = graph {
                out.append(String(format: "Grafo de poses: erro %.2f → %.2f mm; %d laços mantidos, %d removidos",
                                  g.initialRMSE * 1000, g.finalRMSE * 1000, g.keptLoops, g.removedLoops))
            }
            if let r = reprojection {
                out.append(String(format: "Reprojeção: %.2f → %.2f px (mediana), %d de %d observações mantidas",
                                  r.initialMedian, r.finalMedian, r.kept, r.observations))
            }
            return out
        }
    }

    /// Dados de uma foto usados no alinhamento.
    struct PreparedFrame: Sendable {
        var cloud: PointCloud
        var features: FeatureSet
        /// Ponto 3D (câmera) de cada ponto de interesse; `nil` sem profundidade confiável.
        var featurePoints: [SIMD3<Float>?]
        var centroid: SIMD3<Float>
        var intrinsics: PinholeIntrinsics
    }

    static func sourceName(_ strategy: Strategy) -> String {
        switch strategy {
        case .features: return "ORB em todos os pares + RANSAC pela profundidade + ajuste por reprojeção (Swift)"
        case .icp: return "ORB + RANSAC + ICP + grafo de poses (Swift, branch do pipeline)"
        }
    }

    /// Calcula as poses (câmera → mundo, em metros) a partir dos quadros já recortados ao objeto.
    /// - Parameter progress: fração 0…1 do alinhamento e a etapa.
    static func solve(foreground: [DepthFrame?], settings: Settings = Settings(),
                      log: (String) -> Void = { _ in },
                      progress: (Double, String) -> Void = { _, _ in }) throws -> SfMPoses {
        switch settings.strategy {
        case .features: return try solveWithFeatures(foreground: foreground, settings: settings, log: log, progress: progress)
        case .icp: return try solveWithICP(foreground: foreground, settings: settings, log: log, progress: progress)
        }
    }

    // MARK: - Estratégia por pontos de interesse (todos os pares)

    /// Ligação validada entre duas fotos.
    struct FeatureEdge: Sendable {
        var i: Int
        var j: Int
        /// Leva a câmera j para a câmera i.
        var relative: simd_float4x4
        var inliers: Int
        /// Pontos de interesse casados (nos dois sentidos), com índices i/j das fotos.
        var observations: [ReprojectionAdjustment.Observation]
    }

    static func solveWithFeatures(foreground: [DepthFrame?], settings: Settings,
                                  log: (String) -> Void, progress: (Double, String) -> Void) throws -> SfMPoses {
        var clock = Date()
        func lap(_ stage: String) {
            log(String(format: "%@: %.1f s", stage, Date().timeIntervalSince(clock)))
            clock = Date()
        }
        progress(0, "Detectando pontos de interesse")
        let frames = prepareFrames(foreground, settings: settings)
        try Task.checkCancellation()
        let valid = frames.indices.filter { frames[$0] != nil }
        guard valid.count >= 3 else { throw HybridReconstructionError.tooFewPoses(valid.count) }
        let meanFeatures = Double(valid.reduce(0) { $0 + frames[$1]!.features.count }) / Double(valid.count)
        lap("Pontos de interesse (ORB)")

        // Pares candidatos: todos (ou os até `maxPairGap` fotos de distância, em capturas longas)
        progress(0.1, "Casando pontos de interesse entre as fotos")
        var pairs: [(i: Int, j: Int)] = []
        for (a, i) in valid.enumerated() {
            for j in valid[(a + 1)...] where valid.count <= settings.allPairsLimit || j - i <= settings.maxPairGap {
                pairs.append((i, j))
            }
        }
        var results = [FeatureEdge?](repeating: nil, count: pairs.count)
        results.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: pairs.count) { k in
                out[k] = featureEdge(i: pairs[k].i, j: pairs[k].j, frames: frames, settings: settings)
            }
        }
        try Task.checkCancellation()
        let edges = results.compactMap { $0 }
        lap("Casamento + RANSAC + reprojeção de \(pairs.count) pares")
        log("Pares aceitos: \(edges.count) de \(pairs.count); pontos de interesse: \(Int(meanFeatures)) por foto")

        // Poses iniciais pela árvore das ligações mais fortes (maior parte conectada)
        progress(0.6, "Encadeando as poses")
        var poses = spanningTreePoses(count: frames.count, edges: edges)
        let component = poses.indices.filter { poses[$0] != nil }
        guard component.count >= 3 else { throw HybridReconstructionError.tooFewPoses(component.count) }
        if component.count < valid.count {
            log("\(valid.count - component.count) foto(s) não se ligaram às demais e foram ignoradas.")
        }

        // Ajuste global pela reprojeção, com as observações de todas as ligações da parte conectada
        progress(0.75, "Ajustando todas as poses pela reprojeção")
        let index = Dictionary(uniqueKeysWithValues: component.enumerated().map { ($1, $0) })
        var observations: [ReprojectionAdjustment.Observation] = []
        for e in edges {
            guard let a = index[e.i], let b = index[e.j] else { continue }
            for o in e.observations {
                observations.append(.init(source: o.source == e.i ? a : b, target: o.target == e.i ? a : b,
                                          point: o.point, pixel: o.pixel))
            }
        }
        var compact = component.map { poses[$0]! }
        let intrinsics = component.map { frames[$0]!.intrinsics }
        let r = ReprojectionAdjustment.adjust(poses: &compact, intrinsics: intrinsics, observations: observations,
                                              fixed: 0, parameters: settings.reprojection)
        for (k, f) in component.enumerated() { poses[f] = compact[k] }
        lap("Ajuste global por reprojeção")
        log(String(format: "Reprojeção: %.2f → %.2f px (mediana), %d de %d observações mantidas",
                   r.initialMedian, r.finalMedian, r.kept, r.observations))
        progress(1, "Poses prontas")
        return SfMPoses(poses: poses, observations: Array(repeating: [], count: frames.count),
                        meanReprojectionError: Double(r.finalMedian), pointCount: r.kept,
                        isMetric: true, source: sourceName(.features))
    }

    /// Valida um par: casamento ORB → RANSAC 3D–3D → refinamento pela reprojeção → contagem dos concordantes.
    static func featureEdge(i: Int, j: Int, frames: [PreparedFrame?], settings: Settings) -> FeatureEdge? {
        guard let fi = frames[i], let fj = frames[j] else { return nil }
        let matches = FeatureMatcher.match(fj.features, fi.features, parameters: settings.matcher)
        guard matches.count >= settings.minPairMatches else { return nil }
        var src: [SIMD3<Float>] = [], dst: [SIMD3<Float>] = []
        var observations: [ReprojectionAdjustment.Observation] = []
        for m in matches {
            let pj = fj.featurePoints[m.query], pi = fi.featurePoints[m.train]
            if let pj, let pi {
                src.append(pj)
                dst.append(pi)
            }
            // Índices locais do par: 0 = foto i, 1 = foto j
            if let pi { observations.append(.init(source: 0, target: 1, point: pi, pixel: fj.features.keypoints[m.query].position)) }
            if let pj { observations.append(.init(source: 1, target: 0, point: pj, pixel: fi.features.keypoints[m.train].position)) }
        }
        guard src.count >= settings.minPairMatches,
              let ransac = RigidRANSAC.estimate(source: src, target: dst, parameters: settings.ransac,
                                                seed: UInt64(i * 7919 + j)) else { return nil }
        var pair = [matrix_identity_float4x4, ransac.transform]
        var params = settings.reprojection
        params.gates = [12, 5, settings.pairInlierPixels]
        params.iterationsPerRound = 6
        ReprojectionAdjustment.adjust(poses: &pair, intrinsics: [fi.intrinsics, fj.intrinsics], observations: observations,
                                      fixed: 0, parameters: params)
        let errors = ReprojectionAdjustment.errors(observations, poses: pair, intrinsics: [fi.intrinsics, fj.intrinsics])
        let inliers = errors.filter { $0 < settings.pairInlierPixels }.count
        guard inliers >= settings.minPairInliers else { return nil }
        // O movimento não pode contradizer a profundidade: confere a translação com a do RANSAC
        guard simd_distance(pair[1].translation, ransac.transform.translation) < 0.05 else { return nil }
        let global = observations.map { o in
            ReprojectionAdjustment.Observation(source: o.source == 0 ? i : j, target: o.target == 0 ? i : j,
                                               point: o.point, pixel: o.pixel)
        }
        return FeatureEdge(i: i, j: j, relative: pair[1], inliers: inliers, observations: global)
    }

    /// Poses iniciais pela árvore geradora de peso máximo (peso = observações concordantes), a partir da
    /// foto com mais ligações fortes da maior parte conectada. As fotos fora dessa parte ficam `nil`.
    static func spanningTreePoses(count: Int, edges: [FeatureEdge]) -> [simd_float4x4?] {
        var adjacency = [[(other: Int, transform: simd_float4x4, weight: Int)]](repeating: [], count: count)
        for e in edges {
            adjacency[e.i].append((e.j, e.relative, e.inliers))             // pose_j = pose_i · rel
            adjacency[e.j].append((e.i, e.relative.rigidInverse, e.inliers))
        }
        var best: [simd_float4x4?] = Array(repeating: nil, count: count)
        var bestCount = 0
        var visited = [Bool](repeating: false, count: count)
        // Raiz de cada parte: a foto com maior soma de pesos
        let order = (0..<count).sorted { adjacency[$0].reduce(0) { $0 + $1.weight } > adjacency[$1].reduce(0) { $0 + $1.weight } }
        for root in order where !visited[root] && !adjacency[root].isEmpty {
            var poses: [simd_float4x4?] = Array(repeating: nil, count: count)
            poses[root] = matrix_identity_float4x4
            visited[root] = true
            var size = 1
            // Prim: sempre a ligação mais forte que sai da árvore
            var frontier: [(from: Int, to: Int, transform: simd_float4x4, weight: Int)] =
                adjacency[root].map { (root, $0.other, $0.transform, $0.weight) }
            while !frontier.isEmpty {
                guard let k = frontier.indices.max(by: { frontier[$0].weight < frontier[$1].weight }) else { break }
                let e = frontier.remove(at: k)
                guard !visited[e.to] else { continue }
                visited[e.to] = true
                poses[e.to] = poses[e.from]! * e.transform
                size += 1
                for n in adjacency[e.to] where !visited[n.other] { frontier.append((e.to, n.other, n.transform, n.weight)) }
            }
            if size > bestCount {
                bestCount = size
                best = poses
            }
        }
        return best
    }

    // MARK: - Estratégia da branch do pipeline (vizinhas + ICP + grafo de poses)

    static func solveWithICP(foreground: [DepthFrame?], settings: Settings,
                             log: (String) -> Void, progress: (Double, String) -> Void) throws -> SfMPoses {
        var report = Report()
        var clock = Date()
        func lap(_ stage: String) {
            log(String(format: "%@: %.1f s", stage, Date().timeIntervalSince(clock)))
            clock = Date()
        }

        // 1. Nuvens + pontos de interesse (em paralelo)
        progress(0, "Detectando pontos de interesse")
        let frames = prepareFrames(foreground, settings: settings)
        try Task.checkCancellation()
        let withFeatures = frames.compactMap { $0?.features.count }
        report.meanFeatures = withFeatures.isEmpty ? 0 : Double(withFeatures.reduce(0, +)) / Double(withFeatures.count)
        let valid = frames.indices.filter { frames[$0] != nil }
        guard valid.count >= 3 else { throw HybridReconstructionError.tooFewPoses(valid.count) }
        // Alvos do ICP (grades de vizinhança) de cada foto, também em paralelo
        var targets = [ICPTarget?](repeating: nil, count: frames.count)
        targets.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: valid.count) { n in
                let i = valid[n]
                out[i] = ICPTarget(cloud: frames[i]!.cloud, distances: settings.icp.maxDistances)
            }
        }
        lap("Pontos de interesse (ORB) e nuvens")

        // Palpite grosseiro: câmera parada e objeto deslocado pelo centroide
        let reference = frames[valid[0]]!.centroid
        let rough: [simd_float4x4?] = frames.map { f in
            guard let f else { return nil }
            var m = matrix_identity_float4x4
            m.columns.3 = SIMD4(reference - f.centroid, 1)
            return m
        }

        // 2–3. Ligações entre fotos vizinhas (cada par é independente: em paralelo)
        progress(0.2, "Alinhando fotos vizinhas")
        var pairs: [(i: Int, j: Int)] = []
        for (n, a) in valid.enumerated() {
            for b in valid[(n + 1)...].prefix(settings.sequentialNeighbors) { pairs.append((a, b)) }
        }
        report.sequentialPairsTried = pairs.count
        let sequential = alignPairs(pairs, frames: frames, targets: targets, rough: rough, settings: settings,
                                    extraGuesses: nil, minInliers: settings.minInlierFraction, maxRMSE: settings.maxRMSE)
        try Task.checkCancellation()
        var edges: [Edge] = []
        var ransacInliers: [Int] = []
        for (k, result) in sequential.enumerated() {
            guard let result else { continue }
            if let r = result.ransacInliers { ransacInliers.append(r) }
            if result.fromFeatures { report.featureInitializedEdges += 1 }
            edges.append(Edge(i: pairs[k].i, j: pairs[k].j, relative: result.transform, isSequential: true,
                              ransacPairs: result.ransacPairs))
        }
        report.sequentialEdges = edges.count
        lap("Casamento + RANSAC + ICP das vizinhas")

        var poses = chainPoses(count: frames.count, edges: edges)
        let component = poses.indices.filter { poses[$0] != nil }
        guard component.count >= 3 else { throw HybridReconstructionError.tooFewPoses(component.count) }
        if component.count < valid.count {
            log("\(valid.count - component.count) foto(s) não se ligaram às demais e foram ignoradas.")
        }

        // Fechamentos de laço (em paralelo)
        progress(0.6, "Procurando fechamentos de laço")
        let candidates = loopCandidates(poses: poses, settings: settings)
        report.loopPairsTried = candidates.count
        let chained: [simd_float4x4?] = candidates.map { c in
            guard let pi = poses[c.i], let pj = poses[c.j] else { return nil }
            return pi.rigidInverse * pj
        }
        let loops = alignPairs(candidates, frames: frames, targets: targets, rough: rough, settings: settings,
                               extraGuesses: chained, minInliers: settings.loopMinInlierFraction,
                               maxRMSE: settings.loopMaxRMSE)
        for (k, result) in loops.enumerated() {
            guard let result else { continue }
            edges.append(Edge(i: candidates[k].i, j: candidates[k].j, relative: result.transform, isSequential: false,
                              ransacPairs: result.ransacPairs))
            report.loopEdges += 1
        }
        report.meanRansacInliers = ransacInliers.isEmpty ? 0 : Double(ransacInliers.reduce(0, +)) / Double(ransacInliers.count)
        try Task.checkCancellation()
        lap("Fechamentos de laço")

        // 4. Grafo de poses
        progress(0.85, "Otimizando as poses (grafo de poses)")
        let index = Dictionary(uniqueKeysWithValues: component.enumerated().map { ($1, $0) })
        var graphEdges: [PoseGraphEdge] = []
        for e in edges {
            guard let gi = index[e.i], let gj = index[e.j], let tgt = targets[e.i], let fj = frames[e.j] else { continue }
            var icpEdge = correspondences(source: fj.cloud, target: tgt, transform: e.relative,
                                          samples: settings.edgeSamples, radius: settings.icp.maxDistances.last ?? 0.005)
            icpEdge.i = gi
            icpEdge.j = gj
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
        report.graph = PoseGraphOptimizer.optimize(poses: &compact, edges: graphEdges, fixed: 0, parameters: settings.poseGraph)
        for (k, f) in component.enumerated() { poses[f] = compact[k] }
        lap("Grafo de poses")

        // 5. Ajuste pelo erro de reprojeção (precisão de pixel; corrige o "escorregamento" do ICP)
        if settings.reprojectionRefinement {
            progress(0.92, "Ajustando as poses pela reprojeção")
            let intrinsics = component.map { frames[$0]!.intrinsics }
            for pass in 0..<settings.reprojectionPasses {
                try Task.checkCancellation()
                let observations = reprojectionObservations(component: component, compact: compact, frames: frames,
                                                            settings: settings)
                let r = ReprojectionAdjustment.adjust(poses: &compact, intrinsics: intrinsics, observations: observations,
                                                      fixed: 0, parameters: settings.reprojection)
                if pass == 0 { report.reprojection = r } else {
                    report.reprojection?.finalMedian = r.finalMedian
                    report.reprojection?.kept = r.kept
                    report.reprojection?.observations = r.observations
                }
            }
            for (k, f) in component.enumerated() { poses[f] = compact[k] }
            lap("Ajuste por reprojeção")
        }
        report.lines.forEach(log)
        progress(1, "Poses prontas")

        return SfMPoses(poses: poses, observations: Array(repeating: [], count: frames.count),
                        isMetric: true, source: sourceName(.icp))
    }

    // MARK: - Reprojeção

    /// Observações para o ajuste por reprojeção: pontos de interesse casados entre cada foto e as
    /// seguintes na captura e entre fotos distantes com vista parecida (pelas poses atuais).
    /// Os índices das observações são posições em `component` (o mesmo de `compact`).
    static func reprojectionObservations(component: [Int], compact: [simd_float4x4], frames: [PreparedFrame?],
                                         settings: Settings) -> [ReprojectionAdjustment.Observation] {
        var pairs = Set<SIMD2<Int32>>()
        for a in component.indices {
            for b in (a + 1)..<min(component.count, a + 1 + settings.reprojectionNeighbors) {
                pairs.insert(SIMD2(Int32(a), Int32(b)))
            }
        }
        let maxAngle = settings.reprojectionMaxAngleDegrees * .pi / 180
        for b in component.indices {
            var list: [(a: Int, angle: Float)] = []
            for a in 0..<b where b - a > settings.reprojectionNeighbors {
                let rel = compact[a].rigidInverse * compact[b]
                let angle = simd_quatf(rel.upperLeft3x3).angle
                let wrapped = abs(angle > .pi ? 2 * .pi - angle : angle)
                if wrapped < maxAngle && simd_length(rel.translation) < 0.25 { list.append((a, wrapped)) }
            }
            list.sort { $0.angle < $1.angle }
            var chosen: [Int] = []
            for c in list where chosen.allSatisfy({ abs($0 - c.a) >= 3 }) {
                chosen.append(c.a)
                if chosen.count >= settings.reprojectionViewPairs { break }
            }
            for a in chosen { pairs.insert(SIMD2(Int32(a), Int32(b))) }
        }
        let list = Array(pairs)
        var perPair = [[ReprojectionAdjustment.Observation]](repeating: [], count: list.count)
        perPair.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: list.count) { k in
                let a = Int(list[k].x), b = Int(list[k].y)
                guard let fa = frames[component[a]], let fb = frames[component[b]] else { return }
                var obs: [ReprojectionAdjustment.Observation] = []
                for m in FeatureMatcher.match(fb.features, fa.features, parameters: settings.matcher) {
                    // Ponto de a visto em b, e ponto de b visto em a (cada lado com a sua profundidade)
                    if let p = fa.featurePoints[m.train] {
                        obs.append(.init(source: a, target: b, point: p, pixel: fb.features.keypoints[m.query].position))
                    }
                    if let p = fb.featurePoints[m.query] {
                        obs.append(.init(source: b, target: a, point: p, pixel: fa.features.keypoints[m.train].position))
                    }
                }
                out[k] = obs
            }
        }
        return perPair.flatMap { $0 }
    }

    // MARK: - Fotos

    static func prepareFrames(_ foreground: [DepthFrame?], settings: Settings) -> [PreparedFrame?] {
        var out = [PreparedFrame?](repeating: nil, count: foreground.count)
        out.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let result = buffer
            DispatchQueue.concurrentPerform(iterations: foreground.count) { i in
                guard let frame = foreground[i] else { return }
                result[i] = prepare(frame, settings: settings)
            }
        }
        return out
    }

    /// Nuvem e pontos de interesse de uma foto já recortada ao objeto.
    static func prepare(_ frame: DepthFrame, settings: Settings) -> PreparedFrame? {
        let cloud = frame.pointCloud(stride: settings.icpStride)
        guard cloud.count >= 200, !frame.rgb.isEmpty else { return nil }
        let gray = GrayImage(rgb: frame.rgb, width: frame.width, height: frame.height)
        let depth = frame.depth, w = frame.width, h = frame.height
        // Só onde há profundidade do objeto, com margem (cantos na silhueta contra o fundo são instáveis)
        let features = ORBDetector.detect(gray, parameters: settings.orb) { x, y in
            guard x >= 2, y >= 2, x < w - 2, y < h - 2 else { return false }
            return depth[y * w + x] > 0 && depth[(y - 2) * w + x] > 0 && depth[(y + 2) * w + x] > 0
                && depth[y * w + x - 2] > 0 && depth[y * w + x + 2] > 0
        }
        let points = features.keypoints.map { kp -> SIMD3<Float>? in
            featureDepth(frame, at: kp.position).map { frame.intrinsics.unproject(u: kp.position.x, v: kp.position.y, depth: $0) }
        }
        let centroid = cloud.points.reduce(.zero, +) / Float(cloud.count)
        return PreparedFrame(cloud: cloud, features: features, featurePoints: points, centroid: centroid,
                             intrinsics: frame.intrinsics)
    }

    /// Mediana da profundidade 3×3 em volta do ponto; `nil` se faltar medida ou houver salto.
    static func featureDepth(_ frame: DepthFrame, at p: SIMD2<Float>) -> Float? {
        let x = Int(p.x.rounded()), y = Int(p.y.rounded())
        guard x >= 1, y >= 1, x < frame.width - 1, y < frame.height - 1 else { return nil }
        var values: [Float] = []
        values.reserveCapacity(9)
        for dy in -1...1 { for dx in -1...1 { values.append(frame.depth[(y + dy) * frame.width + x + dx]) } }
        guard values.allSatisfy({ $0 > 0 }) else { return nil }
        values.sort()
        let median = values[4]
        guard values[8] - values[0] < 0.02 * median else { return nil }
        return median
    }

    // MARK: - Pares de fotos

    struct Edge {
        var i: Int
        var j: Int
        /// Leva a câmera j para a câmera i.
        var relative: simd_float4x4
        var isSequential: Bool
        var ransacPairs: [(source: SIMD3<Float>, target: SIMD3<Float>)]
    }

    struct PairAlignment: @unchecked Sendable {
        var transform: simd_float4x4
        var fromFeatures: Bool
        var ransacInliers: Int?
        var ransacPairs: [(source: SIMD3<Float>, target: SIMD3<Float>)]
    }

    /// Alinha vários pares em paralelo.
    static func alignPairs(_ pairs: [(i: Int, j: Int)], frames: [PreparedFrame?], targets: [ICPTarget?],
                           rough: [simd_float4x4?], settings: Settings, extraGuesses: [simd_float4x4?]?,
                           minInliers: Float, maxRMSE: Float) -> [PairAlignment?] {
        var out = [PairAlignment?](repeating: nil, count: pairs.count)
        out.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let result = buffer
            DispatchQueue.concurrentPerform(iterations: pairs.count) { k in
                let (i, j) = pairs[k]
                guard let target = targets[i] else { return }
                result[k] = alignPair(i: i, j: j, frames: frames, target: target, rough: rough, settings: settings,
                                      extraGuess: extraGuesses?[k] ?? nil, minInliers: minInliers, maxRMSE: maxRMSE)
            }
        }
        return out
    }

    /// Alinha a foto `j` à foto `i`: casamento + RANSAC dá um palpite e o ICP refina. Também tenta a
    /// partir do palpite grosseiro e de `extraGuess`; fica com o melhor resultado aceitável.
    static func alignPair(i: Int, j: Int, frames: [PreparedFrame?], target: ICPTarget, rough: [simd_float4x4?],
                          settings: Settings, extraGuess: simd_float4x4? = nil,
                          minInliers: Float, maxRMSE: Float) -> PairAlignment? {
        guard let fi = frames[i], let fj = frames[j] else { return nil }
        // (palpite, veio dos pontos de interesse, maior raio de busca do ICP)
        var guesses: [(simd_float4x4, Bool, Float)] = []
        let matches = FeatureMatcher.match(fj.features, fi.features, parameters: settings.matcher)
        var src: [SIMD3<Float>] = [], dst: [SIMD3<Float>] = []
        for m in matches {
            guard let a = fj.featurePoints[m.query], let b = fi.featurePoints[m.train] else { continue }
            src.append(a)
            dst.append(b)
        }
        let ransac = RigidRANSAC.estimate(source: src, target: dst, parameters: settings.ransac, seed: UInt64(i * 7919 + j))
        if let ransac { guesses.append((ransac.transform, true, settings.fineICPStartDistance)) }
        if let extraGuess { guesses.append((extraGuess, false, settings.fineICPStartDistance * 2)) }
        if let ri = rough[i], let rj = rough[j] { guesses.append((ri.rigidInverse * rj, false, .infinity)) }
        guesses.append((matrix_identity_float4x4, false, .infinity))

        var best: (result: PointToPlaneICP.Result, fromFeatures: Bool)?
        for (guess, fromFeatures, start) in guesses {
            guard let r = PointToPlaneICP.align(source: fj.cloud, target: target, initial: guess, parameters: settings.icp,
                                                maxStartDistance: start),
                  r.inlierFraction >= minInliers, r.rmse <= maxRMSE else { continue }
            if best == nil || score(r) > score(best!.result) { best = (r, fromFeatures) }
            // Palpite dos pontos de interesse já bom: não precisa tentar os outros
            if fromFeatures && r.inlierFraction > 0.6 { break }
        }
        guard let best else { return nil }
        var kept: [(source: SIMD3<Float>, target: SIMD3<Float>)] = []
        if let ransac {
            // Pares do RANSAC que continuam concordando com o resultado do ICP
            for k in ransac.inliers
            where simd_distance(best.result.transform.transformPoint(src[k]), dst[k]) < settings.ransac.inlierThreshold {
                kept.append((src[k], dst[k]))
            }
        }
        return PairAlignment(transform: best.result.transform, fromFeatures: best.fromFeatures,
                             ransacInliers: ransac?.inliers.count, ransacPairs: kept)
    }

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

    /// Poses iniciais encadeando as ligações (busca em largura na maior parte conectada).
    static func chainPoses(count: Int, edges: [Edge]) -> [simd_float4x4?] {
        var adjacency = [[(other: Int, transform: simd_float4x4)]](repeating: [], count: count)
        for e in edges {
            adjacency[e.i].append((e.j, e.relative))            // pose_j = pose_i · rel
            adjacency[e.j].append((e.i, e.relative.rigidInverse))
        }
        var best: [simd_float4x4?] = Array(repeating: nil, count: count)
        var bestCount = 0
        var visited = [Bool](repeating: false, count: count)
        for start in 0..<count where !visited[start] && !adjacency[start].isEmpty {
            var poses: [simd_float4x4?] = Array(repeating: nil, count: count)
            poses[start] = matrix_identity_float4x4
            visited[start] = true
            var queue = [start], head = 0
            while head < queue.count {
                let a = queue[head]; head += 1
                // Prefere as ligações mais curtas (vizinhas diretas), mais precisas
                for (b, t) in adjacency[a].sorted(by: { abs($0.other - a) < abs($1.other - a) }) where !visited[b] {
                    visited[b] = true
                    poses[b] = poses[a]! * t
                    queue.append(b)
                }
            }
            if queue.count > bestCount {
                bestCount = queue.count
                best = poses
            }
        }
        return best
    }

    /// Pares de fotos distantes na sequência mas com vista parecida (pela pose encadeada).
    static func loopCandidates(poses: [simd_float4x4?], settings: Settings) -> [(i: Int, j: Int)] {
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
