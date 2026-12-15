import Foundation
import simd

/// Poses de todas as fotos de uma captura TrueDepth, em metros.
nonisolated struct SolvedPoses: Sendable {
    /// Câmera → mundo de cada foto (`nil` = foto que não se ligou às demais).
    var poses: [simd_float4x4?]
    /// Erro de reprojeção mediano depois do ajuste global (pixels do mapa de profundidade).
    var reprojectionError: Double
    /// Observações de pontos de interesse mantidas no ajuste.
    var observationCount: Int
}

/// Posição da câmera em cada foto, sem `PhotogrammetrySession`: funciona em qualquer iPhone com
/// TrueDepth (inclusive sem LiDAR) e no Mac, com o mesmo código.
///
/// Segue a ideia da fotogrametria clássica (SfM), mas com a profundidade TrueDepth no lugar da
/// triangulação:
/// 1. pontos de interesse ORB em cada foto, só onde há profundidade do objeto;
/// 2. casamento entre **todos** os pares de fotos; cada par é validado por RANSAC 3D–3D (pontos com
///    profundidade) e refinado pelo erro de reprojeção; ficam os pares com muitos pontos concordantes.
///    Isso acha sozinho os "laços" (a pessoa volta a olhar para a câmera) sem depender de poses encadeadas;
/// 3. poses iniciais pela árvore das ligações mais fortes;
/// 4. ajuste global de todas as poses pelo erro de reprojeção (`ReprojectionAdjustment`).
///
/// As poses já saem em metros (vêm da própria profundidade TrueDepth), então não há ajuste de escala.
nonisolated enum FeaturePoseSolver {

    struct Settings: Sendable {
        /// Mínimo de casamentos com profundidade para testar um par…
        var minPairMatches = 20
        /// …e de observações concordantes (abaixo de `pairInlierPixels`, nos dois sentidos) para aceitá-lo.
        var minPairInliers = 30
        var pairInlierPixels: Float = 3
        /// Com mais fotos que isso, só testa pares até `maxPairGap` fotos de distância na sequência.
        var allPairsLimit = 160
        var maxPairGap = 60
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
        /// Ajuste pelo erro de reprojeção dos pontos de interesse.
        var reprojection = ReprojectionAdjustment.Parameters()
    }

    /// Dados de uma foto usados no alinhamento.
    struct PreparedFrame: Sendable {
        var features: FeatureSet
        /// Ponto 3D (câmera) de cada ponto de interesse; `nil` sem profundidade confiável.
        var featurePoints: [SIMD3<Float>?]
        var intrinsics: PinholeIntrinsics
    }

    // MARK: - Cálculo das poses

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

    /// Calcula as poses (câmera → mundo, em metros) a partir dos quadros já recortados ao objeto.
    /// - Parameter progress: fração 0…1 do alinhamento e a etapa.
    static func solve(foreground: [DepthFrame?], settings: Settings = Settings(),
                      log: (String) -> Void = { _ in },
                      progress: (Double, String) -> Void = { _, _ in }) throws -> SolvedPoses {
        var clock = Date()
        func lap(_ stage: String) {
            log(String(format: "%@: %.1f s", stage, Date().timeIntervalSince(clock)))
            clock = Date()
        }
        progress(0, "Detectando pontos de interesse")
        let frames = prepareFrames(foreground, settings: settings)
        try Task.checkCancellation()
        let valid = frames.indices.filter { frames[$0] != nil }
        guard valid.count >= 3 else { throw DepthFusionError.tooFewFrames(valid.count) }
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
        guard component.count >= 3 else { throw DepthFusionError.tooFewFrames(component.count) }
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
        return SolvedPoses(poses: poses, reprojectionError: Double(r.finalMedian), observationCount: r.kept)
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

    /// Pontos de interesse de uma foto já recortada ao objeto.
    static func prepare(_ frame: DepthFrame, settings: Settings) -> PreparedFrame? {
        // Objeto pequeno demais na foto (ou sem profundidade): não serve para alinhar
        guard !frame.rgb.isEmpty, frame.depth.lazy.filter({ $0 > 0 }).count >= 800 else { return nil }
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
        return PreparedFrame(features: features, featurePoints: points, intrinsics: frame.intrinsics)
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
}
