import Foundation

/// Mede se uma foto está nítida, sem precisar de outra para comparar.
///
/// Compara cada região com ela mesma borrada de propósito: numa foto nítida o borrão muda muita coisa;
/// numa foto já borrada, quase nada. O resultado depende pouco da textura do objeto.
nonisolated enum Sharpness {
    /// Abaixo disso a foto é considerada borrada. Medido em 364 fotos reais: as nítidas ficam acima de 0,74, e
    /// as mesmas fotos com um desfoque de 2 pixels caem para 0,65 ou menos.
    static let minimum = 0.67
    /// Tamanho em que a nota foi calibrada (lado maior, em pixels).
    static let imageSide = 2048

    /// 0 = totalmente borrada, 1 = muito nítida. `region` em fração da imagem (padrão: a parte central).
    static func score(_ image: LumaImage, region: ClosedRange<Double> = 0.2...0.8) -> Double {
        let w = image.width, h = image.height
        let x0 = max(5, Int(Double(w) * region.lowerBound)), x1 = min(w - 5, Int(Double(w) * region.upperBound))
        let y0 = max(5, Int(Double(h) * region.lowerBound)), y1 = min(h - 5, Int(Double(h) * region.upperBound))
        let tile = 48
        guard x1 - x0 >= tile, y1 - y0 >= tile else { return 1 }
        // Notas por bloco: só os que têm contraste contam, e valem os mais nítidos. Assim o fundo
        // desfocado, normal numa foto de perto, não reprova um objeto em foco.
        var scores: [Double] = []
        image.pixels.withUnsafeBufferPointer { px in
            for ty in stride(from: y0, to: y1 - tile + 1, by: tile) {
                for tx in stride(from: x0, to: x1 - tile + 1, by: tile) {
                    var total = 0, kept = 0
                    for y in stride(from: ty, to: ty + tile, by: 2) {
                        for x in tx..<(tx + tile) {
                            let i = y * w + x
                            // Horizontal
                            let d = abs(Int(px[i]) - Int(px[i - 1])) * 9
                            let dBlur = abs(Int(px[i + 4]) - Int(px[i - 5]))
                            total += d; kept += max(0, d - dBlur)
                            // Vertical
                            let e = abs(Int(px[i]) - Int(px[i - w])) * 9
                            let eBlur = abs(Int(px[i + 4 * w]) - Int(px[i - 5 * w]))
                            total += e; kept += max(0, e - eBlur)
                        }
                    }
                    // Contraste médio por pixel abaixo de ~1,5 nível é só ruído de área lisa
                    let samples = tile * tile / 2 * 2
                    if Double(total) / Double(samples) / 9 > 1.5 { scores.append(Double(kept) / Double(total)) }
                }
            }
        }
        guard scores.count >= 3 else { return 1 } // objeto liso: não dá para julgar, então não reprova
        scores.sort()
        let top = scores.suffix(max(3, scores.count / 4))
        return top.reduce(0, +) / Double(top.count)
    }
}
