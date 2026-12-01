import Foundation
import Testing
@testable import TrackTasksCore

@Suite("ChiefTrust")
struct ChiefTrustTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let p = "/projects/a"

    func on() -> ChiefTrust {
        var t = ChiefTrust()
        let ok = t.enable(p, name: "A", typed: " A ", verify: "swift test", now: now)
        #expect(ok)
        return t
    }
    func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("chief-trust.json")
    }

    @Test func everyoneByDefaultButTheDisabled() {
        let fresh = ChiefTrust()
        #expect(fresh.isTrusted(p, now: now) && fresh.isTrusted("/projects/b", now: now))
        var t = fresh
        t.disable(p + "/")
        #expect(!t.isTrusted(p, now: now) && t.isTrusted("/projects/b", now: now))
        let back = t.enable(p, name: "A", typed: "A", verify: "swift test", now: now)
        #expect(back && t.isTrusted(p, now: now) && t.mayMerge(p, verify: "swift test", now: now))
    }

    @Test func nameAndVerifyAreRequired() {
        var t = ChiefTrust()
        t.disable(p)
        let wrong = t.enable(p, name: "A", typed: "B", verify: "v", now: now)
        let empty = t.enable(p, name: "", typed: "", verify: "v", now: now)
        let noCheck = t.enable(p, name: "A", typed: "A", verify: "", now: now)
        #expect(!wrong && !empty && !noCheck && t.grants.isEmpty && !t.isTrusted(p, now: now))
    }

    @Test func firstSightRemembersTheCheck() {
        var t = ChiefTrust()
        // Not remembered yet: trusted, but no merge.
        #expect(t.isTrusted(p, now: now) && !t.mayMerge(p, verify: "swift test", now: now))
        let empty = t.remember(p, verify: "", now: now)
        let first = t.remember(p, verify: "swift test", now: now)
        let again = t.remember(p, verify: "true", now: now)
        #expect(!empty && first && !again)
        #expect(t.mayMerge(p, verify: "swift test", now: now))
        // A changed check takes the merge away until the person confirms it.
        #expect(!t.mayMerge(p, verify: "true", now: now) && !t.mayMerge(p, verify: "", now: now) && t.isTrusted(p, now: now))
        let ok = t.enable(p, name: "A", typed: "A", verify: "true", now: now)
        #expect(ok && t.mayMerge(p, verify: "true", now: now) && !t.mayMerge(p, verify: "swift test", now: now))
        // A disabled project isn't remembered.
        t.disable(p)
        let off = t.remember(p, verify: "true", now: now)
        #expect(!off && !t.mayMerge(p, verify: "true", now: now))
    }

    @Test func changedVerifyTakesTheMergeAway() {
        #expect(on().mayMerge(p, verify: "swift test", now: now))
        #expect(!on().mayMerge(p, verify: "true", now: now) && !on().mayMerge(p, verify: "", now: now))
        #expect(on().isTrusted(p, now: now))
    }

    @Test func revoked() {
        var t = on()
        t.disable(p)
        #expect(!t.isTrusted(p, now: now) && !t.mayMerge(p, verify: "swift test", now: now))
    }

    @Test func futureDateAndUnknownVersionAreNotTrusted() {
        #expect(!on().mayMerge(p, verify: "swift test", now: now.addingTimeInterval(-1)))
        var t = on()
        t.version = 3
        #expect(!t.isTrusted(p, now: now) && !t.isTrusted("/projects/b", now: now) && !t.mayMerge(p, verify: "swift test", now: now))
        // Nothing can be turned on or remembered in a file that isn't understood.
        let ok = t.enable("/projects/b", name: "B", typed: "B", verify: "v", now: now)
        let seen = t.remember("/projects/b", verify: "v", now: now)
        #expect(!ok && !seen && !t.isTrusted("/projects/b", now: now))
    }

    @Test func savedAndRead() throws {
        let url = try temp()
        let missing = ChiefTrust.load(url)
        #expect(missing.problem == nil && missing.trust.grants.isEmpty && missing.trust.isTrusted(p, now: now))
        var t = on()
        t.disable("/projects/b")
        try t.save(url)
        let r = ChiefTrust.load(url)
        #expect(r.trust == t && r.problem == nil && !r.trust.isTrusted("/projects/b", now: now))
    }

    @Test func theOldFileKeepsItsProjects() throws {
        let url = try temp()
        try Data(#"{"version":1,"grants":{"/projects/a":{"startedAt":1000,"verify":"swift test"}}}"#.utf8).write(to: url)
        let r = ChiefTrust.load(url)
        #expect(r.problem == nil && r.trust.isValid)
        #expect(r.trust.isTrusted(p, now: now) && r.trust.mayMerge(p, verify: "swift test", now: now))
        #expect(r.trust.isTrusted("/projects/b", now: now) && r.trust.disabled.isEmpty)
    }

    @Test func brokenFileTrustsNobody() throws {
        for text in ["{", "[]", "", #"{"version":1,"grants":{"/projects/a":{"startedAt":1}}}"#, #"{"version":9}"#] {
            let url = try temp()
            try Data(text.utf8).write(to: url)
            let r = ChiefTrust.load(url)
            #expect(r.trust.grants.isEmpty && r.problem != nil && !r.trust.isTrusted(p, now: now) && !r.trust.isTrusted("/projects/b", now: now))
            // The broken text is kept (moved aside or left as is), and the next start trusts nobody either.
            let dir = url.deletingLastPathComponent()
            let kept = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .contains { (try? Data(contentsOf: $0)) == Data(text.utf8) }
            #expect(kept)
            let next = ChiefTrust.load(url)
            #expect(next.problem != nil && !next.trust.isTrusted(p, now: now))
        }
    }

    @Test func unreadableFileTrustsNobody() throws {
        let url = try temp()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let r = ChiefTrust.load(url)
        #expect(r.trust.grants.isEmpty && r.problem != nil && !r.trust.isTrusted(p, now: now))
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue)
        #expect(throws: (any Error).self) { try ChiefTrust.nobody.save(url) }
    }
}
