import Foundation
import Testing
@testable import TrackTasksCore

@Suite("ChiefGuard")
struct ChiefGuardTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    struct Broken: Error {}

    func errand(limit: Double? = nil) -> ChiefErrand {
        ChiefErrand(message: .init(id: "m1", text: "Сделай вход", typed: true), projects: ["/p/a"], criterion: "вход работает",
                    limit: limit, session: nil, now: now)
    }
    func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-chief-guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func beforeNotWrittenMeansNotDone() async throws {
        var ran = false
        await #expect(throws: ChiefRefusal.self) {
            try await ChiefGuard.run(.merge, stop: ChiefStop(), errand: errand(), action: "job=1", now: { now },
                                     write: { _ in throw Broken() }) { ran = true }
        }
        #expect(!ran)
    }

    @Test func beforeAndAfterAreWrittenAndCleaned() async throws {
        let url = try temp().appendingPathComponent("j.jsonl"), j = ChiefJournal(url: url)
        let token = "sk-ant-" + String(repeating: "a1B2", count: 8)
        try await ChiefGuard.run(.createTask, stop: ChiefStop(), errand: errand(), action: "title=\(token)", now: { now },
                                 write: { try j.append($0) }) {}
        await #expect(throws: Broken.self) {
            try await ChiefGuard.run(.push, stop: ChiefStop(), errand: errand(), action: "", now: { now }, write: { try j.append($0) }) { throw Broken() }
        }
        let lines = ChiefJournal.load(url)
        #expect(lines.map(\.phase) == [.before, .after, .before, .after])
        #expect(lines[1].result == "выполнено" && lines[3].result?.hasPrefix("не выполнено") == true)
        #expect(!lines[0].action.contains(token) && lines[0].basis.contains("Сделай вход") && lines[0].goal == "вход работает")
        #expect(lines[2].undo.contains("force-push"))
    }

    /// A secret on the edge of the cut is cleaned whole, not left half-recognised.
    @Test func secretOnTheCutIsCleaned() throws {
        let token = "sk-ant-" + String(repeating: "a1B2", count: 8)
        let call = try ChiefCall(.createTask, JSONSerialization.data(withJSONObject: ["errand": "e", "project": "p",
                                                                                       "title": String(repeating: "x", count: 290) + token]))
        #expect(!call.summary.contains("sk-ant") && call.summary.contains(Redactor.mark), "\(call.summary)")
        let e = ChiefErrand(message: .init(id: "m1", text: String(repeating: "y", count: 190) + token, typed: true), projects: ["/p/a"],
                            criterion: "", limit: nil, session: nil, now: now)
        let basis = ChiefJournal.basis(e)
        #expect(!basis.contains("sk-ant") && basis.contains(Redactor.mark), "\(basis)")
    }

    @Test func afterNotWrittenIsReported() async throws {
        var lost: [String] = []
        try await ChiefGuard.run(.createTask, stop: ChiefStop(), errand: errand(), action: "", now: { now },
                                 write: { if $0.phase == .after { throw Broken() } }, lost: { lost.append($0) }) {}
        #expect(lost.count == 1 && lost[0].contains("create_task") && lost[0].contains("выполнено"))
    }

    @Test func stopHoldsEveryChangingToolAlsoAfterRestart() async throws {
        let url = try temp().appendingPathComponent("stop.json")
        try ChiefStop(stopped: true, at: now).save(url)
        // A restart: only the file.
        let stop = ChiefStop.load(url)
        #expect(stop.stopped)
        for tool in ChiefTools.Name.allCases {
            var ran = false, written = false
            do {
                try await ChiefGuard.run(tool, stop: stop, errand: errand(), action: "", now: { now }, write: { _ in written = true }) { ran = true }
            } catch {}
            #expect(ran == tool.readOnly && !written, "\(tool.rawValue)")
        }
        // Unreadable counts as stopped; no file — not stopped.
        try Data("{".utf8).write(to: url)
        #expect(ChiefStop.load(url).stopped)
        #expect(!ChiefStop.load(url.deletingLastPathComponent().appendingPathComponent("none.json")).stopped)
    }

    @Test func limitStopsNewRunsAndUnknownIsNotZero() async throws {
        var e = errand(limit: 1)
        e.ownCost.add(0.4)
        #expect(ChiefGuard.limitProblem(e) == nil)
        e.jobCosts[UUID()] = AgentCost(usd: 0, unknown: true)
        #expect(ChiefGuard.limitProblem(e)?.contains("≥ $0.40") == true)
        #expect(ChiefCards.card(e).costUnknown)
        var ran = false
        for tool in ChiefTools.Name.allCases where ChiefGuard.startsRun(tool) {
            await #expect(throws: ChiefRefusal.self) {
                try await ChiefGuard.run(tool, stop: ChiefStop(), errand: e, action: "", now: { now }, write: { _ in }) { ran = true }
            }
        }
        #expect(!ran && ChiefGuard.startsRun(.leadTask))
        // Not a new run: allowed.
        try await ChiefGuard.run(.replyAgent, stop: ChiefStop(), errand: e, action: "", now: { now }, write: { _ in }) { ran = true }
        #expect(ran)
        var over = errand(limit: 1)
        over.ownCost.add(1.2)
        #expect(ChiefGuard.limitProblem(over)?.hasPrefix("исчерпан") == true)
        if case .askHuman(let r) = ChiefEngine.step(e, [:]) { #expect(r.kind == .costUnknown) } else { Issue.record("лимит не спросил человека") }
    }
}
