import SwiftUI

/// Relatório de uma reconstrução feita no aparelho: tempo de cada etapa e números do modelo.
struct ReconstructionReport: Identifiable {
    let id = UUID()
    var lines: [String]

    private static let fileName = "relatorio.txt"

    init(lines: [String]) { self.lines = lines }

    /// Lê o relatório gravado ao lado do modelo, se houver.
    init?(modelFolder: URL) {
        guard let text = try? String(contentsOf: modelFolder.appendingPathComponent(Self.fileName), encoding: .utf8) else { return nil }
        lines = text.components(separatedBy: "\n")
    }

    func save(in modelFolder: URL) {
        try? lines.joined(separator: "\n").write(to: modelFolder.appendingPathComponent(Self.fileName), atomically: true, encoding: .utf8)
    }

    static func exists(in modelFolder: URL) -> Bool {
        FileManager.default.fileExists(atPath: modelFolder.appendingPathComponent(fileName).path)
    }

    static func delete(in modelFolder: URL) {
        try? FileManager.default.removeItem(at: modelFolder.appendingPathComponent(fileName))
    }
}

struct ReconstructionReportView: View {
    let report: ReconstructionReport
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            // A linha vazia que separa os tempos dos números só faz sentido no texto compartilhado
            List(report.lines.indices.filter { !report.lines[$0].isEmpty }, id: \.self) { i in
                Text(report.lines[i]).font(report.lines[i].hasPrefix("Total") ? .headline : .footnote)
            }
            .navigationTitle("Relatório")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ShareLink(item: report.lines.joined(separator: "\n")) {
                        Label("Compartilhar", systemImage: "square.and.arrow.up")
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("OK") { dismiss() } }
            }
        }
    }
}
