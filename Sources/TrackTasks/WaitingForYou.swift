import SwiftUI
import TrackTasksCore

extension JobQueue {
    struct Waiting {
        let job: Job
        let guide: JobGuide
        let need: JobGuide.Need
    }

    /// The card of a job: a follow-up is shown in its task's.
    func cardJob(_ job: Job) -> Job { self.job(job.parentID) ?? job }

    /// Cards that wait for the person, most urgent first.
    var waitingForYou: [Waiting] {
        let all = jobs.compactMap { j -> Waiting? in
            guard cardJob(j) === j else { return nil }
            let g = brief(j)
            return g.need.map { Waiting(job: j, guide: g, need: $0) }
        }
        return JobGuide.Need.allCases.flatMap { n in all.filter { $0.need == n } }
    }

    /// A request answered right in «Ждёт тебя»: cards of the person's answers, in the order of `JobGuide.Need`.
    struct Ask: Identifiable {
        enum Kind { case permission(run: Job, request: PermissionRequest), questions, plan }
        let waiting: Waiting
        let kind: Kind
        enum Tag { case permission, questions, plan }
        var tag: Tag {
            switch kind { case .permission: .permission; case .questions: .questions; case .plan: .plan }
        }
        var card: Job { waiting.job }
        var id: String {
            switch kind {
            case .permission(_, let r): "perm-\(r.id)"
            case .questions: "questions-\(card.id)"
            case .plan: "plan-\(card.id)"
            }
        }
    }

    /// Requests of a card and of its running follow-ups (review, fix), the card's own first.
    func permissionRequests(_ card: Job) -> [(run: Job, request: PermissionRequest)] {
        let runs = [card] + jobs.filter { $0.parentID == card.id && $0.isActive }
        return runs.flatMap { run in run.permissions.map { (run: run, request: $0) } }
    }

    /// Answerable requests of the waiting cards; new ones go below in their group.
    func asks(_ items: [Waiting]) -> [Ask] {
        items.flatMap { w -> [Ask] in
            switch w.need {
            case .permission: permissionRequests(w.job).map { Ask(waiting: w, kind: .permission(run: $0.run, request: $0.request)) }
            case .questions: [Ask(waiting: w, kind: .questions)]
            case .plan: [Ask(waiting: w, kind: .plan)]
            default: []
            }
        }
    }

    /// The only request of the screen with the main button and its shortcut.
    /// The one that has it stays while it is asked: a new request doesn't take the button from a card being answered.
    static func prominentAsk(_ asks: [Ask], keeping: String? = nil) -> String? {
        if let keeping, asks.contains(where: { $0.id == keeping }) { return keeping }
        return asks.first?.id
    }

    /// The row of the card has no main button for what the block above already answers.
    static func covered(_ asks: [Ask], _ job: Job, _ tag: Ask.Tag) -> Bool {
        asks.contains { $0.card === job && $0.tag == tag }
    }

    /// Requests that weren't there before: only they unfold the block.
    static func arrived(_ old: [String], _ new: [String]) -> Bool { !Set(new).subtracting(old).isEmpty }

    /// How a job looks in a list: without the planner and the buttons.
    func brief(_ job: Job) -> JobGuide { JobGuide.of(facts(job, brief: true)) }
}

extension Store {
    /// Opens the queue at the job's card; only the queue when it isn't there.
    func showJob(_ job: Job) {
        mode = .work
        focusJob = jobs.job(job.id).map { jobs.cardJob($0).id }
        selectedID = Store.queueID
    }
}

/// Comments «Доработать» of plans, by job: the same in «Ждёт тебя» and in the queue row.
@MainActor @Observable final class PlanDrafts {
    static let shared = PlanDrafts()
    struct Entry: Equatable { var reworking = false; var comment = "" }
    private var entries: [UUID: Entry] = [:]

    subscript(id: UUID) -> Entry {
        get { entries[id] ?? Entry() }
        set { entries[id] = newValue == Entry() ? nil : newValue }
    }
}

/// «Ждёт тебя» over the queue: answers to the agent right here; the rest are links to the card.
struct WaitingForYouView: View {
    @Environment(Store.self) private var store
    @AppStorage("waitingForYouOpen") private var open = true
    @State private var keep: String?

    var body: some View {
        let items = store.jobs.waitingForYou
        let asks = store.jobs.asks(items)
        let main = JobQueue.prominentAsk(asks, keeping: keep)
        Group {
            if !items.isEmpty {
                DisclosureGroup(isExpanded: $open) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(JobGuide.Need.allCases) { n in
                            let group = items.filter { $0.need == n }
                            if !group.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("\(n.title) · \(group.count)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    ForEach(group, id: \.job.id) { w in
                                        row(w)
                                        ForEach(asks.filter { $0.card === w.job }) { AskCard(ask: $0, main: main, foldPlan: true) }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.top, 6)
                } label: {
                    Label("Ждёт тебя · \(items.count)", systemImage: "hand.raised.fill").font(.headline).foregroundStyle(.orange)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassEffect(.regular.tint(.orange.opacity(0.10)), in: .rect(cornerRadius: 16))
            }
        }
        // A new request opens the folded block.
        .onChange(of: asks.map(\.id)) { old, new in
            if JobQueue.arrived(old, new) { open = true }
        }
        .onChange(of: main, initial: true) { keep = main }
    }

    private func row(_ w: JobQueue.Waiting) -> some View {
        Button { store.showJob(w.job) } label: {
            HStack(spacing: 8) {
                Text(w.job.title).lineLimit(1)
                Text("\(w.job.projectName) · \(w.guide.status)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Показать карточку задачи")
    }
}

/// The card that answers a request: the same buttons and actions as in the queue row.
struct AskCard: View {
    @Environment(Store.self) private var store
    let ask: JobQueue.Ask
    /// Id of the request with the main button.
    let main: String?
    /// Plans: folded in the block over the queue, absent on «Сегодня».
    var foldPlan = false
    var showPlan = true

    var body: some View {
        switch ask.kind {
        case .permission(let run, let r):
            PermissionCard(request: r, context: run === ask.card ? nil : store.jobs.kindTitle(run.kind),
                           agent: store.jobs.agentTitle(run), prominent: ask.id == main) { allow, always in
                store.jobs.answer(run, r, allow: allow, always: always)
            }
        case .questions:
            JobQuestionsCard(job: ask.card)
        case .plan:
            PlanApprovalCard(job: ask.card, showPlan: showPlan, foldPlan: foldPlan, prominent: ask.id == main)
        }
    }
}

/// Number of cards that wait for the person.
struct WaitingBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Label("\(count)", systemImage: "hand.raised.fill")
                .labelStyle(CompactLabel())
                .font(.caption.monospacedDigit())
                .foregroundStyle(.orange)
                .help("Ждёт тебя: \(count)")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Ждёт тебя: \(count)")
        }
    }
}
