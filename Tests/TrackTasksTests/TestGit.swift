import Foundation

/// `git init` with this template is a repository with an author and no signing: three `git config` calls less per test.
enum TestGit {
    private static let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-git-template-\(getpid())")
    static let template: String = {
        let d = dir
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try! "[user]\n\tname = t\n\temail = t@t\n[commit]\n\tgpgsign = false\n".write(to: d.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        atexit { try? FileManager.default.removeItem(at: TestGit.dir) }
        return "--template=" + d.path
    }()
}
