import SwiftUI
import TrackTasksCore

/// Settings → «Файлы»: the Python environment for Word, Excel, PowerPoint and PDF. Read when the screen opens, no timers.
struct OfficeSettingsSection: View {
    var store: OfficeStore
    @State private var confirmRemove = false

    var body: some View {
        Section("Документы Office (Word, Excel, PowerPoint)") {
            status
            if store.state.isReady || store.isInstalling || store.failure != nil || store.checkResult != nil { details }
            buttons
            if let why = store.lockedReason { Text(why).font(.caption).foregroundStyle(.secondary) }
            DisclosureGroup("Что и откуда загрузится") { packages }
        }
        .task { store.refresh() }
        .confirmationDialog("Удалить среду документов?", isPresented: $confirmRemove) {
            Button("Удалить", role: .destructive) { store.remove() }
        } message: {
            Text("Удалится только папка среды в \(tilde(store.base.path)). Файлы пользователя и сам Python не затрагиваются.")
        }
    }

    @ViewBuilder private var status: some View {
        switch store.state {
        case .ready(_, let n):
            Label("Среда готова: \(n) пакетов. Claude читает docx, xlsx, pptx и pdf с номерами страниц, листов и слайдов.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .installing:
            Label("Устанавливается…", systemImage: "arrow.down.circle")
        case .noPython:
            Label("Нет Python 3. Приложение его не ставит: установи его сам (например, brew install python) и открой настройки снова. Без среды Claude работает с PDF, текстом, CSV и картинками.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .unsuitablePython(let f):
            Label("Найден Python \(f), нужен 3.12–3.14. Установи подходящий (например, brew install python@3.13).", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .broken(let t):
            Label(t, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        case .notInstalled:
            if store.probed {
                Label("Не установлена. Без неё Claude читает PDF, текст, CSV и картинки, а Word, Excel и PowerPoint — нет.", systemImage: "circle.dashed")
            } else {
                Label("Проверяю Python…", systemImage: "circle.dashed")
            }
        }
    }

    @ViewBuilder private var details: some View {
        if store.isInstalling || !store.output.isEmpty {
            ScrollView { Text(store.output).font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                .frame(maxHeight: 90)
        }
        if let f = store.failure {
            Text(f).font(.caption).foregroundStyle(.red).textSelection(.enabled)
        }
        if let c = store.checkResult { Text(c).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
    }

    private var buttons: some View {
        HStack {
            if store.isInstalling {
                Button("Отменить") { store.cancelInstall() }.accessibilityLabel("Отменить установку среды документов")
            } else {
                let locked = store.lockedReason != nil
                if store.state.isReady {
                    Button("Проверить") { store.check() }.accessibilityLabel("Проверить среду документов")
                    Button("Переустановить") { store.install() }.disabled(locked || !canInstall)
                        .accessibilityLabel("Переустановить среду документов")
                } else {
                    Button("Установить среду") { store.install() }.disabled(locked || !canInstall).buttonStyle(.borderedProminent)
                        .accessibilityLabel("Установить среду документов")
                }
                if FileManager.default.fileExists(atPath: store.base.path) || store.state.isReady {
                    Button("Удалить…", role: .destructive) { confirmRemove = true }.disabled(locked)
                        .accessibilityLabel("Удалить среду документов")
                }
            }
            Spacer()
        }
    }

    private var canInstall: Bool { if case .use = store.pick { return true }; return false }

    private var packages: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Источник: pypi.org, только колёса с проверкой SHA-256; скрипты установки пакетов не запускаются.").font(.caption)
            Text("Папка: \(tilde(store.base.path))").font(.caption).foregroundStyle(.secondary)
            ForEach(store.packages, id: \.name) { p in
                Text("\(p.name) \(p.version) · \(ByteCountFormatter.string(fromByteCount: Int64(p.bytes), countStyle: .file))").font(.caption.monospaced())
            }
            Text("Всего около \(ByteCountFormatter.string(fromByteCount: Int64(store.totalBytes), countStyle: .file)).").font(.caption)
        }
    }

    private func tilde(_ p: String) -> String { p.hasPrefix(NSHomeDirectory()) ? "~" + p.dropFirst(NSHomeDirectory().count) : p }
}
