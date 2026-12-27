import Foundation
import CoreVideo

/// Objeto que o usuário escolheu tocando na tela, gravado ao lado de cada foto (`IMG_0001.selection.json`).
///
/// Coordenadas de 0 a 1 na imagem como o sensor a gravou (sem a rotação do EXIF), origem em cima à esquerda.
nonisolated struct ObjectSelection: Codable, Sendable, Equatable {
    /// Um ponto que está com certeza dentro do objeto.
    var x: Double
    var y: Double
    /// Caixa em volta do objeto: minX, minY, maxX, maxY.
    var box: [Double]

    static let suffix = ".selection.json"

    static func url(forImage url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("selection.json")
    }

    static func load(forImage url: URL) -> ObjectSelection? {
        guard let data = try? Data(contentsOf: Self.url(forImage: url)),
              let value = try? JSONDecoder().decode(ObjectSelection.self, from: data), value.box.count == 4 else { return nil }
        return value
    }

    func save(forImage url: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.url(forImage: url), options: .atomic)
    }

    /// A mesma seleção depois de aplicar a orientação EXIF (1 a 8) à imagem.
    func oriented(exif: Int) -> ObjectSelection {
        func turn(_ x: Double, _ y: Double) -> (Double, Double) {
            switch exif {
            case 2: return (1 - x, y)
            case 3: return (1 - x, 1 - y)
            case 4: return (x, 1 - y)
            case 5: return (y, x)
            case 6: return (1 - y, x)
            case 7: return (1 - y, 1 - x)
            case 8: return (y, 1 - x)
            default: return (x, y)
            }
        }
        let p = turn(x, y), a = turn(box[0], box[1]), b = turn(box[2], box[3])
        return ObjectSelection(x: p.0, y: p.1, box: [min(a.0, b.0), min(a.1, b.1), max(a.0, b.0), max(a.1, b.1)])
    }

    /// Interseção sobre união das duas caixas (0 a 1).
    func overlap(with other: ObjectSelection) -> Double {
        let w = min(box[2], other.box[2]) - max(box[0], other.box[0])
        let h = min(box[3], other.box[3]) - max(box[1], other.box[1])
        guard w > 0, h > 0 else { return 0 }
        func area(_ b: [Double]) -> Double { max(0, b[2] - b[0]) * max(0, b[3] - b[1]) }
        return w * h / max(1e-9, area(box) + area(other.box) - w * h)
    }
}

/// Mapa de objetos do Vision: 0 = fundo; 1, 2, 3… = cada objeto encontrado.
nonisolated struct InstanceMap: Sendable {
    let width: Int
    let height: Int
    let labels: [UInt8]

    init(width: Int, height: Int, labels: [UInt8]) {
        precondition(labels.count == width * height)
        self.width = width
        self.height = height
        self.labels = labels
    }

    init?(_ buffer: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
        var out = [UInt8](repeating: 0, count: w * h)
        out.withUnsafeMutableBytes { dst in
            for y in 0..<h { memcpy(dst.baseAddress! + y * w, base + y * row, w) }
        }
        self.init(width: w, height: h, labels: out)
    }

    /// Objeto sob um ponto (0 a 1). Aceita um toque um pouco fora do contorno.
    func label(atX x: Double, y: Double, tolerance: Double = 0.03) -> Int? {
        let cx = Int(x * Double(width)), cy = Int(y * Double(height))
        let reach = max(1, Int(tolerance * Double(max(width, height))))
        var best: (distance: Int, label: Int)?
        for j in max(0, cy - reach)..<max(0, min(height, cy + reach + 1)) {
            for i in max(0, cx - reach)..<max(0, min(width, cx + reach + 1)) {
                let l = Int(labels[j * width + i])
                let d = (i - cx) * (i - cx) + (j - cy) * (j - cy)
                if l > 0, d <= reach * reach, d < best?.distance ?? .max { best = (d, l) }
            }
        }
        return best?.label
    }

    /// Caixa e ponto interno de cada objeto.
    func selections() -> [Int: ObjectSelection] {
        struct Stats { var n = 0, sx = 0, sy = 0, x0 = Int.max, y0 = Int.max, x1 = -1, y1 = -1 }
        var stats = [Stats](repeating: Stats(), count: 256)
        for y in 0..<height {
            for x in 0..<width {
                let l = Int(labels[y * width + x])
                guard l > 0 else { continue }
                stats[l].n += 1; stats[l].sx += x; stats[l].sy += y
                stats[l].x0 = min(stats[l].x0, x); stats[l].x1 = max(stats[l].x1, x)
                stats[l].y0 = min(stats[l].y0, y); stats[l].y1 = max(stats[l].y1, y)
            }
        }
        // O centro de uma peça vazada (uma alça, um anel) cai fora dela: usa o pixel dela mais perto do centro
        var inner = [(distance: Int, x: Int, y: Int)](repeating: (.max, 0, 0), count: 256)
        for y in 0..<height {
            for x in 0..<width {
                let l = Int(labels[y * width + x])
                guard l > 0 else { continue }
                let dx = x - stats[l].sx / stats[l].n, dy = y - stats[l].sy / stats[l].n
                let d = dx * dx + dy * dy
                if d < inner[l].distance { inner[l] = (d, x, y) }
            }
        }
        let w = Double(width), h = Double(height)
        var out: [Int: ObjectSelection] = [:]
        for l in 1..<256 where stats[l].n > 0 {
            let s = stats[l]
            out[l] = ObjectSelection(x: (Double(inner[l].x) + 0.5) / w, y: (Double(inner[l].y) + 0.5) / h,
                                     box: [Double(s.x0) / w, Double(s.y0) / h, Double(s.x1 + 1) / w, Double(s.y1 + 1) / h])
        }
        return out
    }

    /// Qual objeto deste mapa é o que foi selecionado em outro instante (o objeto ou a câmera se mexeu um pouco).
    func bestMatch(for selection: ObjectSelection) -> (label: Int, selection: ObjectSelection)? {
        let under = label(atX: selection.x, y: selection.y, tolerance: 0)
        let scored = selections().map { (label: $0.key, selection: $0.value,
                                         score: $0.value.overlap(with: selection) + ($0.key == under ? 0.4 : 0)) }
        guard let best = scored.max(by: { $0.score < $1.score }), best.score > 0.3 else { return nil }
        return (best.label, best.selection)
    }
}
