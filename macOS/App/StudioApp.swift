import SwiftUI
import AppKit

/// Easy 3D Scanner Studio: o "módulo Mac" que faz a reconstrução pesada.
@main
struct StudioApp: App {
    @State private var server = StudioServer()
    @NSApplicationDelegateAdaptor(StudioAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Easy 3D Scanner Studio") {
            StudioView()
                .environment(server)
                .frame(minWidth: 900, minHeight: 560)
                .onAppear { server.start() }
        }
    }
}

/// Guarda o editor do trabalho aberto, para perguntar sobre alterações não salvas ao trocar de
/// trabalho ou fechar o app.
@MainActor
final class UnsavedEditsGuard {
    static let shared = UnsavedEditsGuard()
    var editor: MeshEditor?
    var jobName = ""

    var hasUnsavedChanges: Bool { editor?.isDirty == true }
}

final class StudioAppDelegate: NSObject, NSApplicationDelegate {
    /// Aplica o ícone deste próprio app. Com várias cópias do Studio no Mac (compilações de outras branches usam
    /// o mesmo identificador), o macOS pode mostrar no Dock o ícone de outra cópia, ou nenhum.
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.applicationIconImage = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    }

    /// Fechar a janela encerra o app (e passa pela pergunta de salvar).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let guardian = UnsavedEditsGuard.shared
        guard guardian.hasUnsavedChanges, let editor = guardian.editor else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Salvar as alterações em \"\(guardian.jobName)\" antes de sair?"
        alert.informativeText = "Se não salvar, as edições feitas no modelo serão perdidas."
        alert.addButton(withTitle: "Salvar")
        alert.addButton(withTitle: "Não salvar")
        alert.addButton(withTitle: "Cancelar")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            do {
                try editor.save()
                return .terminateNow
            } catch {
                NSAlert(error: error).runModal()
                return .terminateCancel
            }
        case .alertSecondButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }
}
