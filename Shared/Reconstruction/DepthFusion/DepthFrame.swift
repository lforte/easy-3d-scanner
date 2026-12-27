import Foundation
import ImageIO
import simd

/// Intrínsecos de uma câmera pinhole, em pixels da imagem a que se referem.
///
/// Convenção de eixos da câmera (a mesma do AVFoundation/OpenCV): X para a direita,
/// Y para baixo e Z para a frente (para dentro da cena). Profundidade = coordenada Z.
nonisolated struct PinholeIntrinsics: Sendable, Equatable {
    var fx: Float
    var fy: Float
    var cx: Float
    var cy: Float

    /// Projeta um ponto da câmera na imagem (u, v).
    func project(_ p: SIMD3<Float>) -> SIMD2<Float> {
        SIMD2(fx * p.x / p.z + cx, fy * p.y / p.z + cy)
    }

    /// Ponto 3D da câmera correspondente ao pixel (u, v) com a profundidade informada.
    func unproject(u: Float, v: Float, depth: Float) -> SIMD3<Float> {
        SIMD3((u - cx) / fx * depth, (v - cy) / fy * depth, depth)
    }

    /// Converte a calibração do AVFoundation (em pixels de uma imagem de referência) para um mapa
    /// de `width` × `height`.
    ///
    /// Em alguns aparelhos (ex.: câmera frontal "quadrada" do iPhone 17) a referência vem em retrato
    /// enquanto o mapa de profundidade está em paisagem, e o ponto principal gravado não corresponde
    /// ao mapa. Por isso: a escala usa o lado maior, os eixos são trocados quando as orientações
    /// diferem, e um ponto principal longe do centro (> 15% do lado) é substituído pelo centro.
    static func fromCalibration(fx: Float, fy: Float, cx: Float, cy: Float,
                                referenceWidth: Float, referenceHeight: Float,
                                width: Int, height: Int) -> PinholeIntrinsics {
        let w = Float(width), h = Float(height)
        let s = max(w, h) / max(referenceWidth, referenceHeight)
        let swapped = (referenceWidth > referenceHeight) != (w > h)
        var k = swapped
            ? PinholeIntrinsics(fx: fy * s, fy: fx * s, cx: cy * s, cy: cx * s)
            : PinholeIntrinsics(fx: fx * s, fy: fy * s, cx: cx * s, cy: cy * s)
        if abs(k.cx - w / 2) > 0.15 * w || abs(k.cy - h / 2) > 0.15 * h {
            k.cx = w / 2
            k.cy = h / 2
        }
        return k
    }
}

/// Distorção radial da lente, no modelo da Apple (`AVCameraCalibrationData.lensDistortionLookupTable`).
///
/// A tabela guarda a ampliação relativa do raio para raios igualmente espaçados, do centro de
/// distorção (raio 0) até o canto mais distante da imagem. Ela leva um ponto da imagem ideal
/// (pinhole, sem distorção) ao ponto correspondente na imagem real, distorcida. A câmera frontal do
/// iPhone 17 desloca os pontos até ~1,6% do raio: ~4 pixels no mapa de profundidade e ~25 pixels
/// na foto em resolução cheia, o bastante para desalinhar a textura e entortar a geometria.
nonisolated struct LensDistortion: Sendable, Equatable {
    /// Ampliação relativa do raio (0 = sem distorção).
    var table: [Float]
    /// Centro da distorção, em pixels da imagem a que se refere.
    var center: SIMD2<Float>
    /// Raio do centro até o canto mais distante (corresponde ao último valor da tabela).
    var maxRadius: Float

    init(table: [Float], center: SIMD2<Float>, maxRadius: Float) {
        self.table = table
        self.center = center
        self.maxRadius = maxRadius
    }

    /// Distorção numa imagem `width` × `height`, com o raio máximo calculado como no exemplo da Apple.
    init(table: [Float], center: SIMD2<Float>, width: Int, height: Int) {
        let dx = max(center.x, Float(width) - center.x)
        let dy = max(center.y, Float(height) - center.y)
        self.init(table: table, center: center, maxRadius: (dx * dx + dy * dy).squareRoot())
    }

    /// Ampliação relativa num raio (interpolação linear na tabela).
    func magnification(atRadius r: Float) -> Float {
        guard table.count > 1, maxRadius > 0 else { return table.first ?? 0 }
        guard r < maxRadius else { return table[table.count - 1] }
        let f = r * Float(table.count - 1) / maxRadius
        let i = min(Int(f), table.count - 2)
        let t = f - Float(i)
        return table[i] * (1 - t) + table[i + 1] * t
    }

    /// Ponto da imagem real (distorcida) que corresponde ao ponto ideal `p`.
    func distort(_ p: SIMD2<Float>) -> SIMD2<Float> {
        let v = p - center
        return center + v * (1 + magnification(atRadius: simd_length(v)))
    }

    /// Ponto ideal que a lente leva até `p` na imagem real (inverte `distort` por iterações).
    func undistort(_ p: SIMD2<Float>) -> SIMD2<Float> {
        var q = p
        for _ in 0..<8 {
            let v = q - center
            q = center + (p - center) / (1 + magnification(atRadius: simd_length(v)))
        }
        return q
    }

    /// A mesma lente numa imagem `factor` vezes maior (ex.: do mapa de profundidade para a foto).
    func scaled(by factor: Float) -> LensDistortion {
        LensDistortion(table: table, center: center * factor, maxRadius: maxRadius * factor)
    }

    /// Deslocamento máximo, em pixels, que a lente causa nesta imagem.
    var maxShift: Float {
        table.indices.map { i in
            abs(table[i]) * maxRadius * Float(i) / Float(max(1, table.count - 1))
        }.max() ?? 0
    }

    /// Converte a calibração do AVFoundation (centro em pixels de uma imagem de referência) para um
    /// mapa de `width` × `height`, com a mesma troca de eixos de `PinholeIntrinsics.fromCalibration`.
    /// Um centro longe do meio da imagem (> 15% do lado) indica que a referência não corresponde ao
    /// mapa; nesse caso usa o centro do mapa.
    static func fromCalibration(table: [Float], centerX: Float, centerY: Float,
                                referenceWidth: Float, referenceHeight: Float,
                                width: Int, height: Int) -> LensDistortion? {
        guard table.count > 1, referenceWidth > 0, referenceHeight > 0 else { return nil }
        let w = Float(width), h = Float(height)
        let s = max(w, h) / max(referenceWidth, referenceHeight)
        let swapped = (referenceWidth > referenceHeight) != (w > h)
        var c = swapped ? SIMD2(centerY * s, centerX * s) : SIMD2(centerX * s, centerY * s)
        if abs(c.x - w / 2) > 0.15 * w || abs(c.y - h / 2) > 0.15 * h { c = SIMD2(w / 2, h / 2) }
        return LensDistortion(table: table, center: c, width: width, height: height)
    }
}

/// Nuvem de pontos com normais (opcionais) e cores RGB 0...1 (opcionais).
nonisolated struct PointCloud: Sendable {
    var points: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var colors: [SIMD3<Float>] = []
    /// Pontos na borda da área medida (vazio = nenhum). O ICP não usa pares com pontos de borda do alvo:
    /// eles "atraem" os pontos da origem que não têm correspondente real e entortam o alinhamento.
    var isBoundary: [Bool] = []

    var count: Int { points.count }
    var isEmpty: Bool { points.isEmpty }
    var hasNormals: Bool { normals.count == points.count && !points.isEmpty }

    /// Cópia com a transformação rígida aplicada aos pontos e às normais.
    func transformed(by m: simd_float4x4) -> PointCloud {
        let r = m.upperLeft3x3
        let t = m.translation
        return PointCloud(points: points.map { r * $0 + t },
                          normals: normals.map { r * $0 },
                          colors: colors,
                          isBoundary: isBoundary)
    }
}

/// Um quadro de profundidade: mapa de profundidade em metros + cor alinhada pixel a pixel,
/// como vem de uma foto HEIC tirada com a câmera TrueDepth (ou dupla traseira).
nonisolated struct DepthFrame: Sendable {
    var width: Int
    var height: Int
    /// Profundidade (Z, em metros) de cada pixel, linha a linha. 0 = sem medida.
    var depth: [Float]
    /// Cor RGB de cada pixel, alinhada ao mapa de profundidade. Vazio = sem cor.
    var rgb: [SIMD3<UInt8>]
    var intrinsics: PinholeIntrinsics
    /// Gravidade medida no momento da foto (referencial do aparelho), se houver.
    var gravity: SIMD3<Float>?
    /// Sentido "para cima" na imagem, em (u, v), deduzido da orientação EXIF da foto.
    var imageUp: SIMD2<Float> = SIMD2(0, -1)
    /// Distorção da lente da foto original, em pixels deste quadro. Quando presente, já foi removida
    /// da profundidade e da cor (veja `undistorted`); fica guardada para projetar na foto cheia.
    var lens: LensDistortion?

    init(width: Int, height: Int, depth: [Float], rgb: [SIMD3<UInt8>] = [],
         intrinsics: PinholeIntrinsics, gravity: SIMD3<Float>? = nil, imageUp: SIMD2<Float> = SIMD2(0, -1)) {
        precondition(depth.count == width * height, "Mapa de profundidade com tamanho errado")
        self.width = width
        self.height = height
        self.depth = depth
        self.rgb = rgb.count == width * height ? rgb : []
        self.intrinsics = intrinsics
        self.gravity = gravity
        self.imageUp = imageUp
    }

    var validPixelCount: Int { depth.reduce(0) { $0 + ($1 > 0 ? 1 : 0) } }

    /// Remove a distorção radial da lente: reamostra a profundidade e a cor numa grade pinhole ideal,
    /// com os mesmos intrínsecos. Daí em diante (ICP, TSDF, textura) tudo usa a projeção pinhole.
    ///
    /// A profundidade só é interpolada quando os 4 vizinhos têm medida e diferem menos de 2%; nas
    /// bordas do objeto usa o vizinho mais próximo, para não criar pontos entre o objeto e o fundo.
    func undistorted(by lens: LensDistortion) -> DepthFrame {
        var outDepth = [Float](repeating: 0, count: width * height)
        var outRGB = [SIMD3<UInt8>](repeating: .zero, count: rgb.isEmpty ? 0 : width * height)
        for y in 0..<height {
            for x in 0..<width {
                let p = lens.distort(SIMD2(Float(x), Float(y)))
                guard p.x >= 0, p.y >= 0, p.x <= Float(width - 1), p.y <= Float(height - 1) else { continue }
                let x0 = min(Int(p.x), width - 2), y0 = min(Int(p.y), height - 2)
                let fx = p.x - Float(x0), fy = p.y - Float(y0)
                let i00 = y0 * width + x0, i10 = i00 + 1, i01 = i00 + width, i11 = i01 + 1
                let o = y * width + x

                let d00 = depth[i00], d10 = depth[i10], d01 = depth[i01], d11 = depth[i11]
                let lo = min(min(d00, d10), min(d01, d11)), hi = max(max(d00, d10), max(d01, d11))
                if lo > 0 && hi < lo * 1.02 {
                    outDepth[o] = (d00 * (1 - fx) + d10 * fx) * (1 - fy) + (d01 * (1 - fx) + d11 * fx) * fy
                } else {
                    outDepth[o] = depth[Int(p.y.rounded()) * width + Int(p.x.rounded())]
                }

                if !rgb.isEmpty {
                    let c = (SIMD3<Float>(rgb[i00]) * (1 - fx) + SIMD3<Float>(rgb[i10]) * fx) * (1 - fy)
                        + (SIMD3<Float>(rgb[i01]) * (1 - fx) + SIMD3<Float>(rgb[i11]) * fx) * fy
                    outRGB[o] = SIMD3<UInt8>(simd_clamp(c.rounded(.toNearestOrEven), .zero, SIMD3(repeating: 255)))
                }
            }
        }
        var out = DepthFrame(width: width, height: height, depth: outDepth, rgb: outRGB,
                             intrinsics: intrinsics, gravity: gravity, imageUp: imageUp)
        out.lens = lens
        return out
    }

    /// Mantém só o objeto mais próximo da câmera: pixels com profundidade entre o ponto mais próximo
    /// da região central da imagem e esse ponto + `band`. O resto (parede, móveis ao fundo) vira 0.
    ///
    /// Necessário porque, com o aparelho parado e o objeto girando, o fundo não se move e
    /// "puxaria" o alinhamento (ICP) para a posição inicial.
    /// - Returns: a profundidade do ponto mais próximo, ou `nil` se não houver objeto na frente da câmera.
    @discardableResult
    mutating func isolateForeground(band: Float, minDepth: Float = 0.1, maxDepth: Float) -> Float? {
        var samples: [Float] = []
        let x0 = width / 5, x1 = width - width / 5
        let y0 = height / 5, y1 = height - height / 5
        for y in Swift.stride(from: y0, to: y1, by: 2) {
            for x in Swift.stride(from: x0, to: x1, by: 2) {
                let d = depth[y * width + x]
                if d > minDepth && d < maxDepth { samples.append(d) }
            }
        }
        guard samples.count >= 20 else { return nil }
        samples.sort()
        // 2º percentil: ignora alguns pixels isolados de ruído mais próximos que o objeto
        let near = samples[samples.count / 50]
        let lo = max(minDepth, near - 0.02)
        let hi = min(maxDepth, near + band)
        for i in depth.indices where !(depth[i] >= lo && depth[i] <= hi) {
            depth[i] = 0
        }
        return near
    }

    /// Mantém só a parte de cima do objeto: pixels até `height` metros abaixo do ponto mais alto, com
    /// "para cima" dado pela orientação da foto (`imageUp`). Serve para escanear só a cabeça quando o
    /// tronco se mexe em relação a ela (a pessoa segurando o celular).
    mutating func keepTop(height: Float) {
        let up = SIMD3<Float>(imageUp.x, imageUp.y, 0)
        var heights = [Float](repeating: -.infinity, count: depth.count)
        var values: [Float] = []
        for y in 0..<self.height {
            for x in 0..<width where depth[y * width + x] > 0 {
                let p = intrinsics.unproject(u: Float(x), v: Float(y), depth: depth[y * width + x])
                let h = simd_dot(p, up)
                heights[y * width + x] = h
                values.append(h)
            }
        }
        guard values.count > 100 else { return }
        values.sort()
        let top = values[values.count - 1 - values.count / 200] // ignora 0,5% de ruído no alto
        for i in depth.indices where heights[i] < top - height { depth[i] = 0 }
    }

    /// Converte o mapa de profundidade em nuvem de pontos (no referencial da câmera), com normais
    /// apontando para a câmera, usando um pixel a cada `stride`.
    /// Pixels em bordas de profundidade (saltos maiores que `maxJump` × profundidade × stride) são
    /// descartados: neles a medida mistura objeto e fundo. Os vizinhos dessas bordas e da área sem
    /// medida ficam marcados em `isBoundary`.
    func pointCloud(stride s: Int = 1, maxJump: Float = 0.02) -> PointCloud {
        var cloud = PointCloud()
        let k = intrinsics
        let hasColor = !rgb.isEmpty
        let step = max(1, s)
        let cols = (width - 1) / step + 1, rows = (height - 1) / step + 1

        // Profundidade na grade reduzida (0 fora da imagem)
        func depthAt(_ gx: Int, _ gy: Int) -> Float {
            guard gx >= 0, gy >= 0, gx < cols, gy < rows else { return 0 }
            return depth[gy * step * width + gx * step]
        }
        func continuous(_ a: Float, _ b: Float) -> Bool {
            a > 0 && b > 0 && abs(a - b) < maxJump * a * Float(step)
        }

        for gy in 0..<rows {
            for gx in 0..<cols {
                let d = depthAt(gx, gy)
                guard d > 0 else { continue }
                let dr = depthAt(gx + 1, gy), dd = depthAt(gx, gy + 1)
                guard continuous(d, dr), continuous(d, dd) else { continue }
                let x = gx * step, y = gy * step
                let p = k.unproject(u: Float(x), v: Float(y), depth: d)
                let pr = k.unproject(u: Float(x + step), v: Float(y), depth: dr)
                let pd = k.unproject(u: Float(x), v: Float(y + step), depth: dd)
                var n = simd_cross(pr - p, pd - p)
                let len = simd_length(n)
                guard len > 1e-12 else { continue }
                n /= len
                if simd_dot(n, p) > 0 { n = -n } // normal voltada para a câmera (que está na origem)
                // Borda: algum vizinho (à esquerda, acima ou dois passos adiante) falta ou é descontínuo
                let boundary = !continuous(d, depthAt(gx - 1, gy)) || !continuous(d, depthAt(gx, gy - 1))
                    || !continuous(dr, depthAt(gx + 2, gy)) || !continuous(dd, depthAt(gx, gy + 2))
                cloud.points.append(p)
                cloud.normals.append(n)
                cloud.isBoundary.append(boundary)
                if hasColor {
                    let c = rgb[y * width + x]
                    cloud.colors.append(SIMD3(Float(c.x), Float(c.y), Float(c.z)) / 255)
                }
            }
        }
        return cloud
    }
}

/// Sentido "para cima" na imagem crua (como o sensor gravou) para cada orientação EXIF (1...8).
nonisolated enum ExifOrientation {
    /// Orientação gravada no arquivo (1 se não houver).
    static func value(of url: URL) -> Int {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return 1 }
        return (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    }

    static func imageUp(_ orientation: Int) -> SIMD2<Float> {
        switch orientation {
        case 3, 4: return SIMD2(0, 1)   // linha 0 embaixo
        case 5, 6: return SIMD2(-1, 0)  // coluna 0 em cima
        case 7, 8: return SIMD2(1, 0)   // coluna 0 embaixo
        default: return SIMD2(0, -1)    // 1, 2: linha 0 em cima
        }
    }
}

nonisolated extension simd_float4x4 {
    /// Parte de rotação (3×3) da matriz.
    var upperLeft3x3: simd_float3x3 {
        simd_float3x3(SIMD3(columns.0.x, columns.0.y, columns.0.z),
                      SIMD3(columns.1.x, columns.1.y, columns.1.z),
                      SIMD3(columns.2.x, columns.2.y, columns.2.z))
    }

    var translation: SIMD3<Float> { SIMD3(columns.3.x, columns.3.y, columns.3.z) }

    /// Transformação rígida a partir de rotação e translação.
    init(rotation r: simd_float3x3, translation t: SIMD3<Float>) {
        self.init(SIMD4(r.columns.0, 0), SIMD4(r.columns.1, 0), SIMD4(r.columns.2, 0), SIMD4(t, 1))
    }

    /// Inversa de uma transformação rígida (mais barata e estável que a inversa genérica).
    var rigidInverse: simd_float4x4 {
        let rt = upperLeft3x3.transpose
        return simd_float4x4(rotation: rt, translation: -(rt * translation))
    }

    func transformPoint(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let v = self * SIMD4(p, 1)
        return SIMD3(v.x, v.y, v.z)
    }
}
