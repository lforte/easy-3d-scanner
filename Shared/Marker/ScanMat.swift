import Foundation
import CoreGraphics
import CoreText

/// "Tapete Easy3D": marcador impresso que fica debaixo do objeto durante a captura.
///
/// Há dois desenhos, os dois gerados por código a partir de uma semente fixa:
/// - **Xadrez** (atual, ver `MatTags`): tabuleiro com um código em cada casa branca. O próprio app lê os
///   códigos (`MatTagDetector`) e continua funcionando com boa parte do tapete escondida pelo objeto.
/// - **Redondo** (antigo): um anel codificado de 48 setores, um anel de formas aleatórias e o centro liso.
///   Quem o reconhece é o ARKit. Continua aceito, para quem já imprimiu.
///
/// Para que serve:
/// - O app sabe, a cada quadro, a posição exata da câmera em relação ao tapete
///   (em metros). Com isso o app mostra a cobertura de ângulos, dispara as fotos sozinho e detecta a
///   volta completa no turntable (o tapete gira junto com o objeto).
/// - Cada foto ganha uma máscara: tudo que está fora do tapete e do volume acima dele é ignorado.
/// - Depois da reconstrução, as posições de câmera calculadas pela fotogrametria são comparadas com as
///   medidas pelo tapete. Isso dá escala real, orientação (piso = tapete) e permite remover o piso.
nonisolated struct ScanMat: Codable, Hashable, Sendable {

    /// Tamanhos de impressão disponíveis.
    enum Size: String, Codable, CaseIterable, Identifiable, Sendable {
        /// 18 cm de largura: cabe em A4 e Carta. Objetos de até ~12 cm de base.
        case a4
        /// 27 cm de largura: folha A3. Objetos de até ~20 cm de base, ou altos.
        case a3

        var id: String { rawValue }
        var title: String {
            switch self {
            case .a4: return "A4 / Carta (18 cm)"
            case .a3: return "A3 (27 cm)"
            }
        }
        /// Largura física do tapete impresso, em metros.
        var width: Double {
            switch self {
            case .a4: return 0.18
            case .a3: return 0.27
            }
        }
        /// Tamanho da página do PDF, em pontos (1/72 pol).
        var pageSize: CGSize {
            switch self {
            case .a4: return CGSize(width: 595.28, height: 841.89)
            case .a3: return CGSize(width: 841.89, height: 1190.55)
            }
        }
    }

    enum Design: String, Codable, CaseIterable, Identifiable, Sendable {
        case checker, ring
        var id: String { rawValue }
        var title: String {
            switch self {
            case .checker: return "Xadrez (novo)"
            case .ring: return "Redondo (antigo)"
            }
        }
    }

    var size: Size
    var design: Design

    init(size: Size = .a4, design: Design = .checker) {
        self.size = size
        self.design = design
    }

    /// Capturas feitas antes do tapete xadrez não gravavam o desenho: eram todas com o redondo.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        size = try c.decode(Size.self, forKey: .size)
        design = try c.decodeIfPresent(Design.self, forKey: .design) ?? .ring
    }

    /// Largura física em metros.
    var width: Double { size.width }

    /// Altura física em metros (o redondo cabe num quadrado; o xadrez é retangular).
    var height: Double {
        design == .ring ? width : MatTags.squareSize(size) * Double(MatTags.rows)
    }

    /// Contorno no plano do tapete (metros; x para a direita, y para baixo), usado na máscara.
    func outline(segments: Int = 72) -> [SIMD2<Float>] {
        switch design {
        case .ring:
            let r = Float(radius) * 0.99
            return (0..<segments).map { i in
                let a = Float(i) / Float(segments) * 2 * .pi
                return SIMD2(r * cos(a), r * sin(a))
            }
        case .checker:
            let w = Float(width / 2), h = Float(height / 2)
            return [SIMD2(-w, -h), SIMD2(w, -h), SIMD2(w, h), SIMD2(-w, h)]
        }
    }

    /// Raio do volume, acima do tapete, onde o objeto pode estar.
    var objectRadius: Double { design == .ring ? radius : height / 2 }

    // MARK: - Geometria (frações do raio = metade da largura)

    /// Área central lisa onde o objeto fica.
    static let centerRadius = 0.42
    static let textureRing = 0.45...0.69
    static let codeRing = 0.72...0.92
    static let tickRing = 0.94...0.98
    static let codeSectors = 48
    /// Semente fixa: muda o desenho inteiro. Nunca altere depois de publicado (tapetes já impressos).
    static let seed: UInt64 = 0xE3D5_0A7E_2026_0001

    /// Raio do tapete em metros.
    var radius: Double { width / 2 }

    /// Bits do anel codificado (1 = setor preenchido). Sem simetria rotacional, para o ARKit não confundir ângulos.
    static let codeBits: [Bool] = {
        var rng = SplitMix64(seed: seed ^ 0xC0DE)
        var bits = (0..<codeSectors).map { _ in rng.next() & 1 == 1 }
        bits[0] = true; bits[1] = true; bits[2] = false // "norte" marcado: 1-1-0
        return bits
    }()

    // MARK: - Desenho

    /// Desenha o tapete em `rect` num contexto com origem no canto inferior esquerdo (padrão do Core Graphics).
    func draw(in ctx: CGContext, rect: CGRect) {
        switch design {
        case .checker: MatTags.draw(size: size, in: ctx, rect: rect)
        case .ring: drawRing(in: ctx, rect: rect)
        }
    }

    private func drawRing(in ctx: CGContext, rect: CGRect) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        // Sistema de coordenadas unitário: centro (0,0), raio 1, y para cima.
        ctx.translateBy(x: rect.midX, y: rect.midY)
        let s = rect.width / 2
        ctx.scaleBy(x: s, y: s)

        let black = CGColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 1)
        let teal = CGColor(red: 0.0, green: 0.55, blue: 0.58, alpha: 1)
        let orange = CGColor(red: 0.95, green: 0.45, blue: 0.1, alpha: 1)
        let gray = CGColor(red: 0.55, green: 0.57, blue: 0.6, alpha: 1)
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

        // Fundo branco do quadrado
        ctx.setFillColor(white)
        ctx.fill(CGRect(x: -1, y: -1, width: 2, height: 2))

        // Borda externa do disco
        ctx.setStrokeColor(black)
        ctx.setLineWidth(0.012)
        ctx.strokeEllipse(in: CGRect(x: -0.99, y: -0.99, width: 1.98, height: 1.98))

        // Anel codificado
        let n = Self.codeSectors
        let r0 = Self.codeRing.lowerBound, r1 = Self.codeRing.upperBound
        for i in 0..<n where Self.codeBits[i] {
            let a0 = .pi / 2 - Double(i) * 2 * .pi / Double(n)
            let a1 = a0 - 2 * .pi / Double(n)
            let path = CGMutablePath()
            path.addArc(center: .zero, radius: r1, startAngle: a0, endAngle: a1, clockwise: true)
            path.addArc(center: .zero, radius: r0, startAngle: a1, endAngle: a0, clockwise: false)
            path.closeSubpath()
            ctx.addPath(path)
            ctx.setFillColor(i % 7 == 3 ? teal : black)
            ctx.fillPath()
        }
        ctx.setLineWidth(0.006)
        ctx.strokeEllipse(in: CGRect(x: -r0, y: -r0, width: 2 * r0, height: 2 * r0))
        ctx.strokeEllipse(in: CGRect(x: -r1, y: -r1, width: 2 * r1, height: 2 * r1))

        // Marcas de grau (a cada 7,5°, maiores a cada 45°) e seta "norte"
        for i in 0..<48 {
            let a = .pi / 2 - Double(i) * 2 * .pi / 48
            let long = i % 6 == 0
            let ra = Self.tickRing.lowerBound, rb = long ? Self.tickRing.upperBound : (ra + 0.02)
            ctx.move(to: CGPoint(x: ra * cos(a), y: ra * sin(a)))
            ctx.addLine(to: CGPoint(x: rb * cos(a), y: rb * sin(a)))
        }
        ctx.setLineWidth(0.008)
        ctx.strokePath()

        // Textura aleatória (anel + cantos): dá "pontos de referência" ao ARKit e à fotogrametria
        var rng = SplitMix64(seed: Self.seed)
        let palette = [black, black, black, teal, orange, gray]
        var placed = 0, attempts = 0
        while placed < 420 && attempts < 20_000 {
            attempts += 1
            let x = rng.unit() * 2 - 1, y = rng.unit() * 2 - 1
            let r = (x * x + y * y).squareRoot()
            let sizeR = 0.012 + rng.unit() * 0.035
            let inRing = r - sizeR > Self.textureRing.lowerBound && r + sizeR < Self.textureRing.upperBound
            let inCorner = r - sizeR > 1.0 && abs(x) + sizeR < 0.985 && abs(y) + sizeR < 0.985
            let onLabel = x - sizeR < -0.35 && y - sizeR < -0.9 // espaço do nome no canto
            guard (inRing || inCorner) && !onLabel else { continue }
            ctx.setFillColor(palette[Int(rng.next() % UInt64(palette.count))])
            ctx.saveGState()
            ctx.translateBy(x: x, y: y)
            ctx.rotate(by: rng.unit() * .pi * 2)
            switch rng.next() % 4 {
            case 0:
                ctx.fillEllipse(in: CGRect(x: -sizeR, y: -sizeR, width: 2 * sizeR, height: 2 * sizeR))
            case 1:
                ctx.fill(CGRect(x: -sizeR * 0.8, y: -sizeR * 0.8, width: 1.6 * sizeR, height: 1.6 * sizeR))
            case 2:
                ctx.move(to: CGPoint(x: 0, y: sizeR))
                ctx.addLine(to: CGPoint(x: -sizeR * 0.87, y: -sizeR * 0.5))
                ctx.addLine(to: CGPoint(x: sizeR * 0.87, y: -sizeR * 0.5))
                ctx.closePath()
                ctx.fillPath()
            default:
                // anel (rosquinha)
                ctx.addEllipse(in: CGRect(x: -sizeR, y: -sizeR, width: 2 * sizeR, height: 2 * sizeR))
                ctx.addEllipse(in: CGRect(x: -sizeR * 0.5, y: -sizeR * 0.5, width: sizeR, height: sizeR))
                ctx.fillPath(using: .evenOdd)
            }
            ctx.restoreGState()
            placed += 1
        }

        // Centro: círculo tracejado e cruz discreta
        ctx.setStrokeColor(gray)
        ctx.setLineWidth(0.005)
        ctx.setLineDash(phase: 0, lengths: [0.03, 0.02])
        let rc = Self.centerRadius
        ctx.strokeEllipse(in: CGRect(x: -rc, y: -rc, width: 2 * rc, height: 2 * rc))
        ctx.setLineDash(phase: 0, lengths: [])
        ctx.move(to: CGPoint(x: -0.06, y: 0)); ctx.addLine(to: CGPoint(x: 0.06, y: 0))
        ctx.move(to: CGPoint(x: 0, y: -0.06)); ctx.addLine(to: CGPoint(x: 0, y: 0.06))
        ctx.strokePath()

        // Nome no canto (também serve de textura)
        ctx.textMatrix = .identity
        Self.drawText("EASY 3D SCANNER", in: ctx, at: CGPoint(x: -0.97, y: -0.97), size: 0.055, color: black, bold: true)
    }

    /// Imagem do tapete (para o `ARReferenceImage`), com `pixels` de largura.
    func makeImage(pixels: Int = 1024) -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let rows = Int((Double(pixels) * height / width).rounded())
        guard let ctx = CGContext(data: nil, width: pixels, height: rows, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        draw(in: ctx, rect: CGRect(x: 0, y: 0, width: pixels, height: rows))
        return ctx.makeImage()
    }

    /// PDF pronto para imprimir em tamanho real, com instruções e régua de conferência.
    func makePDF() -> Data {
        let data = NSMutableData()
        var media = CGRect(origin: .zero, size: size.pageSize)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &media, nil) else { return Data() }
        ctx.beginPDFPage(nil)

        let mmToPt = 72.0 / 25.4
        let matPt = width * 1000 * mmToPt, matHeightPt = height * 1000 * mmToPt
        let page = size.pageSize
        // O redondo sobra espaço na folha e fica um pouco acima do meio, como sempre foi impresso
        let matRect = CGRect(x: (page.width - matPt) / 2, y: (page.height - matHeightPt) / 2 + (design == .ring ? 30 : 4),
                             width: matPt, height: matHeightPt)
        draw(in: ctx, rect: matRect)

        let ink = CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1)
        Self.drawText("Tapete Easy 3D Scanner — \(size.title)", in: ctx,
                      at: CGPoint(x: matRect.minX, y: matRect.maxY + (design == .ring ? 34 : 21)), size: design == .ring ? 16 : 13, color: ink, bold: true)
        Self.drawText("Imprima em 100% (tamanho real, sem \"ajustar à página\"). Papel fosco funciona melhor que brilhante.",
                      in: ctx, at: CGPoint(x: matRect.minX, y: matRect.maxY + (design == .ring ? 16 : 8)), size: 9, color: ink, bold: false)

        // Régua de 50 mm para conferir a escala da impressão
        let barY = matRect.minY - (design == .ring ? 34 : 15)
        let barLen = 50 * mmToPt
        ctx.setStrokeColor(ink)
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: matRect.minX, y: barY)); ctx.addLine(to: CGPoint(x: matRect.minX + barLen, y: barY))
        for i in 0...5 {
            let x = matRect.minX + Double(i) * 10 * mmToPt
            ctx.move(to: CGPoint(x: x, y: barY - 4)); ctx.addLine(to: CGPoint(x: x, y: barY + 4))
        }
        ctx.strokePath()
        Self.drawText("Esta régua deve medir exatamente 5 cm. Se não medir, ajuste a escala da impressão.",
                      in: ctx, at: CGPoint(x: matRect.minX + barLen + 10, y: barY - 3), size: 9, color: ink, bold: false)
        Self.drawText("Coloque o objeto no centro. Não dobre nem amasse o tapete. Gire o tapete junto com o objeto no modo turntable.",
                      in: ctx, at: CGPoint(x: matRect.minX, y: barY - (design == .ring ? 22 : 17)), size: 9, color: ink, bold: false)

        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    private static func drawText(_ text: String, in ctx: CGContext, at point: CGPoint, size: Double, color: CGColor, bold: Bool) {
        let font = CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
        let attrs = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color] as CFDictionary
        guard let str = CFAttributedStringCreate(nil, text as CFString, attrs) else { return }
        let line = CTLineCreateWithAttributedString(str)
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = point
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

/// Gerador pseudoaleatório determinístico (mesmo desenho em qualquer aparelho e versão do sistema).
nonisolated struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Número em [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}
