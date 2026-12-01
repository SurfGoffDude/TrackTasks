import Foundation
import TrackTasksCore

/// The one dialogue of «Главный» for the whole app: the same session whatever project is open, and after a restart
/// the last chat of its own history folder.
@MainActor
final class ChiefChat {
    let session: ClaudeSession
    /// A project as `list_projects` names it.
    struct Hint: Equatable, Sendable {
        var name: String
        var path: String
    }

    /// The project open in the window: only a hint in each message.
    var project: Hint?

    init(historyRoot: URL = ChatHistory.chiefRoot, cwd: URL = ClaudeOptions.chiefHome, executable: String? = nil,
         makeProcess: @escaping @MainActor () -> ClaudeProcess = { ClaudeProcess() },
         channel: @escaping @MainActor () -> ChiefChannel) {
        session = ClaudeSession(cwd: cwd, title: "Главный", systemPrompt: ChiefPrompt.system, historyRoot: historyRoot,
                                profile: .chief, start: .last, executable: executable, makeProcess: makeProcess)
        session.chiefChannel = channel
        session.chiefHint = { [weak self] in self?.project }
        // The turn counts toward the limit of the errands that hold its message.
        session.onChiefCost = { cost, id in ChiefErrandStore.shared.addTurnCost(cost, message: id) }
    }

    /// A message the person sent in this dialogue: what `errand_start` may take as theirs. The text is what they typed
    /// or the button they pressed, never the prompt around it.
    func message(_ id: String) -> ChiefErrand.Message? {
        guard let m = session.messages.last(where: { $0.role == .user && $0.local != true && $0.id.uuidString == id }) else { return nil }
        // A button (quick action, card) shows its label and sends a prompt of the app: not typed by the person.
        return ChiefErrand.Message(id: id, text: m.text, typed: m.prompt == nil)
    }

    /// A quick action: its label is shown, the old chat's prompt goes wrapped for the tools. Not typed by the person.
    func ask(_ prompt: String, label: String, model: ClaudeModel = .current) {
        session.send(ChiefPrompt.action(prompt, project: project), display: label, model: model)
    }

    /// A button of a question card. Stale — the question or the errand changed since it was shown — does nothing.
    @discardableResult
    func answer(_ ask: ChiefCards.Ask, _ choice: ChiefCards.Choice, errands: ChiefErrandStore) -> Bool {
        guard ChiefCards.isCurrent(ask, in: errands.errands.list), ask.choices.contains(choice) else { return false }
        switch ask.kind {
        case .question:
            guard !session.isRunning else { return false }
            session.send(ChiefCards.prompt(ask, choice), display: choice.title)
        case .outcome(let action, _):
            do { try errands.resolve(action, happened: choice == .happened) } catch { return false }
        }
        return true
    }
}
