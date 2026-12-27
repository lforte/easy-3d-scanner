import Foundation
import CoreGraphics

/// Tapete xadrez: tabuleiro com um código quadrado (etiqueta) em cada casa branca.
///
/// Por que assim:
/// - Cada etiqueta tem um número próprio e, sozinha, já diz onde a câmera está. Com um objeto alto
///   escondendo a parte de trás, as etiquetas da frente e dos lados bastam (o tapete redondo precisava
///   aparecer quase inteiro).
/// - O centro deixa de ser liso: as bordas do xadrez passam por baixo do objeto, o que ajuda a separar a
///   base dele do papel, seja o objeto claro ou escuro.
/// - As casas têm tamanho conhecido, então a escala sai em milímetros.
///
/// As casas pretas levam formas coloridas aleatórias: um xadrez puro se repete, e a fotogrametria
/// confundiria uma casa com outra.
nonisolated enum MatTags {
    static let columns = 5
    static let rows = 7
    /// Lado da etiqueta em relação à casa.
    static let tagFraction = 0.75
    /// A etiqueta tem 6×6 células: borda preta de 1 célula e 4×4 bits.
    static let cells = 6
    static let tagsPerMat = 17

    /// Semente fixa do desenho. Nunca altere depois de publicado (tapetes já impressos).
    static let seed: UInt64 = 0xE3D5_7A65_2026_0002

    /// Lado de cada casa, em metros.
    static func squareSize(_ size: ScanMat.Size) -> Double {
        switch size {
        case .a4: return 0.036
        case .a3: return 0.054
        }
    }

    /// Primeiro número de etiqueta de cada tamanho: o app reconhece sozinho qual tapete foi impresso.
    static func firstID(_ size: ScanMat.Size) -> Int { size == .a4 ? 0 : tagsPerMat }

    static func size(ofTag id: Int) -> ScanMat.Size { id < tagsPerMat ? .a4 : .a3 }

    /// Casas brancas, na ordem das etiquetas (linha 0 em cima).
    static let whiteSquares: [(row: Int, column: Int)] = (0..<rows).flatMap { r in
        (0..<columns).filter { (r + $0) % 2 == 1 }.map { (r, $0) }
    }

    /// Códigos de 16 bits das etiquetas. Quaisquer dois, em qualquer rotação, diferem em pelo menos
    /// `minimumDistance` bits: um bit lido errado ainda é corrigido sem confundir uma etiqueta com outra.
    static let minimumDistance = 4
    static let codes: [UInt16] = {
        var rng = SplitMix64(seed: seed)
        var chosen: [UInt16] = []
        while chosen.count < tagsPerMat * 2 {
            let code = UInt16(truncatingIfNeeded: rng.next())
            // Nem quase toda preta nem quase toda branca
            guard (5...11).contains(code.nonzeroBitCount) else { continue }
            let turns = rotations(code)
            guard turns.dropFirst().allSatisfy({ ($0 ^ code).nonzeroBitCount >= minimumDistance }),
                  chosen.allSatisfy({ other in turns.allSatisfy { ($0 ^ other).nonzeroBitCount >= minimumDistance } })
            else { continue }
            chosen.append(code)
        }
        return chosen
    }()

    /// Bit da linha `r`, coluna `c` (0,0 = canto de cima à esquerda). 1 = célula branca.
    @inline(__always) static func bit(_ code: UInt16, _ r: Int, _ c: Int) -> Bool { code >> (r * 4 + c) & 1 == 1 }

    /// O código girado 0, 90, 180 e 270 graus no sentido horário.
    static func rotations(_ code: UInt16) -> [UInt16] {
        var out = [code]
        for _ in 0..<3 {
            let last = out[out.count - 1]
            var turned: UInt16 = 0
            for r in 0..<4 { for c in 0..<4 where bit(last, 3 - c, r) { turned |= 1 << (r * 4 + c) } }
            out.append(turned)
        }
        return out
    }

    /// Procura a etiqueta lida (com até 1 bit errado). `turns` = quantos quartos de volta horários a imagem está girada.
    static func match(_ read: UInt16) -> (id: Int, turns: Int)? {
        for tolerance in 0...1 {
            for (id, turned) in rotatedCodes.enumerated() {
                for t in 0..<4 where (turned[t] ^ read).nonzeroBitCount == tolerance { return (id, t) }
            }
        }
        return nil
    }
    private static let rotatedCodes = codes.map(rotations)

    /// Cantos da etiqueta no plano do tapete (metros; x para a direita, y para baixo, origem no centro), na
    /// ordem: cima-esquerda, cima-direita, baixo-direita, baixo-esquerda.
    static func corners(ofTag id: Int) -> [SIMD2<Double>] {
        let size = size(ofTag: id)
        let s = squareSize(size)
        let square = whiteSquares[id - firstID(size)]
        let center = SIMD2((Double(square.column) + 0.5 - Double(columns) / 2) * s,
                           (Double(square.row) + 0.5 - Double(rows) / 2) * s)
        let h = s * tagFraction / 2
        return [center + SIMD2(-h, -h), center + SIMD2(h, -h), center + SIMD2(h, h), center + SIMD2(-h, h)]
    }

    // MARK: - Desenho

    /// Desenha o tabuleiro em `rect` (contexto com a origem embaixo à esquerda).
    static func draw(size: ScanMat.Size, in ctx: CGContext, rect: CGRect) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        // Unidade = 1 casa; origem em cima à esquerda, y para baixo
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: rect.width / Double(columns), y: -rect.height / Double(rows))

        let black = CGColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1)
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let accents = [white, white, CGColor(red: 0.0, green: 0.62, blue: 0.66, alpha: 1),
                       CGColor(red: 0.98, green: 0.5, blue: 0.12, alpha: 1), CGColor(red: 0.72, green: 0.74, blue: 0.78, alpha: 1)]
        ctx.setFillColor(white)
        ctx.fill(CGRect(x: 0, y: 0, width: columns, height: rows))

        var rng = SplitMix64(seed: seed ^ UInt64(firstID(size) + 1))
        for r in 0..<rows {
            for c in 0..<columns where (r + c) % 2 == 0 {
                ctx.setFillColor(black)
                ctx.fill(CGRect(x: c, y: r, width: 1, height: 1))
                drawShapes(center: CGPoint(x: Double(c) + 0.5, y: Double(r) + 0.5), colors: accents, rng: &rng, in: ctx)
            }
        }
        let first = firstID(size)
        for (index, square) in whiteSquares.enumerated() {
            let cell = tagFraction / Double(cells)
            let x0 = Double(square.column) + (1 - tagFraction) / 2, y0 = Double(square.row) + (1 - tagFraction) / 2
            ctx.setFillColor(black)
            ctx.fill(CGRect(x: x0, y: y0, width: tagFraction, height: tagFraction))
            ctx.setFillColor(white)
            for r in 0..<4 {
                for c in 0..<4 where bit(codes[first + index], r, c) {
                    // Folga mínima para células vizinhas não deixarem um fio preto entre elas
                    ctx.fill(CGRect(x: x0 + Double(c + 1) * cell, y: y0 + Double(r + 1) * cell, width: cell, height: cell)
                        .insetBy(dx: -0.004, dy: -0.004))
                }
            }
        }
        ctx.setStrokeColor(black)
        ctx.setLineWidth(0.02)
        ctx.stroke(CGRect(x: 0, y: 0, width: columns, height: rows))
    }

    /// Formas claras dentro de uma casa preta, longe das bordas.
    private static func drawShapes(center: CGPoint, colors: [CGColor], rng: inout SplitMix64, in ctx: CGContext) {
        var placed: [(x: Double, y: Double, r: Double)] = []
        var attempts = 0
        while placed.count < 9, attempts < 400 {
            attempts += 1
            let radius = 0.035 + rng.unit() * 0.055
            let x = (rng.unit() - 0.5) * (0.78 - 2 * radius), y = (rng.unit() - 0.5) * (0.78 - 2 * radius)
            guard placed.allSatisfy({ hypot($0.x - x, $0.y - y) > $0.r + radius + 0.025 }) else { continue }
            placed.append((x, y, radius))
            ctx.saveGState()
            ctx.translateBy(x: center.x + x, y: center.y + y)
            ctx.rotate(by: rng.unit() * 2 * .pi)
            ctx.setFillColor(colors[Int(rng.next() % UInt64(colors.count))])
            switch rng.next() % 4 {
            case 0:
                ctx.fillEllipse(in: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius))
            case 1:
                ctx.fill(CGRect(x: -radius * 0.8, y: -radius * 0.8, width: 1.6 * radius, height: 1.6 * radius))
            case 2:
                ctx.move(to: CGPoint(x: 0, y: radius))
                ctx.addLine(to: CGPoint(x: -radius * 0.87, y: -radius * 0.5))
                ctx.addLine(to: CGPoint(x: radius * 0.87, y: -radius * 0.5))
                ctx.closePath()
                ctx.fillPath()
            default:
                ctx.fill(CGRect(x: -radius, y: -radius * 0.35, width: 2 * radius, height: radius * 0.7))
            }
            ctx.restoreGState()
        }
    }
}
