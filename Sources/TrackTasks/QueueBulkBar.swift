import SwiftUI

/// Actions over the whole queue: review / fix / merge / resolve / allow / retry / cancel.
/// Each button shows how many jobs it touches and hides when there's nothing to do.
/// With the Queue filter on, counts and actions take only the chosen projects; a merge already going is shown always.
struct QueueBulkBar: View {
    @Environment(Store.self) private var store
    @State private var confirmAllow = false
    @State private var confirmCancel = false
    @State private var confirmMerge = false
    @State private var confirmRestart = false
    /// What a dialog does, fixed when it opens.
    @State private var allowing: [(job: Job, request: PermissionRequest)] = []
    @State private var cancelling: [Job] = []
    @State private var mergingJobs: [Job] = []
    @State private var restarting: (unfinished: [Job], all: [Job]) = ([], [])
    @State private var scope = ""

    var body: some View {
        let q = store.jobs
        let reviewable = q.shown(q.reviewable), fixable = q.shown(q.fixable), mergeable = q.shown(q.mergeable)
        let resolvable = q.shown(q.resolvable), retryable = q.shown(q.retryable)
        let review = reviewable.count, fix = fixable.count, merge = mergeable.count
        let resolve = resolvable.count, main = q.shown(q.mainConflicts), allow = requests.count
        let retry = retryable.count, pending = q.shown(q.pendingJobs).count
        let merging = q.mergeBatch != nil
        let blocked = q.notMergeable.filter { q.shown($0.job) }
        let restartAll = q.shown(q.restartable(includingDone: true)).count
        let counts: [Int] = [restartAll, review, fix, merge, resolve, main.count, allow, retry, pending, blocked.count]
        if counts.contains(where: { $0 > 0 }) || merging || q.lastMergeBatch != nil {
            if !blocked.isEmpty { NotMergeableList(items: blocked) }
            FlowLayout(spacing: 8) {
                if allow > 0 {
                    button("Разрешить все", allow, "checkmark.shield", .green) {
                        allowing = requests
                        scope = scopeNote
                        confirmAllow = true
                    }
                        .help("Разрешить все команды, которые Claude сейчас спрашивает (один раз, не «всегда»)")
                }
                if review > 0 {
                    button("Ревью все", review, "text.magnifyingglass", .blue) { q.reviewAll(reviewable) }
                        .help("Код-ревью всех выполненных задач без ревью")
                }
                if fix > 0 {
                    button("Исправить все", fix, "wrench.and.screwdriver", .orange) { q.fixAll(fixable) }
                        .help("Исправить замечания ревью во всех задачах с вердиктом «ПРАВКИ»")
                }
                if merge == 0, !merging, !blocked.isEmpty {
                    button("Слить все · 0 из \(blocked.count)", 0, "arrow.triangle.merge", .gray) {}
                        .disabled(true)
                }
                if merge > 0 || merging {
                    button(q.mergeBatch.map { "Сливаю \(min($0.done + 1, $0.total)) из \($0.total)" } ?? "Слить все", merging ? 0 : merge, "arrow.triangle.merge", .purple, prominent: true) {
                        mergingJobs = mergeable
                        scope = scopeNote
                        confirmMerge = true
                    }
                        .disabled(merging)
                        .help("Слить готовые ветки по очереди, начиная со старых: каждая проверяется вместе с основной веткой. Ветки с непоправленным ревью, красной проверкой и конфликтом пропускаются")
                }
                if merging {
                    button("Остановить", 0, "stop.fill", .gray) { q.stopMergeAll() }
                        .help("Прервать проверку и не начинать следующие ветки")
                }
                if let last = q.lastMergeBatch, !merging {
                    button("Слито \(last.merged) из \(last.total)", 0, "xmark", .gray) { q.lastMergeBatch = nil }
                        .help(last.summary)
                }
                if resolve > 0 {
                    button("Разрешить конфликты", resolve, "arrow.triangle.branch", .red) { q.resolveAll(resolvable) }
                        .help("Агент вливает основную ветку в каждую конфликтную ветку (в её worktree) и разрешает конфликт. Потом — «Слить все»")
                }
                ForEach(q.canResolveMain ? main : []) { j in
                    button("Конфликты в основной папке: \(j.projectName)", 0, "exclamationmark.triangle", .red) { q.resolveMain(j) }
                        .help("В основной папке проекта висят неразрешённые конфликты — git не даёт сливать. Агент разрешит их")
                }
                if retry > 0 {
                    button("Повторить упавшие", retry, "arrow.clockwise", .gray) { q.retryAll(retryable) }
                }
                if restartAll > 0 {
                    button("Перезапустить все", restartAll, "arrow.clockwise.circle", .gray) {
                        restarting = (q.shown(q.restartable(includingDone: false)), q.shown(q.restartable(includingDone: true)))
                        scope = scopeNote
                        confirmRestart = true
                    }
                        .help("Снова поставить в очередь все её задачи. Идущие, ожидающие и с неслитой веткой не трогаются")
                }
                if pending > 0 {
                    button("Отменить ожидающие", pending, "xmark.circle", .gray) {
                        cancelling = q.shown(q.pendingJobs)
                        scope = scopeNote
                        confirmCancel = true
                    }
                }
            }
            .confirmationDialog("Разрешить \(allowing.count) запрос(ов) Claude?", isPresented: $confirmAllow) {
                Button("Разрешить все") { q.allowAll(only: Set(allowing.map(\.request.id))) }
            } message: {
                Text(allowList + scope)
            }
            .confirmationDialog("Отменить \(cancelling.count) ожидающих задач?", isPresented: $confirmCancel) {
                Button("Отменить", role: .destructive) { q.cancelPending(only: Set(cancelling.map(\.id))) }
            } message: {
                Text(list(cancelling) + scope)
            }
            .confirmationDialog("Перезапустить задачи очереди?", isPresented: $confirmRestart) {
                let (unfinished, all) = restarting
                if !unfinished.isEmpty {
                    Button("Только незавершённые · \(unfinished.count)") { q.restart(includingDone: false, only: Set(unfinished.map(\.id))) }
                }
                if all.count > unfinished.count {
                    Button("Все, и выполненные · \(all.count)", role: .destructive) { q.restart(includingDone: true, only: Set(all.map(\.id))) }
                }
            } message: {
                Text(list(restarting.all)
                     + "\n\nНезавершённые — упавшие и отменённые. Выполненные пойдут заново с нуля и снова потратят лимит. Задачи с неслитой веткой, открытым PR и уже стоящие в очереди пропускаются." + scope)
            }
            .confirmationDialog("Слить \(mergingJobs.count) веток в основные ветки проектов?", isPresented: $confirmMerge) {
                Button("Слить все") { let ids = Set(mergingJobs.map(\.id)); Task { await q.mergeAll(only: ids) } }
            } message: {
                Text(mergeText + scope)
            }
        }
    }

    /// Permission requests of the jobs the filter shows.
    private var requests: [(job: Job, request: PermissionRequest)] {
        store.jobs.shown(store.jobs.jobs).flatMap { j in j.permissions.map { (j, $0) } }
    }

    /// Names the chosen projects when the filter is on: the action doesn't touch the others.
    private var scopeNote: String {
        let q = store.jobs
        guard !q.projectFilter.isEmpty else { return "" }
        let names = QueueFilter.options([], selected: q.projectFilter) { id in store.project(id).map { ($0.displayName, $0.category) } }.map(\.name)
        return "\n\nТолько проекты фильтра: \(names.joined(separator: ", ")). Задачи других проектов не трогаются."
    }

    private func list(_ jobs: [Job]) -> String {
        jobs.map { "• \($0.projectName): \($0.title)" }.prefix(12).joined(separator: "\n") + (jobs.count > 12 ? "\n… ещё \(jobs.count - 12)" : "")
    }

    private var mergeText: String {
        list(mergingJobs) + "\n\nПо очереди, каждая — с проверкой вместе с основной веткой. Ветки, которые меняют файлы с незакоммиченными правками в основной папке, пропускаются: сначала закоммить их. Ветки с конфликтом останутся — для них «Разрешить конфликты»."
    }

    private var allowList: String {
        let items = allowing.map { "• \($0.job.projectName): \($0.request.title)" }
        return items.prefix(12).joined(separator: "\n") + (items.count > 12 ? "\n… ещё \(items.count - 12)" : "")
            + "\n\nПроверь список: это команды, которые Claude выполнит в твоих проектах."
    }

    private func button(_ title: String, _ n: Int, _ icon: String, _ color: Color, prominent: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(n > 0 ? "\(title) · \(n)" : title, systemImage: icon)
                .monospacedDigit()
                .foregroundStyle(prominent ? .white : color)
        }
        .buttonStyle(prominent ? AnyPrimitiveButtonStyle(.glassProminent) : AnyPrimitiveButtonStyle(.glass))
        .tint(prominent ? color : nil)
        .fixedSize()
    }
}

/// Why «Слить все» doesn't take a branch.
struct NotMergeableList: View {
    let items: [(job: Job, why: String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(items.prefix(6), id: \.job.id) { b in
                Text("Не готова к слиянию: \(b.job.projectName) · \(b.job.title) — \(b.why)").lineLimit(1)
            }
            if items.count > 6 { Text("… ещё \(items.count - 6)") }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

/// Type-erased button style so one helper can pick glass or glassProminent.
struct AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: PrimitiveButtonStyle>(_ s: S) { make = { AnyView(s.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}
