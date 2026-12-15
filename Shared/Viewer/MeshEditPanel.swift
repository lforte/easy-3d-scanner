import SwiftUI

/// Ferramentas de limpeza do modelo, iguais no iPhone e no Mac.
struct MeshEditPanel: View {
    @Bindable var editor: MeshEditor
    /// Apaga a versão editada salva e recarrega o modelo original.
    var onRevert: (() -> Void)?
    @State private var saveError: String?
    @State private var confirmRevert = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let mesh = editor.mesh
            let s = mesh.size * 100
            Text(String(format: "%.1f × %.1f × %.1f cm  •  %d faces  •  %d %@",
                        s.x, s.y, s.z, mesh.triangles.count, editor.partCount, editor.partCount == 1 ? "parte" : "partes"))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            HStack {
                Text("Cortar base").font(.caption)
                // O corte aparece enquanto o controle se move; a malha é cortada de verdade ao soltar
                Slider(value: $editor.floorCutMM, in: 0...300, step: 1) { editing in
                    if !editing { editor.applyFloorCut() }
                }
                .onChange(of: editor.floorCutMM) { editor.previewFloorCut() }
                Text("\(Int(editor.floorCutMM)) mm")
                    .font(.caption.monospacedDigit())
                    .frame(width: 56, alignment: .trailing)
            }

            HStack(spacing: 6) {
                Text("Girar 90°").font(.caption)
                Button("X") { editor.rotate90(axis: 0) }.help("Gira em torno do eixo X (vermelho)")
                Button("Y") { editor.rotate90(axis: 2, clockwise: true) }.help("Gira em torno do eixo Y (verde)")
                Button("Z") { editor.rotate90(axis: 1) }.help("Gira em torno do eixo Z (azul, vertical)")
                Toggle(isOn: $editor.showsRotationRings) { Image(systemName: "rotate.3d") }
                    .toggleStyle(.button)
                    .help("Anéis de rotação em volta do modelo: arraste um anel para girar livremente")
                    .accessibilityLabel("Anéis de rotação")
                Spacer()
                if editor.saveFolder != nil {
                    if editor.hasSavedEdits, let onRevert {
                        Button("Restaurar original", systemImage: "arrow.counterclockwise.circle") { confirmRevert = true }
                            .confirmationDialog("Restaurar o modelo original?", isPresented: $confirmRevert) {
                                Button("Restaurar original", role: .destructive) { onRevert() }
                            } message: {
                                Text("A versão editada salva será apagada. O modelo original não foi alterado.")
                            }
                    }
                    Button("Salvar", systemImage: "square.and.arrow.down") {
                        do { try editor.save() } catch { saveError = error.localizedDescription }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!editor.isDirty)
                    .keyboardShortcut("s", modifiers: .command)
                }
            }

            if editor.canSelectParts {
                ViewThatFits(in: .horizontal) {
                    HStack { partButtons }
                    VStack(alignment: .leading) { partButtons }
                }
                if editor.isSelecting {
                    Text(editor.selectedParts.isEmpty
                         ? selectHint
                         : "\(editor.selectedParts.count) parte(s) selecionada(s) • \(editor.selectedTriangleCount) faces")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Excluir seleção", systemImage: "trash", role: .destructive) { editor.deleteSelected() }
                            .disabled(editor.selectedParts.isEmpty)
                        Button("Manter só a seleção", systemImage: "checkmark.circle") { editor.keepOnlySelected() }
                            .disabled(editor.selectedParts.isEmpty)
                        Button("Limpar") { editor.clearSelection() }
                            .disabled(editor.selectedParts.isEmpty)
                    }
                }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .alert("Não foi possível salvar", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK") {}
        } message: { Text(saveError ?? "") }
    }

    private var selectHint: String {
        #if os(iOS)
        "Toque nas partes para selecionar. Arraste para girar."
        #else
        "Clique nas partes para selecionar. Arraste para girar; ⌘ + rolagem move para os lados."
        #endif
    }

    @ViewBuilder private var partButtons: some View {
        Button("Remover fragmentos", systemImage: "scissors") { editor.removeFragments() }
            .disabled(editor.partCount < 2)
            .help("Mantém só a maior parte do modelo")
        Toggle(isOn: $editor.isSelecting) {
            Label("Selecionar partes", systemImage: "hand.tap")
        }
        .toggleStyle(.button)
        Button("Selecionar soltas", systemImage: "square.dashed") { editor.selectLooseParts() }
            .disabled(editor.partCount < 2)
            .help("Seleciona tudo menos a maior parte")
        Button("Desfazer", systemImage: "arrow.uturn.backward") { editor.undo() }
            .disabled(!editor.canUndo)
    }
}
