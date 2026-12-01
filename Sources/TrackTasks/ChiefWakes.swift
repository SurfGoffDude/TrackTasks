import Foundation
import TrackTasksCore

/// Wakes «Главный» when the queue changes in a way its errands care about: a turn with `--resume` and a short
/// summary of facts, no message of the person. No polling: only the queue's changes (`pump`, questions, permissions,
/// parking by the autopilot) and the end of a turn start a look.
@MainActor
final class ChiefWakes {
    struct Done: Sendable {
        var session: String?
        var cost: Double?
    }
    typealias Runner = @MainActor (ChiefWakePlan.Turn) async -> Done

    private let queue: JobQueue
    private let errands: ChiefErrandStore
    private let hold: @MainActor () -> ChiefWaker.Hold?
    private let now: () -> Date
    private let run: Runner
    private let notify: @MainActor (ChiefWakePlan.Notice) -> Void
    /// «Стоп всё»: nobody is woken.
    private let stopped: @MainActor () -> Bool
    /// Ends the turn that runs now.
    var cancelTurn: (@MainActor () -> Void)? { turn.stop }
    private let turn: TurnBox
    private(set) var waker = ChiefWaker()
    private var timer: Timer?
    /// Messages of the turns, by id: what the chat may show. Never the person's (`typed` false).
    private(set) var wakeMessages: [ChiefErrand.Message] = []

    init(queue: JobQueue, errands: ChiefErrandStore,
         hold: @escaping @MainActor () -> ChiefWaker.Hold?, now: @escaping () -> Date = { Date() },
         run: @escaping Runner, notify: @escaping @MainActor (ChiefWakePlan.Notice) -> Void,
         stopped: @escaping @MainActor () -> Bool = { false }, turn: TurnBox? = nil) {
        self.stopped = stopped
        self.turn = turn ?? TurnBox()
        self.queue = queue
        self.errands = errands
        self.hold = hold
        self.now = now
        self.run = run
        self.notify = notify
    }

    /// Also after a restart: open errands are looked at once, as if something had happened.
    func start() {
        errands.onQueueChange = { [weak self] in self?.event() }
        DevServers.shared.onEvent = { [weak self] in self?.event() }
        event()
    }

    func stop() {
        errands.onQueueChange = nil
        DevServers.shared.onEvent = nil
        timer?.invalidate()
        timer = nil
    }

    func event() {
        // Nothing open — nothing to look at, and no timer.
        guard !stopped(), errands.errands.list.contains(where: \.state.isOpen) else { return }
        waker.event(now())
        decide()
    }

    /// Also what the timer calls.
    func decide() {
        timer?.invalidate()
        timer = nil
        switch waker.decide(now(), hold: hold()) {
        case .none: break
        case .at(let d): schedule(d)
        case .held(_, let retry): schedule(retry)
        case .review:
            // Only at launch: the queue doesn't know its runs yet.
            guard queue.isReady else { return schedule(now().addingTimeInterval(ChiefWaker.pause)) }
            waker.take()
            review()
        }
    }

    private func schedule(_ d: Date) {
        timer = Timer.scheduledTimer(withTimeInterval: max(0.05, d.timeIntervalSince(now())), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.decide() }
        }
    }

    private func review() {
        guard !stopped() else { return }
        let before = errands.errands.list
        let plan = ChiefWakePlan.plan(before: before, steps: errands.review(queue))
        plan.notices.forEach(notify)
        // One turn at a time: the others are looked at again when it ends.
        guard let turn = plan.turns.first else { return }
        do {
            for (id, r) in zip(turn.errands, turn.reasons) { try errands.noteWake(id, r) }
        } catch {
            // Not counted = must not run: it could repeat forever.
            return
        }
        let message = ChiefWakePlan.message(turn, id: "wake-" + UUID().uuidString)
        wakeMessages = Array((wakeMessages + [message]).suffix(50))
        waker.began()
        Task { @MainActor in
            let d = await run(turn)
            finish(turn, d)
        }
    }

    private func finish(_ turn: ChiefWakePlan.Turn, _ d: Done) {
        for id in turn.errands {
            errands.addCost(id, d.cost)
            if let s = d.session, errands.errands[id]?.session != s { try? errands.setSession(id, s) }
        }
        waker.ended(now())
        decide()
    }
}

extension ChiefWakes {
    /// What keeps a wake-up for later: the same as keeps the queue.
    static func hold(_ queue: JobQueue) -> ChiefWaker.Hold? {
        if queue.paused { return .paused }
        return queue.limitHold.map { .limit($0) }
    }

    /// A turn of «Главный» without the person: not a chat message, so not in «Мои».
    static func options(_ turn: ChiefWakePlan.Turn, channel: ChiefChannel, model: String) throws -> ClaudeOptions {
        var o = try ClaudeOptions.chief(prompt: turn.prompt, systemPrompt: ChiefPrompt.system, model: model,
                                        resume: turn.session, channel: channel)
        o.fromChat = false
        return o
    }

    /// The app's own: `ClaudeProcess` with the tool channel. The person's messages are those the errands keep.
    static func live(_ store: Store) -> ChiefWakes {
        let errands = ChiefErrandStore.shared, queue = store.jobs
        let host = store.chiefHost
        let box = TurnBox()
        return ChiefWakes(queue: queue, errands: errands, hold: { hold(queue) }, run: { turn in
            await withCheckedContinuation { (c: CheckedContinuation<Done, Never>) in
                let p = ClaudeProcess()
                box.stop = { [weak p] in p?.stop() }
                p.onExit = { s in
                    Spend.shared.add(s, project: "Главный", kind: "Главный")
                    c.resume(returning: Done(session: s.sessionID, cost: s.costUSD))
                    // The process keeps itself until it ends.
                    p.onExit = nil
                }
                do {
                    try p.start(options(turn, channel: host.channel, model: ClaudeModel.current.alias))
                } catch {
                    for id in turn.errands { errands.note(id, "Не удалось разбудить: \(error.localizedDescription)") }
                    p.onExit = nil
                    c.resume(returning: Done(session: nil, cost: 0))
                }
            }
        }, notify: { n in
            switch n {
            case .done(let id, let title):
                Notifier.shared.post(title: "«Главный»: готово", body: title, id: "chief-\(id.uuidString)")
            case .human(let id, let title, let why):
                Notifier.shared.post(title: "«Главный»: нужен человек", body: "\(title): \(why)", id: "chief-\(id.uuidString)")
            }
        }, stopped: { ChiefStopStore.shared.stopped }, turn: box)
    }

    /// The process of the running turn, as the runner knows it.
    @MainActor final class TurnBox {
        var stop: (@MainActor () -> Void)?
        init() {}
    }
}
