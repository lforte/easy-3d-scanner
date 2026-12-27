import SwiftUI

/// Junta os avisos de progresso num estado único e estável.
///
/// O `PhotogrammetrySession` manda dois avisos alternados: um só com a fração e outro só com a etapa e o
/// tempo restante. Mostrar cada um como chega fazia a frase e a linha do tempo piscarem na tela. Aqui, o que
/// não vem no aviso é mantido, e a barra nunca anda para trás.
nonisolated struct ProgressTracker: Sendable, Equatable {
    private(set) var fraction: Double = 0
    private(set) var stage: String?
    /// Hora prevista para terminar. Guardar a hora, e não a duração, deixa a contagem andar entre os avisos.
    private(set) var deadline: Date?

    init(stage: String? = nil) { self.stage = stage }

    mutating func update(fraction new: Double, stage newStage: String?, remaining: TimeInterval?, now: Date = Date()) {
        if new >= 0 { fraction = max(fraction, min(1, new)) }
        if let newStage, !newStage.isEmpty { stage = newStage }
        if let remaining, remaining > 0 { deadline = now.addingTimeInterval(remaining) }
    }

    /// Nova fase com barra própria (ex.: terminou o envio e começou a reconstrução).
    mutating func begin(stage: String) { self = ProgressTracker(stage: stage) }

    func remaining(at now: Date = Date()) -> TimeInterval? {
        deadline.map { max(0, $0.timeIntervalSince(now)) }
    }

    /// Texto arredondado: a estimativa da Apple oscila alguns segundos a cada aviso.
    static func text(remaining: TimeInterval) -> String {
        if remaining >= 90 { return "Tempo restante: cerca de \(Int((remaining / 60).rounded())) min" }
        if remaining >= 55 { return "Tempo restante: cerca de 1 min" }
        if remaining > 5 { return "Tempo restante: cerca de \(Int((remaining / 10).rounded(.up)) * 10) s" }
        return "Finalizando…"
    }
}

/// Barra, etapa e tempo restante, iguais no iPhone e no Mac. A linha do tempo ocupa sempre o mesmo espaço.
struct ReconstructionProgressView: View {
    let progress: ProgressTracker

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: progress.fraction) {
                HStack {
                    Text(progress.stage ?? "Preparando…")
                    Spacer()
                    Text("\(Int(progress.fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(progress.remaining(at: context.date).map(ProgressTracker.text) ?? "Calculando o tempo restante…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .transaction { $0.animation = nil }
    }
}
