import Foundation

/// Энергосбережение: по состоянию Mac и настройкам решает, сколько задач запускать.
public enum PowerPolicy {
    public enum Source: Equatable, Sendable { case ac, battery }

    public struct State: Equatable, Sendable {
        public var source: Source
        /// Заряд 0–100; nil — неизвестен (Mac без батареи).
        public var chargePercent: Int?
        public var lowPowerMode: Bool
        public var thermal: ProcessInfo.ThermalState

        public init(source: Source, chargePercent: Int? = nil, lowPowerMode: Bool = false,
                    thermal: ProcessInfo.ThermalState = .nominal) {
            self.source = source
            self.chargePercent = chargePercent
            self.lowPowerMode = lowPowerMode
            self.thermal = thermal
        }
    }

    public struct Settings: Equatable, Sendable {
        public var enabled: Bool
        /// Лимит пользователя.
        public var userLimit: Int
        /// Лимит на батарее (1–16); nil — «как от сети».
        public var batteryLimit: Int?
        /// Ниже этого заряда на батарее новые задачи не запускаются.
        public var minCharge: Int

        public init(enabled: Bool = true, userLimit: Int, batteryLimit: Int? = nil, minCharge: Int = 20) {
            self.enabled = enabled
            self.userLimit = userLimit
            self.batteryLimit = batteryLimit
            self.minCharge = minCharge
        }
    }

    public enum Hold: Equatable, Sendable {
        case lowCharge
        case thermalCritical

        public var text: String {
            switch self {
            case .lowCharge: return "низкий заряд батареи"
            case .thermalCritical: return "Mac критически нагрелся"
            }
        }
    }

    public struct Decision: Equatable, Sendable {
        public var limit: Int
        public var hold: Hold?
        public var keepAwake: Bool
    }

    public static func decide(_ state: State, _ settings: Settings) -> Decision {
        let user = max(0, settings.userLimit)
        guard settings.enabled else { return Decision(limit: user, hold: nil, keepAwake: true) }

        if state.thermal == .critical {
            return Decision(limit: 0, hold: .thermalCritical, keepAwake: false)
        }
        if state.source == .battery, let c = state.chargePercent, c < settings.minCharge {
            return Decision(limit: 0, hold: .lowCharge, keepAwake: false)
        }
        var limit = user
        if state.source == .battery || state.lowPowerMode, let b = settings.batteryLimit {
            limit = min(limit, max(1, min(16, b)))
        }
        if state.thermal == .serious { limit = min(limit, 1) }
        return Decision(limit: min(limit, user), hold: nil, keepAwake: true)
    }
}
