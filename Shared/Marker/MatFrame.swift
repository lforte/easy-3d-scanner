import Foundation
import CoreVideo
import simd

/// Dados de uma foto tirada com o tapete, gravados ao lado da imagem (`IMG_0001.mat.json`).
///
/// Convenções (as do ARKit):
/// - Referencial do tapete: origem no centro, plano do tapete em X–Z, Y para cima, em metros.
/// - Referencial da câmera: X para a direita da imagem nativa (paisagem), Y para cima, a câmera olha para −Z.
/// - A imagem é gravada na orientação nativa do sensor (sem rotação EXIF), então os intrínsecos valem direto.
nonisolated struct MatFrameInfo: Codable, Sendable {
    var imageWidth: Int
    var imageHeight: Int
    /// Matriz intrínseca 3×3 (colunas), em pixels da imagem gravada.
    var intrinsics: [Float]
    /// Pose da câmera no referencial do tapete (4×4, colunas).
    var cameraInMat: [Float]
    var mat: ScanMat

    init(imageWidth: Int, imageHeight: Int, intrinsics: simd_float3x3, cameraInMat: simd_float4x4, mat: ScanMat) {
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.intrinsics = intrinsics.flat
        self.cameraInMat = cameraInMat.flat
        self.mat = mat
    }

    var intrinsicsMatrix: simd_float3x3 { simd_float3x3(flat: intrinsics) }
    var cameraTransform: simd_float4x4 { simd_float4x4(flat: cameraInMat) }
    var cameraPosition: SIMD3<Float> { cameraTransform.columns.3.xyz }

    // MARK: Arquivo ao lado da foto

    static func sidecarURL(forImage url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("mat.json")
    }

    static func load(forImage url: URL) -> MatFrameInfo? {
        guard let data = try? Data(contentsOf: sidecarURL(forImage: url)) else { return nil }
        return try? JSONDecoder().decode(MatFrameInfo.self, from: data)
    }

    func save(forImage url: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.sidecarURL(forImage: url), options: .atomic)
    }

    /// Arquivos auxiliares (não-imagem) de uma pasta de captura, que também precisam ir para o Mac.
    static func sidecars(in folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.lastPathComponent.hasSuffix(".mat.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: Projeção

    /// Projeta um ponto do referencial do tapete em pixels da imagem. `nil` se estiver atrás da câmera.
    func project(_ pointInMat: SIMD3<Float>) -> SIMD2<Float>? {
        let p = cameraTransform.inverse * SIMD4<Float>(pointInMat, 1)
        let depth = -p.z
        guard depth > 0.01 else { return nil }
        let k = intrinsicsMatrix
        let u = k.columns.2.x + k.columns.0.x * p.x / depth
        let v = k.columns.2.y - k.columns.1.y * p.y / depth
        return SIMD2(u, v)
    }

    /// Contorno do tapete na imagem (polígono).
    func matOutline(segments: Int = 72) -> [SIMD2<Float>] {
        mat.outline(segments: segments).compactMap { project(SIMD3($0.x, 0, $0.y)) }
    }

    /// Silhueta do volume acima do tapete onde o objeto pode estar (cilindro), como polígono convexo.
    func objectVolumeOutline(heightFactor: Float = 1.6, segments: Int = 48) -> [SIMD2<Float>] {
        let r = Float(mat.objectRadius)
        let h = Float(mat.width) * heightFactor
        var pts: [SIMD2<Float>] = []
        for i in 0..<segments {
            let a = Float(i) / Float(segments) * 2 * .pi
            for y in [Float(0), h / 2, h] {
                if let p = project(SIMD3(r * cos(a), y, r * sin(a))) { pts.append(p) }
            }
        }
        return ConvexHull.of(pts)
    }

    /// Máscara (OneComponent8, 255 = usar) para a fotogrametria:
    /// tapete inteiro ∪ (volume acima do tapete ∩ máscara de objeto do Vision, se houver).
    /// O tapete entra na máscara de propósito: sua textura ajuda a alinhar as fotos e ele é removido
    /// depois, quando o modelo é alinhado ao tapete.
    func makeMask(visionMask: CVPixelBuffer?) -> CVPixelBuffer? {
        var out: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, imageWidth, imageHeight, kCVPixelFormatType_OneComponent8, nil, &out)
        guard let out else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let base = CVPixelBufferGetBaseAddress(out) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(out)
        memset(base, 0, rowBytes * imageHeight)
        let buffer = UnsafeMutableRawBufferPointer(start: base, count: rowBytes * imageHeight)

        // 1) volume acima do tapete, recortado pelo Vision
        PolygonFill.fill(objectVolumeOutline(), width: imageWidth, height: imageHeight, rowBytes: rowBytes, into: buffer)
        if let visionMask, CVPixelBufferGetWidth(visionMask) == imageWidth, CVPixelBufferGetHeight(visionMask) == imageHeight {
            CVPixelBufferLockBaseAddress(visionMask, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(visionMask, .readOnly) }
            if let vb = CVPixelBufferGetBaseAddress(visionMask) {
                let vRow = CVPixelBufferGetBytesPerRow(visionMask)
                for y in 0..<imageHeight {
                    let dst = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
                    let src = vb.advanced(by: y * vRow).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<imageWidth { dst[x] &= src[x] }
                }
            }
        }
        // 2) tapete inteiro
        PolygonFill.fill(matOutline(), width: imageWidth, height: imageHeight, rowBytes: rowBytes, into: buffer)
        return out
    }
}

// MARK: - Cobertura de ângulos

/// Divide a "cúpula" acima do tapete em faixas de altura × setores de ângulo e marca quais já têm foto.
nonisolated struct MatCoverage: Sendable {
    /// Faixas de elevação da câmera (graus acima do plano do tapete).
    ///
    /// A faixa "rente" é separada da "baixa" de propósito: quando eram uma só, uma foto a 28° marcava o
    /// ângulo como feito e o disparo automático nunca fotografava a lateral do objeto de frente.
    static let bands: [ClosedRange<Float>] = [5...18, 18...38, 38...60, 60...85]
    static let bandNames = ["rente", "baixa", "média", "alta"]
    /// Faixas que contam para a cobertura completa. A rente é um extra: nem todo lugar deixa abaixar tanto.
    static let requiredBands = 1..<4
    static let sectors = 24

    private(set) var filled: [[Bool]] = Array(repeating: Array(repeating: false, count: sectors), count: bands.count)

    struct Cell: Hashable, Sendable { var band: Int; var sector: Int }

    /// Ângulos da câmera em relação ao tapete.
    struct Angles: Sendable {
        var azimuth: Float   // graus, 0..<360
        var elevation: Float // graus acima do plano
        var distance: Float  // metros até o centro
    }

    static func angles(cameraInMat: simd_float4x4) -> Angles {
        let p = cameraInMat.columns.3.xyz
        let horizontal = (p.x * p.x + p.z * p.z).squareRoot()
        var az = atan2(p.z, p.x) * 180 / .pi
        if az < 0 { az += 360 }
        // abs(): se o ARKit inverter a normal do tapete, a elevação continua positiva
        let el = atan2(abs(p.y), horizontal) * 180 / .pi
        return Angles(azimuth: az, elevation: el, distance: simd_length(p))
    }

    static func cell(for a: Angles) -> Cell? {
        guard let band = bands.firstIndex(where: { $0.contains(a.elevation) }) else { return nil }
        let sector = min(sectors - 1, Int(a.azimuth / (360 / Float(sectors))))
        return Cell(band: band, sector: sector)
    }

    func isFilled(_ c: Cell) -> Bool { filled[c.band][c.sector] }
    mutating func mark(_ c: Cell) { filled[c.band][c.sector] = true }

    func filledCount(band: Int) -> Int { filled[band].filter { $0 }.count }
    /// Uma volta conta como completa com ~90% dos setores (permite pequenas falhas de rastreamento).
    func isBandComplete(_ band: Int) -> Bool { filledCount(band: band) >= Self.sectors - 2 }
    var completedBands: Int { Self.bands.indices.filter(isBandComplete).count }
    var isComplete: Bool { Self.requiredBands.allSatisfy(isBandComplete) }
    var totalFilled: Int { filled.joined().filter { $0 }.count }
}

// MARK: - Utilidades geométricas

nonisolated enum ConvexHull {
    /// Envoltória convexa (cadeia monotônica de Andrew).
    static func of(_ points: [SIMD2<Float>]) -> [SIMD2<Float>] {
        let pts = points.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        guard pts.count > 2 else { return pts }
        func cross(_ o: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [SIMD2<Float>] = [], upper: [SIMD2<Float>] = []
        for p in pts {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 { lower.removeLast() }
            lower.append(p)
        }
        for p in pts.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 { upper.removeLast() }
            upper.append(p)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }
}

nonisolated enum PolygonFill {
    /// Preenche (com 255) um polígono simples num buffer de 8 bits, por varredura de linhas (regra par-ímpar).
    static func fill(_ poly: [SIMD2<Float>], width: Int, height: Int, rowBytes: Int, into buffer: UnsafeMutableRawBufferPointer) {
        guard poly.count >= 3 else { return }
        let minY = max(0, Int(poly.map(\.y).min()!.rounded(.down)))
        let maxY = min(height - 1, Int(poly.map(\.y).max()!.rounded(.up)))
        guard minY <= maxY else { return }
        var xs: [Float] = []
        for y in minY...maxY {
            let fy = Float(y) + 0.5
            xs.removeAll(keepingCapacity: true)
            var j = poly.count - 1
            for i in 0..<poly.count {
                let a = poly[i], b = poly[j]
                if (a.y <= fy) != (b.y <= fy) {
                    xs.append(a.x + (fy - a.y) / (b.y - a.y) * (b.x - a.x))
                }
                j = i
            }
            xs.sort()
            var k = 0
            while k + 1 < xs.count {
                let x0 = max(0, Int(xs[k].rounded()))
                let x1 = min(width, Int(xs[k + 1].rounded()))
                if x0 < x1 {
                    let start = y * rowBytes + x0
                    buffer.baseAddress!.advanced(by: start).initializeMemory(as: UInt8.self, repeating: 255, count: x1 - x0)
                }
                k += 2
            }
        }
    }
}

// MARK: - Conversões simd ↔ [Float]

nonisolated extension simd_float4x4 {
    var flat: [Float] { [columns.0, columns.1, columns.2, columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] } }
    init(flat f: [Float]) {
        precondition(f.count == 16)
        self.init(SIMD4(f[0], f[1], f[2], f[3]), SIMD4(f[4], f[5], f[6], f[7]),
                  SIMD4(f[8], f[9], f[10], f[11]), SIMD4(f[12], f[13], f[14], f[15]))
    }
}

nonisolated extension simd_float3x3 {
    var flat: [Float] { [columns.0, columns.1, columns.2].flatMap { [$0.x, $0.y, $0.z] } }
    init(flat f: [Float]) {
        precondition(f.count == 9)
        self.init(SIMD3(f[0], f[1], f[2]), SIMD3(f[3], f[4], f[5]), SIMD3(f[6], f[7], f[8]))
    }
}

nonisolated extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}
