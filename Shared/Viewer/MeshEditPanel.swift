import SwiftUI

/// Ferramentas de limpeza do modelo, iguais no iPhone e no Mac.
struct MeshEditPanel: View {
    @Bindable var editor: MeshEditor
    /// Apaga a versão editada salva e recarrega o modelo original.
    var onRevert: (() -> Void)?
    @State private var saveError: String?
    @State private var confirmRevert = false
    /// Medida real digitada, em milímetros.
    @State private var realText = ""
    /// O texto como número. Aceita vírgula ou ponto; o teclado decimal não tem Return para confirmar o campo.
    private var realLength: Float? {
        Float(realText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let mesh = editor.mesh
            let s = mesh.size * 100
            Text(String(format: "%.1f × %.1f × %.1f cm  •  %d faces  •  %d %@",
                        s.x, s.y, s.z, mesh.triangles.count, editor.partCount, editor.partCount == 1 ? "parte" : "partes"))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if let note = editor.scaleNote {
                Text(note).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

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

            ViewThatFits(in: .horizontal) {
                HStack { toolButtons }
                ScrollView(.horizontal, showsIndicators: false) { HStack { toolButtons } }
            }
            if editor.isMeasuring { measureTools }
            HStack(alignment: .firstTextBaseline) {
                if let closed = editor.isWatertight {
                    Label(closed ? "Sólido fechado" : "Modelo aberto", systemImage: closed ? "checkmark.seal.fill" : "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(closed ? .green : .orange)
                }
                if let message = editor.solidMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            }

            if editor.canSelectParts {
                ViewThatFits(in: .horizontal) {
                    HStack { partButtons }
                    ScrollView(.horizontal, showsIndicators: false) { HStack { partButtons } }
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

    @ViewBuilder private var toolButtons: some View {
        Toggle(isOn: $editor.isMeasuring) { Label("Definir escala", systemImage: "ruler") }
            .toggleStyle(.button)
            .help("Marque dois pontos de distância conhecida e digite a medida real")
        Button {
            Task { await editor.solidify() }
        } label: {
            if editor.isSolidifying {
                HStack { ProgressView().controlSize(.mini); Text("Fechando…") }
            } else {
                Label("Fechar para impressão 3D", systemImage: "cube.fill")
            }
        }
        .disabled(editor.isSolidifying || editor.isWatertight == true)
        .help("Tapa os buracos e deixa o modelo sólido, pronto para o fatiador")
    }

    private var measureTools: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Menu("Marcar sozinho", systemImage: "wand.and.stars") {
                    ForEach(MeshEditor.AutoMeasure.allCases) { kind in
                        Button(kind.title) { editor.measureAutomatically(kind) }
                    }
                }
                .fixedSize()
                if editor.measurePoints.count < 2 {
                    Text(editor.measurePoints.isEmpty ? "Marque o primeiro ponto no modelo." : "Agora marque o segundo ponto.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            // Sempre visível: se a linha aparecesse só com os dois pontos, a vista mudaria de tamanho entre um toque
            // e outro e o modelo sairia de baixo do dedo
            HStack {
                Text(editor.measuredLength.map { String(format: "No modelo: %.1f mm", $0 * 1000) } ?? "No modelo: —")
                    .font(.caption.monospacedDigit())
                TextField("Real", text: $realText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                Text("mm").font(.caption)
                Button("Aplicar") {
                    guard let realLength else { return }
                    editor.setRealLength(realLength / 1000)
                    realText = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(realLength == nil || editor.measuredLength == nil)
            }
        }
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
