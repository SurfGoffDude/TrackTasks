import Foundation
import IOKit.ps
import TrackTasksCore

/// Power and heat of the Mac for the queue (`PowerPolicy`). Read on events only, no timer:
/// IOKit power source notifications, Low Power Mode and thermal state notifications, changed settings.
/// `onChange` is called only when the decision changes. Tests pass their own `read` and `config`.
@MainActor
final class PowerWatch {
    static let shared: PowerWatch = {
        let w = PowerWatch(read: PowerWatch.readSystem)
        w.observeSystem()
        return w
    }()

    nonisolated static let enabledKey = "powerSaving"
    /// 0 = «как от сети».
    nonisolated static let batteryLimitKey = "powerBatteryLimit"
    nonisolated static let minChargeKey = "powerMinCharge"
    nonisolated static let batteryLimitRange = 1...16

    /// Settings → «Энергосбережение»; `userLimit` is filled in by the caller.
    nonisolated static func savedConfig() -> PowerPolicy.Settings {
        let d = UserDefaults.standard
        let b = d.integer(forKey: batteryLimitKey)
        return PowerPolicy.Settings(enabled: d.object(forKey: enabledKey) as? Bool ?? true, userLimit: 0,
                                    batteryLimit: b == 0 ? nil : min(max(b, batteryLimitRange.lowerBound), batteryLimitRange.upperBound),
                                    minCharge: d.object(forKey: minChargeKey) as? Int ?? 20)
    }

    private let read: @MainActor () -> PowerPolicy.State
    private let config: @MainActor () -> PowerPolicy.Settings
    private let userLimit: @MainActor () -> Int
    private(set) var state: PowerPolicy.State
    private var last: PowerPolicy.Decision
    var onChange: (() -> Void)?
    /// The «Файлы» queue (`FilesQueue`): its limit differs from «Код», so it is told of every refresh and plans itself.
    var onFilesChange: (() -> Void)?
    private var observers: [NSObjectProtocol] = []

    init(read: @escaping @MainActor () -> PowerPolicy.State, config: @escaping @MainActor () -> PowerPolicy.Settings = { PowerWatch.savedConfig() },
         userLimit: @escaping @MainActor () -> Int = { JobQueue.parallelLimit }) {
        self.read = read
        self.config = config
        self.userLimit = userLimit
        state = read()
        var s = config()
        s.userLimit = userLimit()
        last = PowerPolicy.decide(state, s)
    }

    func decision(userLimit: Int) -> PowerPolicy.Decision {
        var s = config()
        s.userLimit = userLimit
        return PowerPolicy.decide(state, s)
    }

    /// Why new jobs wait, for the queue; nil = they don't.
    func holdText(userLimit: Int) -> String? {
        switch decision(userLimit: userLimit).hold {
        case .lowCharge?:
            let c = state.chargePercent.map { "\($0) %" } ?? "?"
            return "батарея \(c) (порог \(config().minCharge) %): новые задачи ждут зарядки или сети"
        case .thermalCritical?:
            return "Mac перегрет: новые задачи ждут, пока он остынет"
        case nil:
            return nil
        }
    }

    /// An event or a changed setting: read the state again, tell the queue only if the decision changed.
    func refresh() {
        state = read()
        onFilesChange?()
        let d = decision(userLimit: userLimit())
        guard d != last else { return }
        last = d
        onChange?()
    }

    private func observeSystem() {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let w = Unmanaged<PowerWatch>.fromOpaque(ctx).takeUnretainedValue()
            MainActor.assumeIsolated { w.refresh() }
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        }
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
    }

    nonisolated static func readSystem() -> PowerPolicy.State {
        var source = PowerPolicy.Source.ac
        var charge: Int?
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
            if let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?,
               type == kIOPSBatteryPowerValue { source = .battery }
            let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
            for ps in list {
                guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                      d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                      let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
                charge = cur * 100 / max
            }
        }
        let p = ProcessInfo.processInfo
        return PowerPolicy.State(source: source, chargePercent: charge, lowPowerMode: p.isLowPowerModeEnabled, thermal: p.thermalState)
    }
}
