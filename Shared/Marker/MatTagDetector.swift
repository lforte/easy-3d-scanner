import Foundation
import CoreVideo
import simd

/// Imagem em tons de cinza, usada para ler as etiquetas do tapete e medir a nitidez.
nonisolated struct LumaImage: Sendable {
    let width: Int
    let height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(pixels.count == width * height)
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// Copia a luminância de um quadro da câmera (YCbCr) ou de uma foto (BGRA), reduzindo por um fator
    /// inteiro (média do bloco) para que o lado maior não passe de `maxSide`.
    init?(_ buffer: CVPixelBuffer, maxSide: Int = .max) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let planar = CVPixelBufferIsPlanar(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard planar || format == kCVPixelFormatType_32BGRA || format == kCVPixelFormatType_OneComponent8 else { return nil }
        let w = planar ? CVPixelBufferGetWidthOfPlane(buffer, 0) : CVPixelBufferGetWidth(buffer)
        let h = planar ? CVPixelBufferGetHeightOfPlane(buffer, 0) : CVPixelBufferGetHeight(buffer)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let row = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        let tenBit = [kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange].contains(format)
        let bgra = format == kCVPixelFormatType_32BGRA
        let f = max(1, Int((Double(max(w, h)) / Double(maxSide)).rounded(.up)))
        let ow = w / f, oh = h / f
        guard ow > 0, oh > 0 else { return nil }
        width = ow
        height = oh
        pixels = [UInt8](unsafeUninitializedCapacity: ow * oh) { out, count in
            nonisolated(unsafe) let dst = out.baseAddress!
            nonisolated(unsafe) let src = base
            DispatchQueue.concurrentPerform(iterations: oh) { y in
                for x in 0..<ow {
                    var sum = 0
                    for j in 0..<f {
                        let line = src.advanced(by: (y * f + j) * row)
                        for i in 0..<f {
                            let column = x * f + i
                            if bgra {
                                let p = line.advanced(by: column * 4).assumingMemoryBound(to: UInt8.self)
                                sum += (Int(p[0]) * 29 + Int(p[1]) * 150 + Int(p[2]) * 77) >> 8
                            } else if tenBit {
                                sum += Int(line.advanced(by: column * 2).assumingMemoryBound(to: UInt16.self).pointee >> 8)
                            } else {
                                sum += Int(line.advanced(by: column).assumingMemoryBound(to: UInt8.self).pointee)
                            }
                        }
                    }
                    dst[y * ow + x] = UInt8(sum / (f * f))
                }
            }
            count = ow * oh
        }
    }

    /// Copia uma imagem já decodificada.
    init?(_ image: CGImage) {
        let w = image.width, h = image.height
        var gray = [UInt8](repeating: 0, count: w * h)
        let drawn = gray.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn, w > 0, h > 0 else { return nil }
        self.init(width: w, height: h, pixels: gray)
    }

    /// Valor interpolado num ponto (coordenadas com o centro do pixel em ,5).
    @inline(__always) func sample(_ p: SIMD2<Double>) -> Double {
        let x = min(max(p.x - 0.5, 0), Double(width) - 1.001), y = min(max(p.y - 0.5, 0), Double(height) - 1.001)
        let ix = Int(x), iy = Int(y)
        let fx = x - Double(ix), fy = y - Double(iy)
        let i = iy * width + ix
        return pixels.withUnsafeBufferPointer { b in
            (Double(b[i]) * (1 - fx) + Double(b[i + 1]) * fx) * (1 - fy)
                + (Double(b[i + width]) * (1 - fx) + Double(b[i + width + 1]) * fx) * fy
        }
    }
}

/// Lê as etiquetas do tapete xadrez numa imagem e calcula onde a câmera está em relação ao tapete.
///
/// Passos: limiar adaptativo (aguenta sombra e luz desigual) → manchas escuras → as que têm quatro lados →
/// leitura dos bits → posição da câmera que melhor explica todos os cantos encontrados. Funciona com
/// qualquer parte do tapete à vista, a partir de duas etiquetas.
nonisolated enum MatTagDetector {

    struct Tag: Sendable {
        var id: Int
        /// Cantos na imagem, na mesma ordem de `MatTags.corners`.
        var corners: [SIMD2<Double>]
    }

    struct Detection: Sendable {
        var size: ScanMat.Size
        /// Câmera no referencial do tapete, nas convenções do ARKit (ver `MatFrameInfo`).
        var cameraInMat: simd_float4x4
        /// Etiquetas que concordam com a posição calculada.
        var tags: [Tag]
        /// Erro médio dos cantos, em pixels da imagem recebida.
        var rmsError: Double
    }

    /// - Parameter intrinsics: matriz da câmera em pixels de uma imagem com `imageWidth` de largura (a imagem
    ///   em cinza pode ser uma versão reduzida dela).
    static func detect(in image: LumaImage, intrinsics: simd_float3x3, imageWidth: Int) -> Detection? {
        let scale = Double(image.width) / Double(imageWidth)
        let camera = Camera(fx: Double(intrinsics.columns.0.x) * scale, fy: Double(intrinsics.columns.1.y) * scale,
                            cx: Double(intrinsics.columns.2.x) * scale, cy: Double(intrinsics.columns.2.y) * scale)
        return pose(of: findTags(in: image), camera: camera)
    }

    // MARK: - Etiquetas

    static func findTags(in image: LumaImage) -> [Tag] {
        var best: [Int: Tag] = [:]
        for blob in darkBlobs(in: image) {
            guard var quad = quadrilateral(from: blob.hull, darkPixels: blob.count) else { continue }
            guard refine(&quad, in: image), let (id, turns) = decode(quad, in: image) else { continue }
            // Reordena os cantos: a etiqueta aparece girada `turns` quartos de volta no sentido horário
            let corners = (0..<4).map { quad[($0 + turns) % 4] }
            if let old = best[id], area(old.corners) >= area(corners) { continue }
            best[id] = Tag(id: id, corners: corners)
        }
        return best.values.sorted { $0.id < $1.id }
    }

    private struct Blob { var hull: [SIMD2<Double>]; var count: Int }

    /// Manchas escuras (mais escuras que a média da vizinhança), com o contorno convexo de cada uma.
    private static func darkBlobs(in image: LumaImage) -> [Blob] {
        let w = image.width, h = image.height
        let radius = max(8, max(w, h) / 20)

        // Soma acumulada: média de qualquer janela em tempo constante
        let stride = w + 1
        var integral = [UInt32](repeating: 0, count: stride * (h + 1))
        integral.withUnsafeMutableBufferPointer { sum in
            image.pixels.withUnsafeBufferPointer { px in
                for y in 0..<h {
                    var line: UInt32 = 0
                    let above = y * stride, here = above + stride, src = y * w
                    for x in 0..<w {
                        line &+= UInt32(px[src + x])
                        sum[here + x + 1] = sum[above + x + 1] &+ line
                    }
                }
            }
        }

        struct Run { var y: Int32; var x0: Int32; var x1: Int32 }
        // Trechos escuros de cada linha, calculados em paralelo
        var perRow = [[Run]](repeating: [], count: h)
        perRow.withUnsafeMutableBufferPointer { rows in
            nonisolated(unsafe) let out = rows
            integral.withUnsafeBufferPointer { sum in
                image.pixels.withUnsafeBufferPointer { px in
                    nonisolated(unsafe) let sum = sum
                    nonisolated(unsafe) let px = px
                    DispatchQueue.concurrentPerform(iterations: h) { y in
                        var runs: [Run] = []
                        let y0 = max(0, y - radius) * stride, y1 = min(h, y + radius + 1) * stride
                        let rowsInWindow = (y1 - y0) / stride
                        var start = -1
                        for x in 0..<w {
                            let x0 = max(0, x - radius), x1 = min(w, x + radius + 1)
                            let total = Int(sum[y1 + x1] &- sum[y0 + x1] &- sum[y1 + x0] &+ sum[y0 + x0])
                            let n = rowsInWindow * (x1 - x0)
                            let p = Int(px[y * w + x])
                            // Pelo menos 12% e 6 níveis mais escuro que a média
                            let dark = p * n * 100 < total * 88 && (p + 6) * n < total
                            if dark {
                                if start < 0 { start = x }
                            } else if start >= 0 {
                                runs.append(Run(y: Int32(y), x0: Int32(start), x1: Int32(x)))
                                start = -1
                            }
                        }
                        if start >= 0 { runs.append(Run(y: Int32(y), x0: Int32(start), x1: Int32(w))) }
                        out[y] = runs
                    }
                }
            }
        }

        // Une os trechos que se tocam entre linhas vizinhas
        let runs = perRow.flatMap { $0 }
        var parent = Array(0..<runs.count)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        var previous = 0..<0, first = 0
        for y in 0..<h {
            let current = first..<(first + perRow[y].count)
            var i = previous.lowerBound
            for j in current {
                while i < previous.upperBound, runs[i].x1 <= runs[j].x0 { i += 1 }
                var k = i
                while k < previous.upperBound, runs[k].x0 < runs[j].x1 {
                    let a = find(k), b = find(j)
                    if a != b { parent[max(a, b)] = min(a, b) }
                    k += 1
                }
            }
            first = current.upperBound
            previous = current
        }

        struct Stats { var count = 0; var minX = Int32.max; var maxX = Int32.min; var minY = Int32.max; var maxY = Int32.min }
        var stats = [Stats](repeating: Stats(), count: runs.count)
        for (i, r) in runs.enumerated() {
            let root = find(i)
            stats[root].count += Int(r.x1 - r.x0)
            stats[root].minX = min(stats[root].minX, r.x0)
            stats[root].maxX = max(stats[root].maxX, r.x1)
            stats[root].minY = min(stats[root].minY, r.y)
            stats[root].maxY = max(stats[root].maxY, r.y + 1)
        }
        var slot = [Int32](repeating: -1, count: runs.count)
        var points: [[SIMD2<Float>]] = []
        var counts: [Int] = []
        for (root, s) in stats.enumerated() where s.count >= 40 {
            let bw = Int(s.maxX - s.minX), bh = Int(s.maxY - s.minY)
            guard bw >= 12, bh >= 8, bw < w * 3 / 5, bh < h * 3 / 5,
                  s.minX > 1, s.minY > 1, Int(s.maxX) < w - 1, Int(s.maxY) < h - 1 else { continue }
            slot[root] = Int32(points.count)
            points.append([])
            counts.append(s.count)
        }
        for (i, r) in runs.enumerated() {
            let k = Int(slot[find(i)])
            guard k >= 0 else { continue }
            for x in [r.x0, r.x1] {
                points[k].append(SIMD2(Float(x), Float(r.y)))
                points[k].append(SIMD2(Float(x), Float(r.y + 1)))
            }
        }
        return points.indices.map { k in
            Blob(hull: ConvexHull.of(points[k]).map { SIMD2<Double>($0) }, count: counts[k])
        }
    }

    /// Reduz um contorno convexo a quatro cantos, se ele for mesmo um quadrilátero.
    private static func quadrilateral(from hull: [SIMD2<Double>], darkPixels: Int) -> [SIMD2<Double>]? {
        let n = hull.count
        guard n >= 4 else { return nil }
        let hullArea = area(hull)
        // A etiqueta tem borda preta: de um terço a quase toda a área é escura
        guard hullArea > 80, (0.33...1.05).contains(Double(darkPixels) / hullArea) else { return nil }
        // Diagonal: o par de pontos mais distante; depois, o ponto mais afastado de cada lado
        var a = 0, c = 0, longest = 0.0
        for i in 0..<n { for j in (i + 1)..<n {
            let d = simd_length_squared(hull[i] - hull[j])
            if d > longest { longest = d; a = i; c = j }
        } }
        func farthest(_ range: some Sequence<Int>, _ p: Int, _ q: Int) -> Int? {
            range.map { $0 % n }.max { abs(cross(hull[p], hull[q], hull[$0])) < abs(cross(hull[p], hull[q], hull[$1])) }
        }
        guard let b0 = farthest((a + 1)..<c, a, c), let d0 = farthest((c + 1)..<(a + n), a, c) else { return nil }
        var idx = [a, b0, c, d0]
        // Troca cada canto pelo ponto que dá a maior área, até estabilizar
        for _ in 0..<4 {
            var changed = false
            for k in 0..<4 {
                let prev = idx[(k + 3) % 4], next = idx[(k + 1) % 4]
                let end = next > prev ? next : next + n
                guard let best = farthest((prev + 1)..<max(prev + 2, end), prev, next) else { continue }
                if best != idx[k], abs(cross(hull[prev], hull[next], hull[best])) > abs(cross(hull[prev], hull[next], hull[idx[k]])) + 1e-9 {
                    idx[k] = best
                    changed = true
                }
            }
            if !changed { break }
        }
        var quad = idx.map { hull[$0] }
        let quadArea = area(quad)
        guard quadArea > hullArea * 0.86 else { return nil }
        for k in 0..<4 where simd_length(quad[k] - quad[(k + 1) % 4]) < 7 { return nil }
        // Sentido horário na imagem (y para baixo)
        if cross(quad[0], quad[1], quad[2]) < 0 { quad.reverse() }
        return quad
    }

    /// Acha cada borda com precisão de fração de pixel, pelo degrau de brilho, e refaz os cantos.
    private static func refine(_ quad: inout [SIMD2<Double>], in image: LumaImage) -> Bool {
        var lines: [(point: SIMD2<Double>, direction: SIMD2<Double>)] = []
        for k in 0..<4 {
            let a = quad[k], b = quad[(k + 1) % 4]
            let length = simd_length(b - a)
            let direction = (b - a) / length
            let outward = SIMD2(direction.y, -direction.x) // para fora, com os cantos no sentido horário
            // Com a câmera baixa a etiqueta aparece achatada: a borda preta e a margem branca têm só 2 ou 3
            // pixels, e procurar mais longe que isso já cairia na casa vizinha
            let thickness = (abs(cross(a, b, quad[(k + 2) % 4])) + abs(cross(a, b, quad[(k + 3) % 4]))) / (2 * length)
            let reach = min(max(1.0, thickness / Double(MatTags.cells) * 0.75), 6.0)
            var hits: [SIMD2<Double>] = []
            let samples = min(24, max(8, Int(length / 3)))
            for s in 0..<samples {
                let t = 0.12 + 0.76 * Double(s) / Double(samples - 1)
                let base = a + (b - a) * t
                // O contorno pode estar deslocado de uma fração de pixel: vale o extremo de cada lado
                let inside = min(image.sample(base - outward * reach), image.sample(base - outward * reach * 0.5))
                let outside = max(image.sample(base + outward * reach), image.sample(base + outward * reach * 0.5))
                guard outside - inside > 14 else { continue }
                let middle = (inside + outside) / 2
                // Primeiro ponto, de dentro para fora, que cruza o brilho médio
                var offset = -reach
                var last = image.sample(base + outward * offset)
                while offset < reach {
                    let next = offset + 0.25
                    let value = image.sample(base + outward * next)
                    if last < middle, value >= middle {
                        hits.append(base + outward * (offset + 0.25 * (middle - last) / max(value - last, 1e-6)))
                        break
                    }
                    last = value
                    offset = next
                }
            }
            guard hits.count >= max(4, samples / 2), var line = fitLine(hits) else { return false }
            // Uma rodada sem os pontos fora da reta (outra mancha encostada, reflexo)
            let kept = hits.filter { abs(perpendicular($0 - line.point, line.direction)) < 0.8 }
            guard kept.count >= max(4, samples * 2 / 5), let better = fitLine(kept) else { return false }
            line = better
            lines.append(line)
        }
        var corners: [SIMD2<Double>] = []
        for k in 0..<4 {
            let p = lines[(k + 3) % 4], q = lines[k]
            let det = p.direction.x * q.direction.y - p.direction.y * q.direction.x
            guard abs(det) > 0.05 else { return false }
            let d = q.point - p.point
            let t = (d.x * q.direction.y - d.y * q.direction.x) / det
            let corner = p.point + p.direction * t
            guard simd_length(corner - quad[k]) < 8 else { return false }
            corners.append(corner)
        }
        quad = corners
        return true
    }

    private static func fitLine(_ points: [SIMD2<Double>]) -> (point: SIMD2<Double>, direction: SIMD2<Double>)? {
        guard points.count >= 2 else { return nil }
        let mean = points.reduce(.zero, +) / Double(points.count)
        var xx = 0.0, xy = 0.0, yy = 0.0
        for p in points {
            let d = p - mean
            xx += d.x * d.x; xy += d.x * d.y; yy += d.y * d.y
        }
        let angle = 0.5 * atan2(2 * xy, xx - yy)
        return (mean, SIMD2(cos(angle), sin(angle)))
    }

    @inline(__always) private static func perpendicular(_ v: SIMD2<Double>, _ d: SIMD2<Double>) -> Double { v.x * d.y - v.y * d.x }

    /// Lê os 4×4 bits, conferindo antes a borda preta e a margem branca em volta.
    private static func decode(_ quad: [SIMD2<Double>], in image: LumaImage) -> (id: Int, turns: Int)? {
        let unit = [SIMD2(0.0, 0.0), SIMD2(1.0, 0.0), SIMD2(1.0, 1.0), SIMD2(0.0, 1.0)]
        guard let H = homography(from: unit, to: quad) else { return nil }
        let cells = Double(MatTags.cells)
        func cell(_ r: Double, _ c: Double) -> Double {
            var sum = 0.0
            for dy in [-0.22, 0, 0.22] { for dx in [-0.22, 0, 0.22] {
                sum += image.sample(apply(H, SIMD2((c + 0.5 + dx) / cells, (r + 0.5 + dy) / cells)))
            } }
            return sum / 9
        }
        var border: [Double] = [], margin: [Double] = []
        for i in 0..<6 {
            let k = Double(i)
            border.append(cell(0, k)); border.append(cell(5, k))
            if i > 0, i < 5 { border.append(cell(k, 0)); border.append(cell(k, 5)) }
            margin.append(cell(-0.95, k)); margin.append(cell(5.95, k))
            margin.append(cell(k, -0.95)); margin.append(cell(k, 5.95))
        }
        let black = border.sorted()[border.count / 2], white = margin.sorted()[margin.count / 2]
        guard white - black > 22 else { return nil }
        let threshold = (black + white) / 2
        guard border.filter({ $0 > threshold }).count <= 1 else { return nil }
        var code: UInt16 = 0
        for r in 0..<4 { for c in 0..<4 where cell(Double(r + 1), Double(c + 1)) > threshold { code |= 1 << (r * 4 + c) } }
        return MatTags.match(code)
    }

    // MARK: - Posição da câmera

    struct Camera {
        var fx, fy, cx, cy: Double
        func normalize(_ p: SIMD2<Double>) -> SIMD2<Double> { SIMD2((p.x - cx) / fx, (p.y - cy) / fy) }
        func project(_ p: SIMD3<Double>) -> SIMD2<Double> { SIMD2(fx * p.x / p.z + cx, fy * p.y / p.z + cy) }
    }

    /// Tapete → câmera (câmera com x à direita, y para baixo, olhando para +z).
    private struct Pose { var r: simd_double3x3; var t: SIMD3<Double> }

    static func pose(of tags: [Tag], camera: Camera) -> Detection? {
        // Os números dizem o tamanho do papel: fica o que tiver mais etiquetas
        let bySize = Dictionary(grouping: tags) { MatTags.size(ofTag: $0.id) }
        guard let (size, candidates) = bySize.max(by: { $0.value.count < $1.value.count }), candidates.count >= 2 else { return nil }

        // Cada etiqueta dá uma primeira posição; vale a que mais etiquetas confirmam
        let tolerance = 3.0 + camera.fx * 0.001
        var inliers: [Tag] = []
        for tag in candidates {
            guard let guess = initialPose([tag], camera: camera) else { continue }
            for option in [guess, mirrored(guess)] {
                let start = refinePose(option, tags: [tag], camera: camera)
                let agreeing = candidates.filter { maxError($0, start, camera) < tolerance * 4 }
                guard agreeing.count > inliers.count else { continue }
                inliers = agreeing
            }
        }
        guard inliers.count >= 2, let first = bestPose(inliers, camera: camera) else { return nil }
        let kept = candidates.filter { maxError($0, first, camera) < tolerance }
        guard kept.count >= 2, let final = bestPose(kept, camera: camera) else { return nil }
        let rms = rmsError(kept, final, camera)
        guard rms < tolerance / 2, final.t.z > 0 else { return nil }

        // Inverte (câmera no tapete) e passa para os eixos do ARKit (y para cima, olhando para −z)
        let r = final.r.transpose
        let position = -(r * final.t)
        guard position.y > 0 else { return nil } // a câmera nunca vê o tapete por baixo
        let m = simd_float4x4(SIMD4(SIMD3<Float>(r.columns.0), 0), SIMD4(SIMD3<Float>(-r.columns.1), 0),
                              SIMD4(SIMD3<Float>(-r.columns.2), 0), SIMD4(SIMD3<Float>(position), 1))
        return Detection(size: size, cameraInMat: m, tags: kept, rmsError: rms)
    }

    private static func points(_ tag: Tag) -> [(mat: SIMD3<Double>, image: SIMD2<Double>)] {
        zip(MatTags.corners(ofTag: tag.id), tag.corners).map { (SIMD3($0.x, 0, $0.y), $1) }
    }

    /// Um plano visto de longe admite duas inclinações parecidas; testa as duas e fica com a de menor erro.
    private static func bestPose(_ tags: [Tag], camera: Camera) -> Pose? {
        guard let start = initialPose(tags, camera: camera) else { return nil }
        let options = [start, mirrored(start)].map { refinePose($0, tags: tags, camera: camera) }
        return options.min { rmsError(tags, $0, camera) < rmsError(tags, $1, camera) }
    }

    private static func initialPose(_ tags: [Tag], camera: Camera) -> Pose? {
        let pairs = tags.flatMap(points)
        guard let H = homography(from: pairs.map { SIMD2($0.mat.x, $0.mat.z) }, to: pairs.map { camera.normalize($0.image) }) else { return nil }
        var a = H.columns.0, b = H.columns.1, t = H.columns.2
        let scale = 2 / (simd_length(a) + simd_length(b))
        guard scale.isFinite else { return nil }
        let sign: Double = t.z < 0 ? -1 : 1
        a *= scale * sign; b *= scale * sign; t *= scale * sign
        // Torna os eixos perpendiculares, repartindo a correção entre os dois
        let x = simd_normalize(a), z = simd_normalize(b)
        let sum = simd_normalize(x + z), difference = simd_normalize(x - z)
        let r1 = simd_normalize(sum + difference), r3 = simd_normalize(sum - difference)
        return Pose(r: simd_double3x3(r1, simd_cross(r3, r1), r3), t: t)
    }

    /// A outra inclinação possível do plano: normal refletida em torno da direção de visão.
    private static func mirrored(_ p: Pose) -> Pose {
        let view = simd_normalize(p.t), normal = p.r.columns.1
        let other = 2 * simd_dot(normal, view) * view - normal
        guard simd_dot(normal, other) > -0.999 else { return p }
        return Pose(r: simd_double3x3(simd_quatd(from: normal, to: other)) * p.r, t: p.t)
    }

    /// Gauss-Newton no erro de projeção dos cantos, com peso menor para cantos discrepantes.
    private static func refinePose(_ start: Pose, tags: [Tag], camera: Camera) -> Pose {
        let pairs = tags.flatMap(points)
        var pose = start
        for _ in 0..<12 {
            var A = [[Double]](repeating: [Double](repeating: 0, count: 7), count: 6)
            for pair in pairs {
                let rotated = pose.r * pair.mat
                let p = rotated + pose.t
                guard p.z > 1e-4 else { continue }
                let e = pair.image - camera.project(p)
                let error = simd_length(e)
                let weight = error > 1.5 ? 1.5 / error : 1
                let iz = 1 / p.z
                // Derivadas da projeção em relação à rotação (à esquerda) e à translação
                let du = SIMD3(camera.fx * iz, 0, -camera.fx * p.x * iz * iz)
                let dv = SIMD3(0, camera.fy * iz, -camera.fy * p.y * iz * iz)
                let ju = simd_cross(rotated, du), jv = simd_cross(rotated, dv)
                let rows = [([ju.x, ju.y, ju.z, du.x, du.y, du.z], e.x), ([jv.x, jv.y, jv.z, dv.x, dv.y, dv.z], e.y)]
                for (j, residual) in rows {
                    for r in 0..<6 {
                        for c in 0..<6 { A[r][c] += weight * j[r] * j[c] }
                        A[r][6] += weight * j[r] * residual
                    }
                }
            }
            for i in 0..<6 { A[i][i] *= 1.0001 }
            guard let step = solve(&A) else { break }
            let w = SIMD3(step[0], step[1], step[2]), angle = simd_length(w)
            if angle > 1e-12 { pose.r = simd_double3x3(simd_quatd(angle: min(angle, 0.5), axis: w / angle)) * pose.r }
            pose.t += SIMD3(step[3], step[4], step[5])
            if angle < 1e-7, simd_length(SIMD3(step[3], step[4], step[5])) < 1e-7 { break }
        }
        return pose
    }

    private static func maxError(_ tag: Tag, _ pose: Pose, _ camera: Camera) -> Double {
        points(tag).map { pair in
            let p = pose.r * pair.mat + pose.t
            return p.z > 1e-4 ? simd_length(pair.image - camera.project(p)) : .infinity
        }.max() ?? .infinity
    }

    private static func rmsError(_ tags: [Tag], _ pose: Pose, _ camera: Camera) -> Double {
        let squared = tags.flatMap(points).map { pair -> Double in
            let p = pose.r * pair.mat + pose.t
            return p.z > 1e-4 ? simd_length_squared(pair.image - camera.project(p)) : 1e9
        }
        return (squared.reduce(0, +) / Double(max(1, squared.count))).squareRoot()
    }

    // MARK: - Álgebra

    private static func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>) -> Double {
        (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
    }

    private static func area(_ p: [SIMD2<Double>]) -> Double {
        guard p.count >= 3 else { return 0 }
        var sum = 0.0
        for i in p.indices {
            let a = p[i], b = p[(i + 1) % p.count]
            sum += a.x * b.y - a.y * b.x
        }
        return abs(sum) / 2
    }

    @inline(__always) private static func apply(_ H: simd_double3x3, _ p: SIMD2<Double>) -> SIMD2<Double> {
        let v = H * SIMD3(p.x, p.y, 1)
        return SIMD2(v.x / v.z, v.y / v.z)
    }

    /// Homografia de mínimos quadrados (4 ou mais pares), com os pontos normalizados antes.
    static func homography(from a: [SIMD2<Double>], to b: [SIMD2<Double>]) -> simd_double3x3? {
        guard a.count == b.count, a.count >= 4 else { return nil }
        func normalizer(_ p: [SIMD2<Double>]) -> (SIMD2<Double>, Double) {
            let mean = p.reduce(.zero, +) / Double(p.count)
            let spread = p.map { simd_length($0 - mean) }.reduce(0, +) / Double(p.count)
            return (mean, spread > 1e-12 ? 1 / spread : 1)
        }
        let (ca, sa) = normalizer(a), (cb, sb) = normalizer(b)
        var A = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
        for (p0, q0) in zip(a, b) {
            let p = (p0 - ca) * sa, q = (q0 - cb) * sb
            let rows = [([p.x, p.y, 1, 0, 0, 0, -q.x * p.x, -q.x * p.y], q.x), ([0, 0, 0, p.x, p.y, 1, -q.y * p.x, -q.y * p.y], q.y)]
            for (j, value) in rows {
                for r in 0..<8 {
                    for c in 0..<8 { A[r][c] += j[r] * j[c] }
                    A[r][8] += j[r] * value
                }
            }
        }
        guard let h = solve(&A) else { return nil }
        let H = simd_double3x3(rows: [SIMD3(h[0], h[1], h[2]), SIMD3(h[3], h[4], h[5]), SIMD3(h[6], h[7], 1)])
        let Ta = simd_double3x3(rows: [SIMD3(sa, 0, -ca.x * sa), SIMD3(0, sa, -ca.y * sa), SIMD3(0, 0, 1)])
        let Tb = simd_double3x3(rows: [SIMD3(1 / sb, 0, cb.x), SIMD3(0, 1 / sb, cb.y), SIMD3(0, 0, 1)])
        return Tb * H * Ta
    }

    /// Eliminação de Gauss com pivô; a última coluna é o lado direito.
    private static func solve(_ m: inout [[Double]]) -> [Double]? {
        let n = m.count
        for i in 0..<n {
            let pivot = (i..<n).max { abs(m[$0][i]) < abs(m[$1][i]) }!
            guard abs(m[pivot][i]) > 1e-14 else { return nil }
            m.swapAt(i, pivot)
            for r in (i + 1)..<n {
                let f = m[r][i] / m[i][i]
                if f != 0 { for c in i...n { m[r][c] -= f * m[i][c] } }
            }
        }
        var x = [Double](repeating: 0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var v = m[i][n]
            for c in (i + 1)..<n { v -= m[i][c] * x[c] }
            x[i] = v / m[i][i]
        }
        return x
    }
}
