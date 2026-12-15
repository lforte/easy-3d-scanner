import Foundation
import simd

/// Imagem em tons de cinza (0...255 em Float), linha a linha a partir do topo.
nonisolated struct GrayImage: Sendable {
    var width: Int
    var height: Int
    var pixels: [Float]

    init(width: Int, height: Int, pixels: [Float]? = nil) {
        self.width = width
        self.height = height
        self.pixels = pixels ?? [Float](repeating: 0, count: width * height)
    }

    /// Luminância (Rec. 601) de uma imagem RGB alinhada ao mapa de profundidade.
    init(rgb: [SIMD3<UInt8>], width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = rgb.map { 0.299 * Float($0.x) + 0.587 * Float($0.y) + 0.114 * Float($0.z) }
    }

    @inline(__always) subscript(x: Int, y: Int) -> Float { pixels[y * width + x] }

    /// Valor com interpolação bilinear (coordenadas fora da imagem são presas à borda).
    func bilinear(_ x: Float, _ y: Float) -> Float {
        let fx = min(max(x, 0), Float(width - 1)), fy = min(max(y, 0), Float(height - 1))
        let x0 = min(Int(fx), width - 2), y0 = min(Int(fy), height - 2)
        let ax = fx - Float(x0), ay = fy - Float(y0)
        let i = y0 * width + x0
        let top = pixels[i] * (1 - ax) + pixels[i + 1] * ax
        let bottom = pixels[i + width] * (1 - ax) + pixels[i + width + 1] * ax
        return top * (1 - ay) + bottom * ay
    }

    /// Imagem reduzida pelo fator `scale` (< 1), com média de área aproximada por bilinear.
    func resized(scale: Float) -> GrayImage {
        let w = max(8, Int(Float(width) * scale)), h = max(8, Int(Float(height) * scale))
        var out = GrayImage(width: w, height: h)
        let inv = 1 / scale
        for y in 0..<h {
            for x in 0..<w {
                // Centro do pixel de destino na imagem de origem
                out.pixels[y * w + x] = bilinear((Float(x) + 0.5) * inv - 0.5, (Float(y) + 0.5) * inv - 0.5)
            }
        }
        return out
    }

    /// Desfoque gaussiano separável (σ em pixels).
    func blurred(sigma: Float) -> GrayImage {
        let radius = max(1, Int((sigma * 2.5).rounded(.up)))
        var kernel = (-radius...radius).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let sum = kernel.reduce(0, +)
        kernel = kernel.map { $0 / sum }
        var tmp = [Float](repeating: 0, count: pixels.count)
        for y in 0..<height {
            for x in 0..<width {
                var s: Float = 0
                for k in -radius...radius {
                    let xx = min(max(x + k, 0), width - 1)
                    s += pixels[y * width + xx] * kernel[k + radius]
                }
                tmp[y * width + x] = s
            }
        }
        var out = GrayImage(width: width, height: height)
        for y in 0..<height {
            for x in 0..<width {
                var s: Float = 0
                for k in -radius...radius {
                    let yy = min(max(y + k, 0), height - 1)
                    s += tmp[yy * width + x] * kernel[k + radius]
                }
                out.pixels[y * width + x] = s
            }
        }
        return out
    }
}

/// Descritor binário de 256 bits (4 palavras de 64 bits).
nonisolated struct BinaryDescriptor: Sendable, Equatable {
    var w0: UInt64 = 0, w1: UInt64 = 0, w2: UInt64 = 0, w3: UInt64 = 0

    @inline(__always) func distance(to o: BinaryDescriptor) -> Int {
        (w0 ^ o.w0).nonzeroBitCount + (w1 ^ o.w1).nonzeroBitCount
            + (w2 ^ o.w2).nonzeroBitCount + (w3 ^ o.w3).nonzeroBitCount
    }

    mutating func setBit(_ i: Int) {
        let bit = UInt64(1) << UInt64(i & 63)
        switch i >> 6 {
        case 0: w0 |= bit
        case 1: w1 |= bit
        case 2: w2 |= bit
        default: w3 |= bit
        }
    }
}

/// Ponto de interesse detectado numa imagem.
nonisolated struct Keypoint: Sendable {
    /// Posição em pixels da imagem original (nível 0 da pirâmide).
    var position: SIMD2<Float>
    /// Orientação (radianos), pelo centroide de intensidade.
    var angle: Float
    /// Resposta de Harris (força do canto).
    var response: Float
    /// Nível da pirâmide em que foi detectado.
    var level: Int
}

/// Conjunto de pontos de interesse de uma foto, com descritores.
nonisolated struct FeatureSet: Sendable {
    var keypoints: [Keypoint] = []
    var descriptors: [BinaryDescriptor] = []
    var count: Int { keypoints.count }
}

/// Detector e descritor no estilo ORB (Rublee et al., 2011), implementação própria em Swift:
///
/// - **FAST-9** (Rosten & Drummond): um pixel é canto se 9 pixels contíguos do círculo de 16 em
///   volta são todos mais claros ou todos mais escuros que ele por mais de `fastThreshold`;
/// - **nota de Harris** para escolher os melhores cantos, distribuídos numa grade (evita que todos
///   fiquem na região mais texturizada, como a barba);
/// - **orientação** pelo centroide de intensidade do círculo de raio 15;
/// - **BRIEF rotacionado**: 256 comparações de intensidade entre pares de pontos sorteados (com
///   semente fixa) numa vizinhança suavizada, giradas pela orientação do ponto;
/// - **pirâmide** de imagens para tolerar mudança de distância entre fotos.
///
/// O padrão de pares é sorteado aqui mesmo (distribuição gaussiana, como no BRIEF original), sem
/// copiar a tabela aprendida do OpenCV.
nonisolated enum ORBDetector {

    struct Parameters: Sendable {
        var maxFeatures = 1500
        var fastThreshold: Float = 12
        /// Se vier menos que isso, repete com o limiar pela metade (rosto liso, pouca luz).
        var minFeatures = 300
        var levels = 3
        var scaleFactor: Float = 1.3
        /// Tamanho da célula da grade de distribuição (pixels do nível 0).
        var gridCell = 24
        /// Máximo de pontos por célula.
        var perCell = 6
    }

    private static let patchRadius = 15
    /// Margem para o padrão girado não sair da imagem (15·√2 ≈ 21,2).
    private static let border = 23

    /// Círculo de Bresenham de raio 3 usado pelo FAST (16 pixels, em ordem).
    private static let circle: [SIMD2<Int>] = [
        SIMD2(0, -3), SIMD2(1, -3), SIMD2(2, -2), SIMD2(3, -1), SIMD2(3, 0), SIMD2(3, 1), SIMD2(2, 2), SIMD2(1, 3),
        SIMD2(0, 3), SIMD2(-1, 3), SIMD2(-2, 2), SIMD2(-3, 1), SIMD2(-3, 0), SIMD2(-3, -1), SIMD2(-2, -2), SIMD2(-1, -3)
    ]

    /// 256 pares de pontos (x1, y1, x2, y2) do descritor, sorteados de uma gaussiana com σ = 31/5,
    /// como no BRIEF, com semente fixa (resultado reprodutível em todos os aparelhos).
    static let pattern: [SIMD4<Float>] = {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> Float {
            // SplitMix64 → número uniforme em (0, 1)
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return (Float(z >> 40) + 0.5) / Float(1 << 24)
        }
        func gaussian() -> Float {
            // Box-Muller, preso ao raio do patch
            let v = (-2 * log(next())).squareRoot() * cos(2 * .pi * next()) * 31 / 5
            return min(max(v, -Float(patchRadius)), Float(patchRadius))
        }
        return (0..<256).map { _ in SIMD4(gaussian(), gaussian(), gaussian(), gaussian()) }
    }()

    /// Detecta e descreve os pontos de interesse. `mask(x, y)` (em pixels do nível 0) diz se o
    /// ponto pode ser usado (ex.: só onde há profundidade válida do objeto).
    static func detect(_ image: GrayImage, parameters: Parameters = Parameters(),
                       mask: (@Sendable (Int, Int) -> Bool)? = nil) -> FeatureSet {
        var result = detect(image, parameters: parameters, threshold: parameters.fastThreshold, mask: mask)
        if result.count < parameters.minFeatures {
            result = detect(image, parameters: parameters, threshold: parameters.fastThreshold / 2, mask: mask)
        }
        return result
    }

    private static func detect(_ image: GrayImage, parameters p: Parameters, threshold: Float,
                               mask: (@Sendable (Int, Int) -> Bool)?) -> FeatureSet {
        // Pirâmide
        var levels = [image]
        var scales: [Float] = [1]
        for l in 1..<max(1, p.levels) {
            let s = pow(1 / p.scaleFactor, Float(l))
            levels.append(image.resized(scale: s))
            scales.append(s)
        }

        // Candidatos de todos os níveis
        struct Candidate { var x: Int; var y: Int; var level: Int; var score: Float; var x0: Float; var y0: Float }
        var perLevel = [[Candidate]](repeating: [], count: levels.count)
        perLevel.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: levels.count) { l in
                let img = levels[l]
                let corners = fastCorners(img, threshold: threshold)
                var list: [Candidate] = []
                list.reserveCapacity(corners.count)
                for c in corners {
                    let x0 = Float(c.x) / scales[l], y0 = Float(c.y) / scales[l]
                    if let mask, !mask(Int(x0.rounded()), Int(y0.rounded())) { continue }
                    let h = harris(img, c.x, c.y)
                    guard h > 0 else { continue }
                    list.append(Candidate(x: c.x, y: c.y, level: l, score: h, x0: x0, y0: y0))
                }
                out[l] = list
            }
        }
        var candidates = perLevel.flatMap { $0 }

        // Distribui na grade: no máximo `perCell` por célula, os mais fortes
        candidates.sort { $0.score > $1.score }
        let cols = image.width / p.gridCell + 1, rows = image.height / p.gridCell + 1
        var cellCount = [Int](repeating: 0, count: cols * rows)
        var chosen: [Candidate] = []
        for c in candidates {
            let cell = min(rows - 1, Int(c.y0) / p.gridCell) * cols + min(cols - 1, Int(c.x0) / p.gridCell)
            guard cellCount[cell] < p.perCell else { continue }
            cellCount[cell] += 1
            chosen.append(c)
            if chosen.count >= p.maxFeatures { break }
        }

        // Orientação e descritor (na imagem suavizada de cada nível)
        let smooth = levels.map { $0.blurred(sigma: 2) }
        var keypoints = [Keypoint](repeating: Keypoint(position: .zero, angle: 0, response: 0, level: 0), count: chosen.count)
        var descriptors = [BinaryDescriptor](repeating: BinaryDescriptor(), count: chosen.count)
        keypoints.withUnsafeMutableBufferPointer { kb in
            descriptors.withUnsafeMutableBufferPointer { db in
                nonisolated(unsafe) let kOut = kb
                nonisolated(unsafe) let dOut = db
                let chunks = 8
                DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                    let lo = chosen.count * chunk / chunks, hi = chosen.count * (chunk + 1) / chunks
                    for i in lo..<hi {
                        let c = chosen[i]
                        let angle = orientation(levels[c.level], c.x, c.y)
                        kOut[i] = Keypoint(position: SIMD2(c.x0, c.y0), angle: angle, response: c.score, level: c.level)
                        dOut[i] = describe(smooth[c.level], c.x, c.y, angle: angle)
                    }
                }
            }
        }
        return FeatureSet(keypoints: keypoints, descriptors: descriptors)
    }

    // MARK: - FAST-9

    /// Cantos FAST-9 com supressão de não-máximos 3×3 (pela soma das diferenças absolutas).
    static func fastCorners(_ img: GrayImage, threshold t: Float) -> [SIMD2<Int>] {
        let w = img.width, h = img.height
        guard w > 2 * border, h > 2 * border else { return [] }
        let offsets = circle.map { $0.y * w + $0.x }
        var score = [Float](repeating: 0, count: w * h)
        img.pixels.withUnsafeBufferPointer { px in
            score.withUnsafeMutableBufferPointer { sb in
                nonisolated(unsafe) let out = sb
                DispatchQueue.concurrentPerform(iterations: h - 2 * border) { row in
                    let y = row + border
                    var ring = [Float](repeating: 0, count: 16)
                    for x in border..<(w - border) {
                        let i = y * w + x
                        let c = px[i]
                        let hi = c + t, lo = c - t
                        // Teste rápido: dos pixels 0, 4, 8 e 12, pelo menos 2 vizinhos (em 9 seguidos)
                        // precisam passar do limiar
                        let p0 = px[i + offsets[0]], p8 = px[i + offsets[8]]
                        let p4 = px[i + offsets[4]], p12 = px[i + offsets[12]]
                        let bright = (p0 > hi ? 1 : 0) + (p4 > hi ? 1 : 0) + (p8 > hi ? 1 : 0) + (p12 > hi ? 1 : 0)
                        let dark = (p0 < lo ? 1 : 0) + (p4 < lo ? 1 : 0) + (p8 < lo ? 1 : 0) + (p12 < lo ? 1 : 0)
                        guard bright >= 2 || dark >= 2 else { continue }
                        for k in 0..<16 { ring[k] = px[i + offsets[k]] }
                        if hasArc(ring, above: hi) || hasArc(ring, below: lo) {
                            var s: Float = 0
                            for k in 0..<16 { s += max(0, abs(ring[k] - c) - t) }
                            out[i] = s
                        }
                    }
                }
            }
        }
        var corners: [SIMD2<Int>] = []
        for y in border..<(h - border) {
            for x in border..<(w - border) {
                let s = score[y * w + x]
                guard s > 0 else { continue }
                var isMax = true
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let o = score[(y + dy) * w + x + dx]
                        if o > s || (o == s && (dy < 0 || (dy == 0 && dx < 0))) { isMax = false }
                    }
                }
                if isMax { corners.append(SIMD2(x, y)) }
            }
        }
        return corners
    }

    @inline(__always) private static func hasArc(_ ring: [Float], above v: Float) -> Bool {
        var run = 0
        for k in 0..<25 {
            if ring[k & 15] > v { run += 1; if run >= 9 { return true } } else { run = 0 }
        }
        return false
    }

    @inline(__always) private static func hasArc(_ ring: [Float], below v: Float) -> Bool {
        var run = 0
        for k in 0..<25 {
            if ring[k & 15] < v { run += 1; if run >= 9 { return true } } else { run = 0 }
        }
        return false
    }

    // MARK: - Harris, orientação e BRIEF

    /// Resposta de Harris (det − 0,04·traço²) numa janela 7×7 com gradientes de Sobel.
    static func harris(_ img: GrayImage, _ x: Int, _ y: Int) -> Float {
        let w = img.width
        var a: Float = 0, b: Float = 0, c: Float = 0
        img.pixels.withUnsafeBufferPointer { p in
            for dy in -3...3 {
                for dx in -3...3 {
                    let i = (y + dy) * w + x + dx
                    let gx = (p[i - w + 1] + 2 * p[i + 1] + p[i + w + 1]) - (p[i - w - 1] + 2 * p[i - 1] + p[i + w - 1])
                    let gy = (p[i + w - 1] + 2 * p[i + w] + p[i + w + 1]) - (p[i - w - 1] + 2 * p[i - w] + p[i - w + 1])
                    a += gx * gx
                    b += gy * gy
                    c += gx * gy
                }
            }
        }
        let scale: Float = 1 / (49 * 64 * 255 * 255)
        a *= scale; b *= scale; c *= scale
        return a * b - c * c - 0.04 * (a + b) * (a + b)
    }

    /// Ângulo do vetor do centro ao centroide de intensidade do disco de raio 15.
    static func orientation(_ img: GrayImage, _ x: Int, _ y: Int) -> Float {
        var m10: Float = 0, m01: Float = 0
        let r = patchRadius
        let w = img.width
        img.pixels.withUnsafeBufferPointer { p in
            for dy in -r...r {
                let span = Int(Float(r * r - dy * dy).squareRoot())
                let row = (y + dy) * w + x
                for dx in -span...span {
                    let v = p[row + dx]
                    m10 += Float(dx) * v
                    m01 += Float(dy) * v
                }
            }
        }
        return atan2(m01, m10)
    }

    /// BRIEF rotacionado: bit i = 1 se o 1º ponto do par i (girado por `angle`) é mais escuro que o 2º.
    static func describe(_ smooth: GrayImage, _ x: Int, _ y: Int, angle: Float) -> BinaryDescriptor {
        let ca = cos(angle), sa = sin(angle)
        var d = BinaryDescriptor()
        let w = smooth.width
        let cx = Float(x), cy = Float(y)
        smooth.pixels.withUnsafeBufferPointer { p in
            for (i, pair) in pattern.enumerated() {
                let ax = Int((cx + ca * pair.x - sa * pair.y).rounded())
                let ay = Int((cy + sa * pair.x + ca * pair.y).rounded())
                let bx = Int((cx + ca * pair.z - sa * pair.w).rounded())
                let by = Int((cy + sa * pair.z + ca * pair.w).rounded())
                if p[ay * w + ax] < p[by * w + bx] { d.setBit(i) }
            }
        }
        return d
    }
}

/// Correspondência entre o ponto `query` de uma foto e o ponto `train` de outra.
nonisolated struct FeatureMatch: Sendable, Equatable {
    var query: Int
    var train: Int
    var distance: Int
}

/// Casamento de descritores binários por força bruta (distância de Hamming), com teste da razão de
/// Lowe e verificação mútua (o par tem que ser o melhor nos dois sentidos).
nonisolated enum FeatureMatcher {

    struct Parameters: Sendable {
        /// Distância de Hamming máxima aceita (de 256 bits).
        var maxDistance = 64
        /// Melhor / segundo melhor: abaixo disso o par é ambíguo e é descartado.
        var ratio: Float = 0.8
        var mutual = true
    }

    static func match(_ a: FeatureSet, _ b: FeatureSet, parameters p: Parameters = Parameters()) -> [FeatureMatch] {
        guard a.count > 0, b.count > 0 else { return [] }
        let forward = bestMatches(a.descriptors, b.descriptors, ratio: p.ratio)
        let backward = p.mutual ? bestMatches(b.descriptors, a.descriptors, ratio: 1) : []
        var out: [FeatureMatch] = []
        for (i, m) in forward.enumerated() {
            guard m.index >= 0, m.distance <= p.maxDistance else { continue }
            if p.mutual && backward[m.index].index != i { continue }
            out.append(FeatureMatch(query: i, train: m.index, distance: m.distance))
        }
        return out
    }

    /// Para cada descritor de `query`, o índice do mais próximo em `train` (−1 se reprovado na razão).
    private static func bestMatches(_ query: [BinaryDescriptor], _ train: [BinaryDescriptor],
                                    ratio: Float) -> [(index: Int, distance: Int)] {
        var out = [(index: Int, distance: Int)](repeating: (-1, 999), count: query.count)
        out.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let result = buffer
            train.withUnsafeBufferPointer { t in
                let chunks = min(8, max(1, query.count / 64))
                DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                    let lo = query.count * chunk / chunks, hi = query.count * (chunk + 1) / chunks
                    for i in lo..<hi {
                        let q = query[i]
                        var best = Int.max, second = Int.max, bestIndex = -1
                        for j in 0..<t.count {
                            let d = q.distance(to: t[j])
                            if d < best { second = best; best = d; bestIndex = j } else if d < second { second = d }
                        }
                        if ratio < 1, second < Int.max, Float(best) > ratio * Float(second) { bestIndex = -1 }
                        result[i] = (bestIndex, best)
                    }
                }
            }
        }
        return out
    }
}
