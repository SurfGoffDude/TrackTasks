import Foundation

/// Забытые dev-серверы: когда сервер считается простаивающим и когда проверять снова.
public enum DevIdlePolicy {
    public static let defaultMinutes = 30
    public static let minutesRange = 5...240

    public struct Server: Equatable, Sendable {
        public var running: Bool
        /// Время последнего вывода (или запуска, если вывода не было).
        public var lastOutput: Date
        /// Открыт предпросмотр этого сервера.
        public var previewOpen: Bool
        /// В папке сервера идёт задача.
        public var taskRunning: Bool

        public init(running: Bool = true, lastOutput: Date, previewOpen: Bool = false, taskRunning: Bool = false) {
            self.running = running
            self.lastOutput = lastOutput
            self.previewOpen = previewOpen
            self.taskRunning = taskRunning
        }

        /// Предпросмотр и идущая задача — признаки, что сервером пользуются, хоть он и молчит.
        public var inUse: Bool { previewOpen || taskRunning }
    }

    /// Простаивает: работает, молчит дольше порога и не используется. Отметка «простаивает» и кнопка — по этому признаку.
    public static func isIdle(_ s: Server, now: Date, minutes: Int) -> Bool {
        s.running && !s.inUse && now.timeIntervalSince(s.lastOutput) >= threshold(minutes)
    }

    /// Остановить сам: только при включённой настройке.
    public static func shouldAutoStop(_ s: Server, now: Date, minutes: Int, autoStop: Bool) -> Bool {
        autoStop && isIdle(s, now: now, minutes: minutes)
    }

    /// Когда проверять в следующий раз: ближайший срок среди работающих серверов. nil — серверов нет, таймер не нужен.
    /// Используемый сервер (предпросмотр, задача) перепроверяется через порог: конец задачи событием не приходит.
    /// Уже простаивающий сервер срока не имеет: пометка стоит, а сброс приходит событием (вывод, предпросмотр, задача, настройки).
    public static func nextCheck(_ servers: [Server], now: Date, minutes: Int) -> Date? {
        servers.filter(\.running)
            .filter { !isIdle($0, now: now, minutes: minutes) }
            .map { s in
                let from = s.inUse ? max(s.lastOutput, now) : s.lastOutput
                return from.addingTimeInterval(threshold(minutes))
            }
            .min()
    }

    public static func threshold(_ minutes: Int) -> TimeInterval {
        TimeInterval(min(max(minutes, minutesRange.lowerBound), minutesRange.upperBound) * 60)
    }
}
