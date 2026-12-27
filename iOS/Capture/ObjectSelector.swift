import SwiftUI
import CoreVideo

/// Acompanha, na imagem ao vivo, o objeto que o usuário escolheu com um toque.
///
/// A separação é feita no próprio iPhone pelo modelo de primeiro plano do Vision, algumas vezes por segundo.
@Observable
final class ObjectSelector {
    /// Objeto escolhido, na posição mais recente. Vai gravado junto de cada foto.
    private(set) var selection: ObjectSelection?
    /// Contorno pintado do objeto, para mostrar por cima da câmera (na orientação do sensor).
    private(set) var overlay: CGImage?
    private(set) var message: String?

    @ObservationIgnored private var pendingTap: CGPoint?
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var lastRun: TimeInterval = 0
    @ObservationIgnored private var misses = 0

    var isActive: Bool { selection != nil || pendingTap != nil }

    /// Toque num ponto da imagem (0 a 1, orientação do sensor).
    func tap(_ point: CGPoint) {
        pendingTap = point
        message = nil
    }

    func clear() {
        selection = nil
        overlay = nil
        pendingTap = nil
        message = nil
    }

    /// Recebe um quadro da câmera. Só trabalha quando há algo escolhido, para poupar bateria.
    func process(_ pixels: PixelBox, time: TimeInterval) {
        guard isActive, !busy, time - lastRun > 0.2 else { return }
        busy = true
        lastRun = time
        let tap = pendingTap, current = selection
        Task {
            let result = await Self.find(pixels, tap: tap, current: current)
            busy = false
            // O usuário pode ter tocado de novo ou limpado a escolha enquanto isso
            guard pendingTap == tap, isActive else { return }
            pendingTap = nil
            if let result {
                selection = result.selection
                overlay = result.overlay
                misses = 0
            } else if tap != nil {
                message = "Não achei um objeto nesse ponto. Toque bem no meio dele ou aproxime a câmera."
            } else {
                misses += 1
                // Some com o contorno, mas guarda a escolha: o objeto costuma reaparecer logo
                if misses > 3 { overlay = nil }
            }
        }
    }

    private nonisolated struct Found: @unchecked Sendable { var selection: ObjectSelection; var overlay: CGImage? }

    @concurrent
    private nonisolated static func find(_ pixels: PixelBox, tap: CGPoint?, current: ObjectSelection?) async -> Found? {
        guard let map = ObjectMasker.instances(in: pixels.buffer) else { return nil }
        if let tap {
            guard let label = map.label(atX: tap.x, y: tap.y), let selection = map.selections()[label] else { return nil }
            return Found(selection: selection, overlay: paint(map, label: label))
        }
        guard let current, let match = map.bestMatch(for: current) else { return nil }
        return Found(selection: match.selection, overlay: paint(map, label: match.label))
    }

    /// Pinta o objeto de verde translúcido, com a borda mais forte.
    private nonisolated static func paint(_ map: InstanceMap, label: Int) -> CGImage? {
        let w = map.width, h = map.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w where Int(map.labels[y * w + x]) == label {
                var edge = x < 2 || y < 2 || x >= w - 2 || y >= h - 2
                if !edge {
                    edge = [y * w + x - 2, y * w + x + 2, (y - 2) * w + x, (y + 2) * w + x].contains { Int(map.labels[$0]) != label }
                }
                let a: UInt8 = edge ? 230 : 60, i = (y * w + x) * 4
                // Alfa pré-multiplicado
                rgba[i] = UInt8(Int(a) * 40 / 255); rgba[i + 1] = UInt8(Int(a) * 220 / 255); rgba[i + 2] = UInt8(Int(a) * 110 / 255); rgba[i + 3] = a
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// Desenha o contorno do objeto escolhido por cima da câmera.
struct SelectionOverlay: View {
    let selector: ObjectSelector
    /// Leva um ponto da imagem do sensor (0 a 1) para a tela.
    let toView: (CGPoint) -> CGPoint?

    var body: some View {
        Canvas { ctx, _ in
            guard let image = selector.overlay, let o = toView(.zero), let x = toView(CGPoint(x: 1, y: 0)), let y = toView(CGPoint(x: 0, y: 1)) else { return }
            ctx.concatenate(CGAffineTransform(a: x.x - o.x, b: x.y - o.y, c: y.x - o.x, d: y.y - o.y, tx: o.x, ty: o.y))
            ctx.draw(Image(decorative: image, scale: 1), in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        .allowsHitTesting(false)
    }
}

/// Linha de situação da seleção: convida a tocar, confirma a escolha e permite desfazer.
struct SelectionStatus: View {
    let selector: ObjectSelector

    var body: some View {
        HStack(spacing: 8) {
            if selector.selection != nil {
                Label("Objeto selecionado", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Button("Limpar") { selector.clear() }.buttonStyle(.bordered).controlSize(.mini)
            } else {
                Label(selector.message ?? "Toque no objeto para selecioná-lo", systemImage: "hand.tap")
            }
        }
        .font(.caption.bold())
        .padding(8)
        .background(.ultraThinMaterial, in: .capsule)
    }
}
