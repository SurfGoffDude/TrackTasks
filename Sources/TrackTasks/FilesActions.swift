import Foundation
import TrackTasksCore

/// Quick actions of the «Файлы» chat: scope from the list, availability, and sending the prompt.
extension FilesStore {
    /// The document environment is installed; unknown (no store) counts as not ready.
    var officeReady: Bool { office?.state.isReady ?? false }

    /// `officeReady` is passed by tests; the app reads the environment.
    func availability(of action: FilesAction, folder: String, officeReady: Bool? = nil) -> FilesAction.Availability {
        action.availability(selection: list(for: folder).scope, officeReady: officeReady ?? self.officeReady)
    }

    /// The prompt of the action for the folder: the chosen files, otherwise the whole folder. Nil when it is unavailable.
    func request(_ action: FilesAction, folder: String, presentation: FilesAction.Presentation = .init(), date: Date = Date(),
                 officeReady: Bool? = nil) -> String? {
        guard availability(of: action, folder: folder, officeReady: officeReady) == .available else { return nil }
        var form = presentation
        // A template that is not in the folder is dropped, not passed to Claude.
        if let t = form.template, !list(for: folder).templates.contains(t) { form.template = nil }
        return action.prompt(folder: folder, selection: list(for: folder).scope, date: Self.day(date), presentation: form)
    }

    /// Sends the action to the chat of the folder; false when it is unavailable or the chat is busy.
    @discardableResult
    func run(_ action: FilesAction, folder: String, presentation: FilesAction.Presentation = .init(), date: Date = Date(),
             officeReady: Bool? = nil) -> Bool {
        let s = session(for: folder)
        guard !s.isRunning, let prompt = request(action, folder: folder, presentation: presentation, date: date, officeReady: officeReady) else { return false }
        let n = list(for: folder).scope.count
        s.send(prompt, display: action.title + (n == 0 ? "" : n == 1 ? " · 1 файл" : " · файлов: \(n)"))
        return true
    }

    private static let icons: [FilesAction: String] = [
        .summary: "text.alignleft", .compare: "square.split.2x1", .table: "tablecells", .presentation: "rectangle.on.rectangle",
        .report: "doc.richtext", .extract: "square.and.arrow.down.on.square", .letter: "envelope"]

    /// Buttons of the chat: an unavailable action carries its reason (and the link to Settings when the environment is missing).
    /// The presentation asks its questions first: `askPresentation` opens the form.
    func quickActions(folder: String, officeReady: Bool? = nil, askPresentation: @escaping () -> Void) -> [QuickAction] {
        FilesAction.allCases.map { a in
            var q = QuickAction(title: a.title, icon: Self.icons[a] ?? "sparkles") { [self] in
                if a == .presentation { askPresentation() } else { run(a, folder: folder, officeReady: officeReady) }
            }
            switch availability(of: a, folder: folder, officeReady: officeReady) {
            case .available: break
            case .needsOffice(let why): q.blocked = why; q.needsSettings = true
            case .unavailable(let why): q.blocked = why
            }
            return q
        }
    }

    nonisolated static func day(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day().dateSeparator(.dash))
    }
}
