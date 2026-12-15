import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import simd

/// Câmera de uma foto para a texturização: intrínsecos numa resolução reduzida (a do mapa de
/// profundidade) e a cor nessa resolução, usada para igualar o brilho entre fotos.
nonisolated struct TextureCamera: Sendable {
    var intrinsics: PinholeIntrinsics
    var width: Int
    var height: Int
    /// Cor RGB na resolução reduzida (pode ser vazia).
    var rgb: [SIMD3<UInt8>]
    /// Tamanho da foto em resolução cheia (mesma proporção e orientação do mapa reduzido).
    var imageWidth: Int
    var imageHeight: Int
    /// Distorção da lente em pixels do mapa reduzido (a cor reduzida já vem sem ela; a foto cheia não).
    var lens: LensDistortion? = nil
}

/// Imagem RGBA de 8 bits por canal, linha a linha a partir do topo.
nonisolated struct RGBAImage: Sendable {
    var width: Int
    var height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int, pixels: [UInt8]? = nil) {
        self.width = width
        self.height = height
        self.pixels = pixels ?? [UInt8](repeating: 0, count: width * height * 4)
    }

    /// Cor 0...1 com interpolação bilinear; (x, y) em pixels com o centro do pixel nos inteiros.
    func sample(_ x: Float, _ y: Float) -> SIMD3<Float> {
        let fx = min(max(x, 0), Float(width - 1)), fy = min(max(y, 0), Float(height - 1))
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
        let ax = fx - Float(x0), ay = fy - Float(y0)
        func px(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let o = (y * width + x) * 4
            return SIMD3(Float(pixels[o]), Float(pixels[o + 1]), Float(pixels[o + 2]))
        }
        let top = px(x0, y0) * (1 - ax) + px(x1, y0) * ax
        let bottom = px(x0, y1) * (1 - ax) + px(x1, y1) * ax
        return (top * (1 - ay) + bottom * ay) / 255
    }

    /// Grava como PNG.
    func writePNG(to url: URL) throws {
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }
}

/// Textura de verdade a partir das fotos, para as malhas da reconstrução local (que só têm cor por
/// vértice, limitada ao tamanho dos voxels):
///
/// 1. para cada foto, desenha a malha num z-buffer (visibilidade) e dá uma nota a cada triângulo
///    visível: área projetada na foto × o quão de frente ele está;
/// 2. escolhe uma foto por triângulo, preferindo a mesma foto dos vizinhos (menos emendas);
/// 3. triângulos vizinhos com a mesma foto formam "ilhas"; cada ilha é um recorte da foto original,
///    em resolução cheia, colado num atlas;
/// 4. iguala o brilho entre fotos (a câmera ajusta a exposição sozinha) comparando a cor dos
///    vértices nas emendas;
/// 5. nivelamento das emendas (ideia do "global seam leveling" do mvs-texturing, Waechter et al. 2014):
///    um ajuste de cor por vértice de cada ilha, que zera a diferença nas emendas e varia suavemente
///    dentro da ilha, interpolado em cada pixel do triângulo.
///
/// Os passos 2 e 5 são a mesma ideia do mvs-texturing (BSD): seleção de vistas por MRF (aqui com nota
/// por área projetada × ângulo × nitidez e termo de Potts resolvido por ICM) e nivelamento de cor.
nonisolated enum PhotoTexturer {

    struct Settings: Sendable {
        /// Lado máximo do atlas (pixels).
        var maxAtlasSide = 4096
        /// Ângulo máximo entre a normal e a direção da câmera para usar uma foto.
        var maxViewAngleDegrees: Float = 75
        /// Fotos candidatas guardadas por triângulo.
        var candidates = 4
        /// Peso de trocar de foto em relação aos vizinhos (maior = ilhas maiores, menos emendas).
        var smoothness: Float = 0.3
        var smoothingIterations = 8
        /// Folga em volta de cada ilha no atlas (pixels), contra vazamento de cor nas bordas.
        var padding = 3
        /// Prefere fotos nítidas: uma foto menos nítida que as vizinhas na sequência (tremida, ou com a
        /// cabeça se mexendo) perde nota, e o triângulo fica com a vizinha que vê quase o mesmo.
        var preferSharpPhotos = true
        /// Ajuste de cor por vértice que esconde as emendas entre ilhas (veja o passo 5).
        var seamLeveling = true
        /// Peso da suavidade do ajuste dentro de cada ilha em relação às emendas.
        var seamSmoothness: Float = 1
    }

    typealias CameraLoader = (Int) -> TextureCamera?
    typealias ImageLoader = (Int) -> RGBAImage?

    struct Result {
        var mesh: ScanMesh
        var atlas: RGBAImage
        /// Fração dos triângulos que receberam cor de alguma foto.
        var coverage: Double
        var usedPhotos: Int
    }

    // MARK: - Etapa principal

    /// Texturiza `mesh` (no referencial do mundo das poses). `poses[i]` leva a câmera da foto `i`
    /// para o mundo (`nil` = foto não usada). Devolve `nil` se nenhuma foto enxerga a malha.
    static func texture(mesh input: ScanMesh, poses: [simd_float4x4?], settings: Settings = Settings(),
                        camera loadCamera: CameraLoader, image loadImage: ImageLoader,
                        progress: (Double, String) -> Void = { _, _ in }) throws -> Result? {
        var mesh = input
        guard !mesh.triangles.isEmpty else { return nil }
        if !mesh.hasNormals { mesh.computeNormals() }
        let triangles = mesh.triangles
        let tCount = triangles.count
        let K = max(1, settings.candidates)
        let cosLimit = cos(settings.maxViewAngleDegrees * .pi / 180)

        // Normais das faces (no mundo)
        var faceNormals = [SIMD3<Float>](repeating: .zero, count: tCount)
        for (t, tri) in triangles.enumerated() {
            let a = mesh.positions[Int(tri.x)], b = mesh.positions[Int(tri.y)], c = mesh.positions[Int(tri.z)]
            let n = simd_cross(b - a, c - a)
            let len = simd_length(n)
            faceNormals[t] = len > 1e-20 ? n / len : .zero
        }

        // 1. Notas por foto (só as K melhores de cada triângulo)
        var candView = [Int32](repeating: -1, count: tCount * K)
        var candScore = [Float](repeating: 0, count: tCount * K)
        var relaxed = [(view: Int32, score: Float)](repeating: (-1, 0), count: tCount)
        var cameras: [Int: ViewInfo] = [:]
        var sharpness: [Int: Float] = [:]
        let views = poses.indices.filter { poses[$0] != nil }
        for (n, v) in views.enumerated() {
            try Task.checkCancellation()
            progress(0.45 * Double(n + 1) / Double(views.count), "Escolhendo fotos para a textura (\(n + 1) de \(views.count))")
            guard let cam = loadCamera(v), let pose = poses[v] else { continue }
            cameras[v] = info(cam)
            sharpness[v] = scoreView(v, camera: cam, worldToCamera: pose.rigidInverse, mesh: mesh, faceNormals: faceNormals,
                                     cosLimit: cosLimit, K: K, candView: &candView, candScore: &candScore, relaxed: &relaxed)
        }
        if settings.preferSharpPhotos {
            applySharpness(sharpnessWeights(sharpness), K: K, candView: &candView, candScore: &candScore)
        }

        // 2. Uma foto por triângulo, preferindo a dos vizinhos
        progress(0.5, "Montando a textura")
        let adjacency = triangleAdjacency(triangles)
        var label = [Int32](repeating: -1, count: tCount)
        for t in 0..<tCount where candView[t * K] >= 0 { label[t] = candView[t * K] }
        for _ in 0..<settings.smoothingIterations {
            var changed = 0
            for t in 0..<tCount {
                let best = candScore[t * K]
                guard best > 0 else { continue }
                var bestCost = Float.infinity, bestView = label[t]
                for k in 0..<K {
                    let view = candView[t * K + k]
                    guard view >= 0 else { break }
                    var cost = 1 - candScore[t * K + k] / best
                    for j in 0..<3 {
                        let nb = adjacency[t * 3 + j]
                        if nb >= 0, label[Int(nb)] >= 0, label[Int(nb)] != view { cost += settings.smoothness }
                    }
                    if cost < bestCost { bestCost = cost; bestView = view }
                }
                if bestView != label[t] { label[t] = bestView; changed += 1 }
            }
            if changed == 0 { break }
        }
        // Sem foto boa: usa a melhor foto "de reserva" (de raspão ou com um vértice escondido)
        for t in 0..<tCount where label[t] < 0 && relaxed[t].view >= 0 { label[t] = relaxed[t].view }
        let covered = label.reduce(0) { $0 + ($1 >= 0 ? 1 : 0) }
        guard covered > 0 else { return nil }

        // 3. Ilhas: triângulos vizinhos com a mesma foto
        var chartOf = [Int32](repeating: -1, count: tCount)
        var charts: [Chart] = []
        for seed in 0..<tCount where label[seed] >= 0 && chartOf[seed] < 0 {
            let id = Int32(charts.count)
            var chart = Chart(view: Int(label[seed]))
            var stack = [seed]
            chartOf[seed] = id
            while let t = stack.popLast() {
                chart.triangles.append(t)
                for j in 0..<3 {
                    let nb = Int(adjacency[t * 3 + j])
                    if nb >= 0, chartOf[nb] < 0, label[nb] == label[seed] {
                        chartOf[nb] = id
                        stack.append(nb)
                    }
                }
            }
            charts.append(chart)
        }

        // Coordenadas de cada vértice da ilha na foto em resolução cheia
        for c in charts.indices {
            let v = charts[c].view
            guard let cam = cameras[v], let pose = poses[v] else { continue }
            let toCamera = pose.rigidInverse
            var lo = SIMD2<Float>(repeating: .infinity), hi = SIMD2<Float>(repeating: -.infinity)
            for t in charts[c].triangles {
                for vi in [triangles[t].x, triangles[t].y, triangles[t].z] where charts[c].pixel[vi] == nil {
                    let p = toCamera.transformPoint(mesh.positions[Int(vi)])
                    let uv = cam.intrinsics.project(p)
                    // Contínuo: centro do pixel em +0,5
                    let q = (uv + 0.5) * cam.scale
                    charts[c].pixel[vi] = q
                    lo = simd_min(lo, q)
                    hi = simd_max(hi, q)
                }
            }
            let pad = Float(settings.padding)
            charts[c].origin = simd_max(lo - pad, .zero)
            charts[c].size = simd_min(hi + pad, cam.imageSize) - charts[c].origin
        }

        // 4. Brilho igualado entre fotos
        let gains = exposureGains(charts: charts, chartOf: chartOf, triangles: triangles, mesh: mesh,
                                  poses: poses, cameras: cameras)

        // 5. Ajuste de cor por vértice de cada ilha que esconde as emendas
        let offsets: [[UInt32: SIMD3<Float>]]? = settings.seamLeveling
            ? seamOffsets(charts: charts, chartOf: chartOf, triangles: triangles, mesh: mesh, poses: poses,
                          cameras: cameras, gains: gains, smoothness: settings.seamSmoothness)
            : nil

        // Atlas
        progress(0.6, "Montando a textura")
        let hasFallback = covered < tCount
        guard let layout = pack(charts.map(\.size), fallback: hasFallback, maxSide: settings.maxAtlasSide) else { return nil }
        var atlas = RGBAImage(width: layout.side, height: layout.height)
        let byView = Dictionary(grouping: charts.indices, by: { charts[$0].view })
        for (n, (view, list)) in byView.sorted(by: { $0.key < $1.key }).enumerated() {
            try Task.checkCancellation()
            progress(0.6 + 0.35 * Double(n + 1) / Double(byView.count), "Copiando fotos para a textura (\(n + 1) de \(byView.count))")
            guard let photo = loadImage(view) else { continue }
            let gain = gains[view] ?? SIMD3(repeating: 1)
            let lens = cameras[view]?.lens
            for c in list {
                blit(photo, chart: charts[c], at: layout.origins[c], scale: layout.scale, gain: gain, lens: lens,
                     offsets: offsets?[c], triangles: triangles, padding: settings.padding, into: &atlas)
            }
        }

        // Ilha de reserva (triângulos que nenhuma foto enxerga): cor média da malha
        var fallbackUV = SIMD2<Float>(0, 0)
        if let f = layout.fallback {
            let mean = mesh.hasColors ? mesh.colors.reduce(.zero, +) / Float(mesh.colors.count) : SIMD3<Float>(repeating: 0.6)
            for y in Int(f.y)..<Int(f.y) + 4 {
                for x in Int(f.x)..<Int(f.x) + 4 {
                    let o = (y * atlas.width + x) * 4
                    atlas.pixels[o] = UInt8(min(255, mean.x * 255))
                    atlas.pixels[o + 1] = UInt8(min(255, mean.y * 255))
                    atlas.pixels[o + 2] = UInt8(min(255, mean.z * 255))
                    atlas.pixels[o + 3] = 255
                }
            }
            fallbackUV = SIMD2((f.x + 2) / Float(atlas.width), 1 - (f.y + 2) / Float(atlas.height))
        }

        // Malha nova: um vértice por (vértice original, ilha); UV com origem embaixo à esquerda
        var out = ScanMesh(name: mesh.name)
        out.positions.reserveCapacity(mesh.positions.count * 5 / 4)
        var remap: [[UInt32: UInt32]] = Array(repeating: [:], count: charts.count)
        var fallbackMap: [UInt32: UInt32] = [:]
        let W = Float(atlas.width), H = Float(atlas.height)
        func add(_ vi: UInt32, uv: SIMD2<Float>) -> UInt32 {
            out.positions.append(mesh.positions[Int(vi)])
            out.normals.append(mesh.normals[Int(vi)])
            out.uvs.append(uv)
            return UInt32(out.positions.count - 1)
        }
        for t in 0..<tCount {
            let tri = triangles[t]
            var idx = SIMD3<UInt32>()
            for j in 0..<3 {
                let vi = tri[j]
                let c = Int(chartOf[t])
                if c >= 0 {
                    if let e = remap[c][vi] { idx[j] = e; continue }
                    let q = charts[c].pixel[vi]!
                    let a = layout.origins[c] + (q - charts[c].origin) * layout.scale
                    let e = add(vi, uv: SIMD2(a.x / W, 1 - a.y / H))
                    remap[c][vi] = e
                    idx[j] = e
                } else {
                    if let e = fallbackMap[vi] { idx[j] = e; continue }
                    let e = add(vi, uv: fallbackUV)
                    fallbackMap[vi] = e
                    idx[j] = e
                }
            }
            out.triangles.append(idx)
        }
        // Cor por vértice tirada da textura (para formatos sem textura, como PLY e 3MF)
        out.colors = out.uvs.map { atlas.sample($0.x * W - 0.5, (1 - $0.y) * H - 0.5) }
        progress(1, "Textura pronta")
        return Result(mesh: out, atlas: atlas, coverage: Double(covered) / Double(tCount),
                      usedPhotos: byView.count)
    }

    // MARK: - Visibilidade e notas

    fileprivate struct Chart {
        var view: Int
        var triangles: [Int] = []
        /// Posição de cada vértice na foto em resolução cheia (coordenadas contínuas).
        var pixel: [UInt32: SIMD2<Float>] = [:]
        var origin = SIMD2<Float>.zero
        var size = SIMD2<Float>.zero
        init(view: Int) { self.view = view }
    }

    /// Dados guardados de cada foto: escala até a resolução cheia e a cor reduzida à metade
    /// (só serve para comparar o brilho entre fotos).
    fileprivate struct ViewInfo {
        var intrinsics: PinholeIntrinsics
        var scale: SIMD2<Float>
        var imageSize: SIMD2<Float>
        var low: [SIMD3<UInt8>]
        var lowW: Int
        var lowH: Int
        var lowK: PinholeIntrinsics
        /// Distorção da lente em pixels da foto em resolução cheia.
        var lens: LensDistortion?
    }

    private static func info(_ cam: TextureCamera) -> ViewInfo {
        let scale = SIMD2(Float(cam.imageWidth) / Float(cam.width), Float(cam.imageHeight) / Float(cam.height))
        let size = SIMD2(Float(cam.imageWidth), Float(cam.imageHeight))
        // Índices com centro nos inteiros: x_cheia = (x + 0,5) · escala − 0,5
        let lens = cam.lens.map {
            LensDistortion(table: $0.table, center: ($0.center + 0.5) * scale - 0.5,
                           maxRadius: $0.maxRadius * (scale.x + scale.y) / 2)
        }
        guard cam.rgb.count == cam.width * cam.height, cam.width >= 64, cam.height >= 64 else {
            return ViewInfo(intrinsics: cam.intrinsics, scale: scale, imageSize: size, low: cam.rgb,
                            lowW: cam.width, lowH: cam.height, lowK: cam.intrinsics, lens: lens)
        }
        let w = cam.width / 2, h = cam.height / 2
        var rgb = [SIMD3<UInt8>](repeating: .zero, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var s = SIMD3<UInt16>.zero
                for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                    s &+= SIMD3<UInt16>(truncatingIfNeeded: cam.rgb[(y * 2 + dy) * cam.width + x * 2 + dx])
                }
                rgb[y * w + x] = SIMD3<UInt8>(truncatingIfNeeded: s / 4)
            }
        }
        var k = cam.intrinsics
        k.fx /= 2; k.fy /= 2
        k.cx = (k.cx + 0.5) / 2 - 0.5
        k.cy = (k.cy + 0.5) / 2 - 0.5
        return ViewInfo(intrinsics: cam.intrinsics, scale: scale, imageSize: size, low: rgb, lowW: w, lowH: h, lowK: k,
                        lens: lens)
    }

    /// Z-buffer da malha vista pela câmera e notas dos triângulos visíveis.
    /// - Returns: a nitidez da foto na área do objeto (veja `sharpness`), se houver cor.
    @discardableResult
    private static func scoreView(_ view: Int, camera cam: TextureCamera, worldToCamera: simd_float4x4,
                                  mesh: ScanMesh, faceNormals: [SIMD3<Float>], cosLimit: Float, K: Int,
                                  candView: inout [Int32], candScore: inout [Float],
                                  relaxed: inout [(view: Int32, score: Float)]) -> Float? {
        let w = cam.width, h = cam.height, k = cam.intrinsics
        let rot = worldToCamera.upperLeft3x3
        let pc = mesh.positions.map { worldToCamera.transformPoint($0) }
        let screen = pc.map { $0.z > 0.01 ? k.project($0) : SIMD2<Float>(-1e9, -1e9) }

        // Z-buffer guardando 1/z (interpolação linear na tela é correta para 1/z)
        var zbuf = [Float](repeating: 0, count: w * h)
        for tri in mesh.triangles {
            let ia = Int(tri.x), ib = Int(tri.y), ic = Int(tri.z)
            guard pc[ia].z > 0.01, pc[ib].z > 0.01, pc[ic].z > 0.01 else { continue }
            let a = screen[ia], b = screen[ib], c = screen[ic]
            let area = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
            guard abs(area) > 1e-9 else { continue }
            let x0 = max(0, Int(floor(min(a.x, b.x, c.x)))), x1 = min(w - 1, Int(ceil(max(a.x, b.x, c.x))))
            let y0 = max(0, Int(floor(min(a.y, b.y, c.y)))), y1 = min(h - 1, Int(ceil(max(a.y, b.y, c.y))))
            guard x0 <= x1, y0 <= y1 else { continue }
            let za = 1 / pc[ia].z, zb = 1 / pc[ib].z, zc = 1 / pc[ic].z
            for y in y0...y1 {
                let py = Float(y)
                for x in x0...x1 {
                    let px = Float(x)
                    let w0 = ((b.x - px) * (c.y - py) - (b.y - py) * (c.x - px)) / area
                    let w1 = ((c.x - px) * (a.y - py) - (c.y - py) * (a.x - px)) / area
                    let w2 = 1 - w0 - w1
                    guard w0 >= -1e-4, w1 >= -1e-4, w2 >= -1e-4 else { continue }
                    let iz = w0 * za + w1 * zb + w2 * zc
                    let o = y * w + x
                    if iz > zbuf[o] { zbuf[o] = iz }
                }
            }
        }

        // Vértice visível: não está atrás da superfície mais próxima naquele pixel (e na vizinhança)
        var visible = [Bool](repeating: false, count: pc.count)
        // Vértice perto da silhueta ou de um salto de profundidade: ali o pixel da foto mistura o
        // objeto com o que está atrás dele
        var nearEdge = [Bool](repeating: false, count: pc.count)
        for i in pc.indices where pc[i].z > 0.01 {
            let s = screen[i]
            let x = Int(s.x.rounded()), y = Int(s.y.rounded())
            guard x >= 1, y >= 1, x < w - 1, y < h - 1 else { continue }
            // Pixel do próprio vértice; tolerância que cresce com a distância (superfícies de raspão
            // mudam vários milímetros de profundidade de um pixel para o outro)
            let front = zbuf[y * w + x]
            guard front > 0 else { continue }
            let depth = 1 / front
            visible[i] = pc[i].z <= depth * 1.015 + 0.003
            var edge = false
            for dy in -1...1 {
                for dx in -1...1 {
                    let z = zbuf[(y + dy) * w + x + dx]
                    if z <= 0 || abs(1 / z - depth) > 0.01 { edge = true }
                }
            }
            nearEdge[i] = edge
        }

        for (t, tri) in mesh.triangles.enumerated() {
            let ia = Int(tri.x), ib = Int(tri.y), ic = Int(tri.z)
            let seen = (visible[ia] ? 1 : 0) + (visible[ib] ? 1 : 0) + (visible[ic] ? 1 : 0)
            guard seen >= 2 else { continue }
            let center = (pc[ia] + pc[ib] + pc[ic]) / 3
            let n = rot * faceNormals[t]
            let facing = -simd_dot(n, simd_normalize(center))
            guard facing > 0.05 else { continue }
            let a = screen[ia], b = screen[ib], c = screen[ic]
            // Todos os vértices dentro da imagem (a ilha recorta a foto)
            guard [a, b, c].allSatisfy({ $0.x >= 0 && $0.y >= 0 && $0.x <= Float(w - 1) && $0.y <= Float(h - 1) }) else { continue }
            let area = abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) / 2
            // Reserva para triângulos que nenhuma foto vê bem: de raspão ou com um vértice escondido
            let edgePenalty: Float = nearEdge[ia] || nearEdge[ib] || nearEdge[ic] ? 0.15 : 1
            let relaxedScore = area * facing * edgePenalty
            if relaxedScore > relaxed[t].score { relaxed[t] = (Int32(view), relaxedScore) }
            guard seen == 3, facing > cosLimit else { continue }
            let score = area * facing * edgePenalty
            guard score > 0 else { continue }
            // Insere entre as K melhores (ordenadas)
            let base = t * K
            guard score > candScore[base + K - 1] || candView[base + K - 1] < 0 else { continue }
            var j = K - 1
            while j > 0, candView[base + j - 1] < 0 || candScore[base + j - 1] < score {
                candScore[base + j] = candScore[base + j - 1]
                candView[base + j] = candView[base + j - 1]
                j -= 1
            }
            candScore[base + j] = score
            candView[base + j] = Int32(view)
        }
        return sharpness(cam, coverage: zbuf)
    }

    // MARK: - Nitidez

    /// Nitidez da foto reduzida na área coberta pelo objeto: média do quadrado do laplaciano da
    /// luminância, só em pixels cujos vizinhos também são do objeto (a silhueta contra o fundo teria
    /// contraste alto em qualquer foto). Borrão de movimento derruba esse valor.
    static func sharpness(_ cam: TextureCamera, coverage: [Float]) -> Float? {
        let w = cam.width, h = cam.height
        guard cam.rgb.count == w * h, coverage.count == w * h, w > 4, h > 4 else { return nil }
        func luma(_ i: Int) -> Float {
            let c = cam.rgb[i]
            return 0.299 * Float(c.x) + 0.587 * Float(c.y) + 0.114 * Float(c.z)
        }
        var sum: Double = 0
        var count = 0
        for y in 2..<(h - 2) {
            for x in 2..<(w - 2) {
                let i = y * w + x
                guard coverage[i] > 0, coverage[i - 2] > 0, coverage[i + 2] > 0,
                      coverage[i - 2 * w] > 0, coverage[i + 2 * w] > 0 else { continue }
                let lap = 4 * luma(i) - luma(i - 1) - luma(i + 1) - luma(i - w) - luma(i + w)
                sum += Double(lap * lap)
                count += 1
            }
        }
        return count >= 200 ? Float(sum / Double(count)) : nil
    }

    /// Peso de cada foto pela nitidez relativa às vizinhas na sequência de captura, que veem quase a
    /// mesma coisa. A referência é o 75º percentil das 9 fotos em volta (robusto mesmo com metade
    /// delas tremidas). Até 20% abaixo dela não muda nada (o conteúdo varia um pouco com o ângulo);
    /// abaixo disso o peso cai com o quadrado (mínimo 0,15).
    static func sharpnessWeights(_ sharpness: [Int: Float]) -> [Int: Float] {
        let order = sharpness.keys.sorted()
        var weights: [Int: Float] = [:]
        for (n, v) in order.enumerated() {
            let lo = max(0, n - 4), hi = min(order.count - 1, n + 4)
            let local = order[lo...hi].compactMap { sharpness[$0] }.sorted()
            guard local.count >= 3, let s = sharpness[v] else { continue }
            let reference = local[local.count * 3 / 4]
            guard reference > 0 else { continue }
            let ratio = s / reference / 0.8
            weights[v] = ratio >= 1 ? 1 : max(0.15, ratio * ratio)
        }
        return weights
    }

    /// Aplica os pesos de nitidez às notas candidatas e reordena as K de cada triângulo.
    private static func applySharpness(_ weights: [Int: Float], K: Int,
                                       candView: inout [Int32], candScore: inout [Float]) {
        guard weights.values.contains(where: { $0 < 1 }) else { return }
        for base in Swift.stride(from: 0, to: candView.count, by: K) {
            var items: [(view: Int32, score: Float)] = []
            for k in 0..<K where candView[base + k] >= 0 {
                let v = candView[base + k]
                items.append((v, candScore[base + k] * (weights[Int(v)] ?? 1)))
            }
            guard items.count > 1 else { continue }
            items.sort { $0.score > $1.score }
            for (k, item) in items.enumerated() {
                candView[base + k] = item.view
                candScore[base + k] = item.score
            }
        }
    }

    /// Vizinho de cada aresta de cada triângulo (-1 = borda).
    private static func triangleAdjacency(_ triangles: [SIMD3<UInt32>]) -> [Int32] {
        var adjacency = [Int32](repeating: -1, count: triangles.count * 3)
        var open: [UInt64: Int32] = [:]
        open.reserveCapacity(triangles.count * 2)
        for (t, tri) in triangles.enumerated() {
            for j in 0..<3 {
                let a = tri[j], b = tri[(j + 1) % 3]
                let key = UInt64(min(a, b)) << 32 | UInt64(max(a, b))
                let slot = Int32(t * 3 + j)
                if let other = open.removeValue(forKey: key) {
                    adjacency[Int(slot)] = other / 3
                    adjacency[Int(other)] = Int32(t)
                } else {
                    open[key] = slot
                }
            }
        }
        return adjacency
    }

    // MARK: - Brilho

    /// Ganho RGB por foto que deixa iguais as cores de um mesmo vértice visto por fotos diferentes
    /// (nas emendas entre ilhas). Mínimos quadrados com uma leve atração para 1.
    private static func exposureGains(charts: [Chart], chartOf: [Int32], triangles: [SIMD3<UInt32>],
                                      mesh: ScanMesh, poses: [simd_float4x4?],
                                      cameras: [Int: ViewInfo]) -> [Int: SIMD3<Float>] {
        // Fotos de cada vértice (pelas ilhas que o usam)
        var viewsOfVertex: [UInt32: Set<Int>] = [:]
        for (t, tri) in triangles.enumerated() where chartOf[t] >= 0 {
            let v = charts[Int(chartOf[t])].view
            for j in 0..<3 { viewsOfVertex[tri[j], default: []].insert(v) }
        }
        func color(_ vi: UInt32, in view: Int) -> SIMD3<Float>? {
            guard let cam = cameras[view], !cam.low.isEmpty, let pose = poses[view] else { return nil }
            let p = pose.rigidInverse.transformPoint(mesh.positions[Int(vi)])
            guard p.z > 0.01 else { return nil }
            let q = cam.lowK.project(p)
            let x = Int(q.x.rounded()), y = Int(q.y.rounded())
            guard x >= 0, y >= 0, x < cam.lowW, y < cam.lowH else { return nil }
            let c = cam.low[y * cam.lowW + x]
            return SIMD3(Float(c.x), Float(c.y), Float(c.z)) / 255
        }
        var pairs: [(a: Int, b: Int, ca: SIMD3<Float>, cb: SIMD3<Float>)] = []
        for (vi, views) in viewsOfVertex where views.count > 1 {
            let list = views.sorted()
            for i in 0..<list.count {
                for j in (i + 1)..<list.count {
                    guard let ca = color(vi, in: list[i]), let cb = color(vi, in: list[j]) else { continue }
                    // Pixels estourados ou escuros demais não dizem nada sobre a exposição
                    guard simd_reduce_min(ca) > 0.03, simd_reduce_max(ca) < 0.97,
                          simd_reduce_min(cb) > 0.03, simd_reduce_max(cb) < 0.97 else { continue }
                    pairs.append((list[i], list[j], ca, cb))
                }
            }
        }
        let used = Set(charts.map(\.view))
        var gains = Dictionary(uniqueKeysWithValues: used.map { ($0, SIMD3<Float>(repeating: 1)) })
        guard pairs.count >= 10 else { return gains }
        // Atração para 1 proporcional à quantidade de pares de cada foto
        let prior: Float = 0.05
        for _ in 0..<60 {
            var num: [Int: SIMD3<Float>] = [:], den: [Int: SIMD3<Float>] = [:]
            for p in pairs {
                num[p.a, default: .zero] += p.ca * p.cb * gains[p.b]!
                den[p.a, default: .zero] += p.ca * p.ca
                num[p.b, default: .zero] += p.cb * p.ca * gains[p.a]!
                den[p.b, default: .zero] += p.cb * p.cb
            }
            for v in used {
                guard let n = num[v], let d = den[v] else { continue }
                let weight = prior * simd_reduce_max(d)
                let g = (n + weight) / (d + weight)
                gains[v] = simd_clamp(g, SIMD3(repeating: 0.6), SIMD3(repeating: 1.6))
            }
        }
        // Normaliza: ganho médio 1 (não muda o brilho geral do modelo)
        let mean = gains.values.reduce(.zero, +) / Float(gains.count)
        for v in used { gains[v]! /= mean }
        return gains
    }

    // MARK: - Atlas

    private struct Layout {
        var side: Int
        var height: Int
        var scale: Float
        var origins: [SIMD2<Float>]
        var fallback: SIMD2<Float>?
    }

    /// Empacota os retângulos das ilhas em prateleiras. Se não couberem no lado máximo, reduz a escala.
    private static func pack(_ sizes: [SIMD2<Float>], fallback: Bool, maxSide: Int) -> Layout? {
        let area = sizes.reduce(Float(0)) { $0 + ($1.x + 2) * ($1.y + 2) } + (fallback ? 36 : 0)
        guard area > 0 else { return nil }
        var scale: Float = 1
        let order = sizes.indices.sorted { sizes[$0].y > sizes[$1].y }
        for _ in 0..<40 {
            var side = min(maxSide, max(256, Int((area * scale * scale * 1.25).squareRoot()).roundedUp(to: 64)))
            while true {
                if let layout = shelf(order: order, sizes: sizes, scale: scale, side: side, fallback: fallback) {
                    return layout
                }
                if side >= maxSide { break }
                side = min(maxSide, Int(Float(side) * 1.12).roundedUp(to: 64))
            }
            scale *= 0.9
        }
        return nil
    }

    private static func shelf(order: [Int], sizes: [SIMD2<Float>], scale: Float, side: Int,
                              fallback: Bool) -> Layout? {
        var origins = [SIMD2<Float>](repeating: .zero, count: sizes.count)
        var x = 0, y = 0, rowHeight = 0
        func place(_ w: Int, _ h: Int) -> SIMD2<Float>? {
            guard w <= side else { return nil }
            if x + w > side { y += rowHeight + 1; x = 0; rowHeight = 0 }
            guard y + h <= side else { return nil }
            let o = SIMD2(Float(x), Float(y))
            x += w + 1
            rowHeight = max(rowHeight, h)
            return o
        }
        for i in order {
            let w = Int(ceil(sizes[i].x * scale)) + 1, h = Int(ceil(sizes[i].y * scale)) + 1
            guard let o = place(w, h) else { return nil }
            origins[i] = o
        }
        var fallbackOrigin: SIMD2<Float>?
        if fallback {
            guard let o = place(4, 4) else { return nil }
            fallbackOrigin = o
        }
        let height = (y + rowHeight + 1).roundedUp(to: 4)
        return Layout(side: side, height: min(side, height), scale: scale, origins: origins, fallback: fallbackOrigin)
    }

    /// Copia o recorte da foto de uma ilha para o atlas (amostragem bilinear, com o ganho de brilho).
    /// As coordenadas da ilha são da projeção pinhole ideal; com `lens`, cada pixel é buscado no ponto
    /// correspondente da foto real, que tem a distorção da lente.
    private static func blit(_ photo: RGBAImage, chart: Chart, at origin: SIMD2<Float>, scale: Float,
                             gain: SIMD3<Float>, lens: LensDistortion?, offsets: [UInt32: SIMD3<Float>]?,
                             triangles: [SIMD3<UInt32>], padding: Int, into atlas: inout RGBAImage) {
        let w = Int(ceil(chart.size.x * scale)) + 1, h = Int(ceil(chart.size.y * scale)) + 1
        let ox = Int(origin.x), oy = Int(origin.y)
        let offsetImage = offsets.map { offsetMap(chart: chart, offsets: $0, triangles: triangles, scale: scale,
                                                  width: w, height: h, padding: padding) }
        for y in 0..<h where oy + y < atlas.height {
            for x in 0..<w where ox + x < atlas.width {
                // Centro do pixel do atlas → coordenada contínua na foto → índice com centro nos inteiros
                var s = chart.origin + (SIMD2(Float(x), Float(y)) + 0.5) / scale - 0.5
                if let lens { s = lens.distort(s) }
                var c = photo.sample(s.x, s.y) * gain
                if let offsetImage { c += offsetImage[y * w + x] }
                c = simd_clamp(c, .zero, SIMD3(repeating: 1)) * 255
                let o = ((oy + y) * atlas.width + ox + x) * 4
                atlas.pixels[o] = UInt8(c.x.rounded())
                atlas.pixels[o + 1] = UInt8(c.y.rounded())
                atlas.pixels[o + 2] = UInt8(c.z.rounded())
                atlas.pixels[o + 3] = 255
            }
        }
    }
}

// MARK: - Nivelamento das emendas

nonisolated extension PhotoTexturer {

    /// Ajuste aditivo de cor (RGB 0...1) de cada vértice em cada ilha. Minimiza
    /// Σ_emendas ((cor_a + g_a) − (cor_b + g_b))² + suavidade · Σ_arestas da ilha (g_i − g_j)² + ε Σ g²
    /// por gradientes conjugados (pré-condicionador de Jacobi), os três canais juntos.
    fileprivate static func seamOffsets(charts: [Chart], chartOf: [Int32], triangles: [SIMD3<UInt32>],
                                        mesh: ScanMesh, poses: [simd_float4x4?], cameras: [Int: ViewInfo],
                                        gains: [Int: SIMD3<Float>], smoothness: Float) -> [[UInt32: SIMD3<Float>]] {
        // Variável de cada (ilha, vértice)
        var varIndex: [[UInt32: Int]] = Array(repeating: [:], count: charts.count)
        var count = 0
        for c in charts.indices {
            for t in charts[c].triangles {
                for j in 0..<3 where varIndex[c][triangles[t][j]] == nil {
                    varIndex[c][triangles[t][j]] = count
                    count += 1
                }
            }
        }
        guard count > 0 else { return Array(repeating: [:], count: charts.count) }

        // Arestas dentro de cada ilha (suavidade)
        var edges: [(Int, Int)] = []
        for c in charts.indices {
            for t in charts[c].triangles {
                let tri = triangles[t]
                for j in 0..<3 {
                    let a = tri[j], b = tri[(j + 1) % 3]
                    if a < b { edges.append((varIndex[c][a]!, varIndex[c][b]!)) }
                    else { edges.append((varIndex[c][b]!, varIndex[c][a]!)) }
                }
            }
        }
        // Emendas: o mesmo vértice em ilhas diferentes, com a diferença de cor medida nas fotos
        func color(_ vi: UInt32, view: Int) -> SIMD3<Float>? {
            guard let cam = cameras[view], !cam.low.isEmpty, let pose = poses[view] else { return nil }
            let p = pose.rigidInverse.transformPoint(mesh.positions[Int(vi)])
            guard p.z > 0.01 else { return nil }
            let q = cam.lowK.project(p)
            let x = Int(q.x.rounded()), y = Int(q.y.rounded())
            guard x >= 1, y >= 1, x < cam.lowW - 1, y < cam.lowH - 1 else { return nil }
            // Média 3×3: um pixel só é ruidoso demais
            var sum = SIMD3<Float>.zero
            for dy in -1...1 {
                for dx in -1...1 {
                    let c = cam.low[(y + dy) * cam.lowW + x + dx]
                    sum += SIMD3(Float(c.x), Float(c.y), Float(c.z))
                }
            }
            return sum / (9 * 255) * (gains[view] ?? SIMD3(repeating: 1))
        }
        var chartsOfVertex: [UInt32: [Int]] = [:]
        for c in charts.indices {
            for vi in varIndex[c].keys { chartsOfVertex[vi, default: []].append(c) }
        }
        var seams: [(a: Int, b: Int, d: SIMD3<Float>)] = []
        for (vi, list) in chartsOfVertex where list.count > 1 {
            let samples = list.map { color(vi, view: charts[$0].view) }
            for i in 0..<list.count {
                for j in (i + 1)..<list.count {
                    guard let ca = samples[i], let cb = samples[j] else { continue }
                    seams.append((varIndex[list[i]][vi]!, varIndex[list[j]][vi]!, ca - cb))
                }
            }
        }
        guard !seams.isEmpty else { return Array(repeating: [:], count: charts.count) }

        // Sistema A·g = b (A simétrica positiva definida)
        let epsilon: Float = 1e-3
        var diagonal = [Float](repeating: epsilon, count: count)
        for (a, b) in edges { diagonal[a] += smoothness; diagonal[b] += smoothness }
        var rhs = [SIMD3<Float>](repeating: .zero, count: count)
        for s in seams {
            diagonal[s.a] += 1
            diagonal[s.b] += 1
            rhs[s.a] -= s.d
            rhs[s.b] += s.d
        }
        func multiply(_ x: [SIMD3<Float>]) -> [SIMD3<Float>] {
            var y = [SIMD3<Float>](repeating: .zero, count: count)
            for i in 0..<count { y[i] = x[i] * diagonal[i] }
            for (a, b) in edges {
                y[a] -= smoothness * x[b]
                y[b] -= smoothness * x[a]
            }
            for s in seams {
                y[s.a] -= x[s.b]
                y[s.b] -= x[s.a]
            }
            return y
        }
        func dot(_ u: [SIMD3<Float>], _ v: [SIMD3<Float>]) -> SIMD3<Float> {
            var acc = SIMD3<Double>.zero
            for i in 0..<u.count { acc += SIMD3<Double>(u[i] * v[i]) }
            return SIMD3<Float>(acc)
        }
        var g = [SIMD3<Float>](repeating: .zero, count: count)
        var r = rhs
        var z = (0..<count).map { r[$0] / diagonal[$0] }
        var p = z
        var rz = dot(r, z)
        let tolerance = dot(rhs, rhs) * 1e-8
        for _ in 0..<600 {
            let ap = multiply(p)
            let pap = dot(p, ap)
            let alpha = SIMD3<Float>(pap.x > 0 ? rz.x / pap.x : 0, pap.y > 0 ? rz.y / pap.y : 0, pap.z > 0 ? rz.z / pap.z : 0)
            for i in 0..<count {
                g[i] += alpha * p[i]
                r[i] -= alpha * ap[i]
            }
            let rr = dot(r, r)
            if rr.x <= tolerance.x && rr.y <= tolerance.y && rr.z <= tolerance.z { break }
            for i in 0..<count { z[i] = r[i] / diagonal[i] }
            let rzNew = dot(r, z)
            let beta = SIMD3<Float>(rz.x > 0 ? rzNew.x / rz.x : 0, rz.y > 0 ? rzNew.y / rz.y : 0, rz.z > 0 ? rzNew.z / rz.z : 0)
            rz = rzNew
            for i in 0..<count { p[i] = z[i] + beta * p[i] }
        }
        return varIndex.map { map in
            map.mapValues { simd_clamp(g[$0], SIMD3(repeating: -0.25), SIMD3(repeating: 0.25)) }
        }
    }

    /// Ajuste de cor em cada pixel do recorte da ilha no atlas: interpolação baricêntrica dos ajustes
    /// dos vértices; a folga em volta copia o pixel coberto mais próximo.
    fileprivate static func offsetMap(chart: Chart, offsets: [UInt32: SIMD3<Float>], triangles: [SIMD3<UInt32>],
                                      scale: Float, width w: Int, height h: Int, padding: Int) -> [SIMD3<Float>] {
        var out = [SIMD3<Float>](repeating: .zero, count: w * h)
        var filled = [Bool](repeating: false, count: w * h)
        for t in chart.triangles {
            let tri = triangles[t]
            guard let qa = chart.pixel[tri.x], let qb = chart.pixel[tri.y], let qc = chart.pixel[tri.z] else { continue }
            // Mesma conta do `blit` e das UVs: atlas contínuo = (foto contínua − origem) · escala; pixel
            // do atlas com centro nos inteiros = contínuo − 0,5
            let a = (qa - chart.origin) * scale - 0.5
            let b = (qb - chart.origin) * scale - 0.5
            let c = (qc - chart.origin) * scale - 0.5
            let ga = offsets[tri.x] ?? .zero, gb = offsets[tri.y] ?? .zero, gc = offsets[tri.z] ?? .zero
            let area = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
            guard abs(area) > 1e-9 else { continue }
            let x0 = max(0, Int(floor(min(a.x, b.x, c.x)))), x1 = min(w - 1, Int(ceil(max(a.x, b.x, c.x))))
            let y0 = max(0, Int(floor(min(a.y, b.y, c.y)))), y1 = min(h - 1, Int(ceil(max(a.y, b.y, c.y))))
            guard x0 <= x1, y0 <= y1 else { continue }
            for y in y0...y1 {
                let py = Float(y)
                for x in x0...x1 {
                    let px = Float(x)
                    let w0 = ((b.x - px) * (c.y - py) - (b.y - py) * (c.x - px)) / area
                    let w1 = ((c.x - px) * (a.y - py) - (c.y - py) * (a.x - px)) / area
                    let w2 = 1 - w0 - w1
                    guard w0 >= -0.05, w1 >= -0.05, w2 >= -0.05 else { continue }
                    let o = y * w + x
                    out[o] = ga * w0 + gb * w1 + gc * w2
                    filled[o] = true
                }
            }
        }
        // Folga: espalha o ajuste para os pixels vizinhos ainda vazios
        for _ in 0..<(padding + 2) {
            var next = filled
            for y in 0..<h {
                for x in 0..<w where !filled[y * w + x] {
                    for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                        let xx = x + dx, yy = y + dy
                        guard xx >= 0, yy >= 0, xx < w, yy < h, filled[yy * w + xx] else { continue }
                        out[y * w + x] = out[yy * w + xx]
                        next[y * w + x] = true
                        break
                    }
                }
            }
            filled = next
        }
        return out
    }
}

// MARK: - Auxiliares

nonisolated private extension Int {
    func roundedUp(to m: Int) -> Int { (self + m - 1) / m * m }
}
