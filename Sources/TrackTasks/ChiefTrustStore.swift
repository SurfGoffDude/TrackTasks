import Foundation
import TrackTasksCore

/// Trust of the projects on disk: everyone by default, only the window (`ChiefTrustSheet`) turns it off and on again.
@Observable @MainActor
final class ChiefTrustStore {
    static let shared = ChiefTrustStore()
    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrackTasks/chief-trust.json")
    }

    private(set) var trust: ChiefTrust
    @ObservationIgnored var onChange: (() -> Void)?

    private init() {
        let r = ChiefTrust.load(Self.url)
        trust = r.trust
        if let p = r.problem { StorageIssues.shared.report(p) }
    }

    func grant(_ project: URL) -> ChiefTrust.Grant? { trust.grant(project.path, now: Date()) }
    func isTrusted(_ project: URL) -> Bool { trust.isTrusted(project.path, now: Date()) }

    /// The first sight of a project: its `verify` is remembered. Called after every scan.
    func remember(_ projects: [Project]) {
        var next = trust, now = Date()
        var changed = false
        for p in projects where next.remember(p.url.path, verify: p.verify, now: now) { changed = true }
        guard changed else { return }
        do { try next.save(Self.url) } catch {
            // Not remembered = no merge without the person; tried again at the next scan.
            StorageIssues.shared.report("Доверие «Главному»: файл не записан: \(error.localizedDescription)")
            return
        }
        trust = next
        onChange?()
    }

    /// `shown` — the check the person saw in the window. Returns an error text; on only after the file is written.
    func enable(_ project: Project, typed: String, shown: String) -> String? {
        let verify = MergeRunner.command(project.url)
        if verify.isEmpty { return "Доверию нужна проверка: задай verify в about.md" }
        guard verify == shown else { return "verify в about.md изменилась — открой окно ещё раз" }
        if !trust.isValid { return "Файл доверия не прочитан: удали \(Self.url.lastPathComponent), чтобы вернуть доверие по умолчанию" }
        var next = trust
        guard next.enable(project.url.path, name: project.displayName, typed: typed, verify: verify, now: Date()) else {
            return "Имя проекта не совпадает"
        }
        do { try next.save(Self.url) } catch { return "Не удалось сохранить: \(error.localizedDescription)" }
        trust = next
        onChange?()
        return nil
    }

    /// Off in memory at once, even if the file can't be written.
    func disable(_ project: URL) {
        trust.disable(project.path)
        do { try trust.save(Self.url) } catch {
            // A missing file means «everyone»: the old one stays, the person sees the problem.
            StorageIssues.shared.report("Доверие «Главному» выключено, но файл не записан — после перезапуска оно вернётся: \(error.localizedDescription)")
        }
        onChange?()
    }
}
