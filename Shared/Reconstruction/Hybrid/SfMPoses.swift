import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import simd

/// Uma observação de um ponto 3D da fotogrametria numa foto: onde ele aparece (pixel do mapa de
/// profundidade, centro do pixel nos inteiros) e a profundidade (Z) que a fotogrametria dá a ele na
/// câmera dessa foto, na escala arbitrária da reconstrução.
nonisolated struct SfMObservation: Sendable, Equatable {
    var pixel: SIMD2<Float>
    var depth: Float
}

/// Poses calculadas pela fotogrametria (SfM), ainda sem escala métrica.
nonisolated struct SfMPoses: Sendable {
    /// Câmera → mundo de cada foto (`nil` = foto não registrada). Translação em unidades arbitrárias.
    var poses: [simd_float4x4?]
    /// Observações de cada foto, para ajustar a escala pela profundidade TrueDepth.
    var observations: [[SfMObservation]]
    /// Erro médio de reprojeção informado pela ferramenta (pixels da imagem exportada), se houver.
    var meanReprojectionError: Double?
    /// Pontos 3D da reconstrução esparsa.
    var pointCount = 0
    /// Translações já em metros (poses calculadas com a própria profundidade TrueDepth): sem ajuste de escala.
    var isMetric = false
    /// Descrição da fonte das poses, para o relatório (ex.: "COLMAP", "ORB + ICP no aparelho").
    var source: String?
}

// MARK: - Escala pela profundidade

/// Escala métrica de uma reconstrução por fotogrametria, comparando a profundidade que ela dá a cada
/// ponto com a medida pelo TrueDepth no mesmo pixel.
nonisolated enum SfMScale {

    struct Fit: Sendable {
        /// Metros por unidade da reconstrução.
        var scale: Float
        /// Desvio relativo típico entre as razões (mediana dos desvios absolutos / escala).
        var spread: Float
        /// Observações usadas (dentro de ±10% da mediana) e total com profundidade válida.
        var inliers: Int
        var samples: Int
    }

    /// Ajusta a escala por mediana das razões `profundidade TrueDepth / profundidade SfM`, seguida de
    /// média das razões a menos de 10% da mediana. Pixels de borda (salto de profundidade na
    /// vizinhança 3×3) são ignorados: ali o TrueDepth mistura frente e fundo.
    static func fit(_ sfm: SfMPoses, frames: [DepthFrame?]) -> Fit? {
        var ratios: [Float] = []
        for (i, list) in sfm.observations.enumerated() {
            guard i < frames.count, let frame = frames[i], sfm.poses[i] != nil else { continue }
            for o in list where o.depth > 0 {
                guard let d = stableDepth(frame, at: o.pixel) else { continue }
                ratios.append(d / o.depth)
            }
        }
        guard ratios.count >= 20 else { return nil }
        ratios.sort()
        let median = ratios[ratios.count / 2]
        let deviations = ratios.map { abs($0 - median) }.sorted()
        let mad = deviations[deviations.count / 2]
        let inliers = ratios.filter { abs($0 - median) < 0.1 * median }
        guard !inliers.isEmpty else { return nil }
        let mean = inliers.reduce(0, +) / Float(inliers.count)
        return Fit(scale: mean, spread: mad / median, inliers: inliers.count, samples: ratios.count)
    }

    /// Profundidade no pixel mais próximo, se os 3×3 vizinhos também têm medida e diferem menos de 2%.
    static func stableDepth(_ frame: DepthFrame, at p: SIMD2<Float>) -> Float? {
        let x = Int(p.x.rounded()), y = Int(p.y.rounded())
        guard x >= 1, y >= 1, x < frame.width - 1, y < frame.height - 1 else { return nil }
        let d = frame.depth[y * frame.width + x]
        guard d > 0 else { return nil }
        for dy in -1...1 {
            for dx in -1...1 {
                let n = frame.depth[(y + dy) * frame.width + x + dx]
                if n <= 0 || abs(n - d) > 0.02 * d { return nil }
            }
        }
        return d
    }

    /// Escala pela consistência da profundidade entre fotos próximas na sequência (para fontes de pose
    /// sem pontos 3D, como a fotogrametria da Apple): procura o fator `s` das translações que faz os
    /// pontos medidos numa foto caírem sobre a profundidade medida nas fotos `gaps` posições adiante.
    /// Custo = média do erro de profundidade truncado em `cap` (robusto a oclusões e bordas).
    static func fitByDepthConsistency(poses: [simd_float4x4?], frames: [DepthFrame?], range: ClosedRange<Float> = 0.7...1.4,
                                      gaps: [Int] = [2, 4, 8], stride: Int = 6, cap: Float = 0.01) -> Fit? {
        // Pontos (câmera) de cada foto, amostrados
        let clouds = frames.map { $0?.pointCloud(stride: stride).points ?? [] }
        var pairs: [(Int, Int)] = []
        for i in poses.indices where poses[i] != nil && !clouds[i].isEmpty {
            for g in gaps where i + g < poses.count && poses[i + g] != nil && frames[i + g] != nil { pairs.append((i, i + g)) }
        }
        guard pairs.count >= 3 else { return nil }
        func cost(_ s: Float) -> Float {
            var total: Float = 0
            var count = 0
            for (i, j) in pairs {
                guard let pi = poses[i], let pj = poses[j], let fj = frames[j] else { continue }
                var a = pi, b = pj
                a.columns.3 = SIMD4(pi.translation * s, 1)
                b.columns.3 = SIMD4(pj.translation * s, 1)
                let m = b.rigidInverse * a
                for p in clouds[i] {
                    let q = m.transformPoint(p)
                    guard q.z > 0.05 else { continue }
                    let uv = fj.intrinsics.project(q)
                    let x = Int(uv.x.rounded()), y = Int(uv.y.rounded())
                    guard x >= 0, y >= 0, x < fj.width, y < fj.height else { continue }
                    let d = fj.depth[y * fj.width + x]
                    guard d > 0 else { continue }
                    total += min(abs(d - q.z), cap)
                    count += 1
                }
            }
            return count > 0 ? total / Float(count) : .infinity
        }
        // Busca em grade e depois refinamento em volta do melhor
        var best = range.lowerBound, bestCost = Float.infinity
        var step = (range.upperBound - range.lowerBound) / 70
        var lo = range.lowerBound, hi = range.upperBound
        for _ in 0..<3 {
            var s = lo
            while s <= hi + 1e-6 {
                let c = cost(s)
                if c < bestCost { bestCost = c; best = s }
                s += step
            }
            lo = max(range.lowerBound, best - step)
            hi = min(range.upperBound, best + step)
            step /= 10
        }
        return Fit(scale: best, spread: bestCost, inliers: pairs.count, samples: pairs.count)
    }

    /// Poses com a translação em metros.
    static func scaled(_ poses: [simd_float4x4?], by s: Float) -> [simd_float4x4?] {
        poses.map { pose in
            guard var m = pose else { return nil }
            m.columns.3 = SIMD4(m.translation * s, 1)
            return m
        }
    }
}

// MARK: - Modelo de texto do COLMAP

/// Leitura do modelo esparso do COLMAP em texto (`images.txt` e `points3D.txt`).
nonisolated enum ColmapTextModel {

    struct Image: Sendable {
        var id: Int
        var name: String
        /// Mundo → câmera (convenção do COLMAP: X direita, Y baixo, Z frente — a mesma do app).
        var worldToCamera: simd_float4x4
        /// Pontos 2D (pixels do COLMAP: canto superior esquerdo da imagem em (0, 0)) e o id do ponto 3D (-1 = nenhum).
        var points: [(xy: SIMD2<Float>, point3D: Int)]
    }

    struct Point: Sendable {
        var position: SIMD3<Float>
        var error: Float
    }

    static func parseImages(_ text: String) -> [Image] {
        var out: [Image] = []
        var header: [Substring]?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("#") { continue }
            if let h = header {
                header = nil
                guard h.count >= 10, let id = Int(h[0]),
                      let qw = Float(h[1]), let qx = Float(h[2]), let qy = Float(h[3]), let qz = Float(h[4]),
                      let tx = Float(h[5]), let ty = Float(h[6]), let tz = Float(h[7]) else { continue }
                let r = simd_float3x3(simd_quatf(ix: qx, iy: qy, iz: qz, r: qw).normalized)
                var points: [(SIMD2<Float>, Int)] = []
                let f = line.split(separator: " ")
                var k = 0
                while k + 2 < f.count {
                    if let x = Float(f[k]), let y = Float(f[k + 1]), let p = Int(f[k + 2]) { points.append((SIMD2(x, y), p)) }
                    k += 3
                }
                // O nome pode ter espaços: é tudo depois do id da câmera
                let name = h[9...].joined(separator: " ")
                out.append(Image(id: id, name: name,
                                 worldToCamera: simd_float4x4(rotation: r, translation: SIMD3(tx, ty, tz)),
                                 points: points))
            } else {
                let f = line.split(separator: " ")
                if f.count >= 10 { header = f }
            }
        }
        return out
    }

    static func parsePoints(_ text: String) -> [Int: Point] {
        var out: [Int: Point] = [:]
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let f = line.split(separator: " ", maxSplits: 8)
            guard f.count >= 8, let id = Int(f[0]), let x = Float(f[1]), let y = Float(f[2]), let z = Float(f[3]),
                  let e = Float(f[7]) else { continue }
            out[id] = Point(position: SIMD3(x, y, z), error: e)
        }
        return out
    }

    /// Converte o modelo em poses e observações para as fotos `names` (na ordem da captura).
    /// - Parameter pixelScale: lado da imagem exportada / lado do mapa de profundidade.
    static func sfmPoses(images: [Image], points: [Int: Point], names: [String], pixelScale: Float) -> SfMPoses {
        let index = Dictionary(names.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        var poses = [simd_float4x4?](repeating: nil, count: names.count)
        var observations = [[SfMObservation]](repeating: [], count: names.count)
        var errorSum: Double = 0
        for image in images {
            guard let i = index[image.name] else { continue }
            poses[i] = image.worldToCamera.rigidInverse
            for (xy, id) in image.points where id >= 0 {
                guard let p = points[id] else { continue }
                let z = image.worldToCamera.transformPoint(p.position).z
                guard z > 0 else { continue }
                // COLMAP: centro do 1º pixel em 0,5. Mapa de profundidade: centro nos inteiros.
                let pixel = xy / pixelScale - 0.5
                observations[i].append(SfMObservation(pixel: pixel, depth: z))
            }
        }
        for p in points.values { errorSum += Double(p.error) }
        return SfMPoses(poses: poses, observations: observations,
                        meanReprojectionError: points.isEmpty ? nil : errorSum / Double(points.count),
                        pointCount: points.count)
    }
}

// MARK: - Fotos para a fotogrametria

/// Prepara as fotos para uma ferramenta de fotogrametria: JPEG sem distorção de lente (projeção
/// pinhole com os intrínsecos do TrueDepth, ampliados `scale` vezes), na orientação do sensor (a mesma
/// do mapa de profundidade), e uma máscara do objeto tirada da profundidade.
nonisolated enum SfMImageExport {

    /// Intrínsecos da imagem exportada no padrão do COLMAP (`fx, fy, cx, cy`, centro do 1º pixel em 0,5).
    static func colmapIntrinsics(_ k: PinholeIntrinsics, scale: Int) -> [Float] {
        let s = Float(scale)
        return [k.fx * s, k.fy * s, (k.cx + 0.5) * s, (k.cy + 0.5) * s]
    }

    /// Foto sem distorção em `frame.width·scale × frame.height·scale`, como JPEG.
    static func undistortedJPEG(photo url: URL, frame: DepthFrame, scale: Int, quality: Double = 0.92) -> Data? {
        let w = frame.width * scale, h = frame.height * scale
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceThumbnailMaxPixelSize: max(w, h)
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .high
        context.draw(thumb, in: CGRect(x: 0, y: 0, width: w, height: h))
        let src = RGBAImage(width: w, height: h,
                            pixels: Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: w * h * 4)))
        var out = src
        if let lens = frame.lens {
            // Lente em pixels da imagem exportada (centros nos inteiros)
            let s = Float(scale)
            let l = LensDistortion(table: lens.table, center: (lens.center + 0.5) * s - 0.5, maxRadius: lens.maxRadius * s)
            for y in 0..<h {
                for x in 0..<w {
                    let p = l.distort(SIMD2(Float(x), Float(y)))
                    let c = src.sample(p.x, p.y) * 255
                    let o = (y * w + x) * 4
                    out.pixels[o] = UInt8(min(255, c.x.rounded()))
                    out.pixels[o + 1] = UInt8(min(255, c.y.rounded()))
                    out.pixels[o + 2] = UInt8(min(255, c.z.rounded()))
                    out.pixels[o + 3] = 255
                }
            }
        }
        return out.encoded(as: .jpeg, quality: quality)
    }

    /// Máscara do objeto (branco = usar) na resolução exportada: pixels com profundidade depois do
    /// recorte de primeiro plano, dilatados `dilation` pixels do mapa (o cabelo e a silhueta têm bons
    /// pontos de interesse e às vezes ficam sem medida de profundidade).
    static func maskPNG(foreground: DepthFrame, scale: Int, dilation: Int = 4) -> Data? {
        let w = foreground.width, h = foreground.height
        var mask = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            for x in 0..<w where foreground.depth[y * w + x] > 0 {
                for dy in -dilation...dilation {
                    for dx in -dilation...dilation {
                        let xx = x + dx, yy = y + dy
                        if xx >= 0, yy >= 0, xx < w, yy < h { mask[yy * w + xx] = true }
                    }
                }
            }
        }
        let W = w * scale, H = h * scale
        var image = RGBAImage(width: W, height: H)
        for y in 0..<H {
            for x in 0..<W {
                let v: UInt8 = mask[(y / scale) * w + x / scale] ? 255 : 0
                let o = (y * W + x) * 4
                image.pixels[o] = v
                image.pixels[o + 1] = v
                image.pixels[o + 2] = v
                image.pixels[o + 3] = 255
            }
        }
        return image.encoded(as: .png)
    }
}

nonisolated extension RGBAImage {
    /// Imagem codificada (PNG ou JPEG).
    func encoded(as type: UTType, quality: Double = 0.92) -> Data? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
