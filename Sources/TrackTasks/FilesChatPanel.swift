import SwiftUI

/// The Claude button of the «Файлы» mode: like ⌘K, it opens the «Чат» section of the folder, the chat is in the middle.
private struct FilesChat: ViewModifier {
    @Environment(FilesStore.self) private var files

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem {
                    Button { files.section = .chat } label: { Label("Claude", systemImage: "sparkles").labelStyle(.titleAndIcon) }
                        .help("Чат папки (⌘K)")
                }
            }
    }
}

/// Questions before a presentation: audience, number of slides, a template from the folder. The plan comes first, the file after approval.
struct PresentationForm: View {
    let folder: String
    @Environment(FilesStore.self) private var files
    @Environment(\.dismiss) private var dismiss
    @State private var form = FilesAction.Presentation()

    var body: some View {
        let list = files.list(for: folder)
        VStack(alignment: .leading, spacing: 12) {
            Text("Презентация").font(.headline)
            Text(list.scope.isEmpty ? "Область: вся папка" : "Область: выбрано файлов — \(list.scope.count)")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Аудитория (если не знаешь — Claude спросит)", text: $form.audience)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Аудитория презентации")
            Stepper(value: $form.slides, in: FilesAction.Presentation.slideRange) { Text("Слайдов: \(form.slides)") }
                .accessibilityLabel("Число слайдов")
                .accessibilityValue("\(form.slides)")
            Picker("Шаблон", selection: $form.template) {
                Text("Без шаблона").tag(String?.none)
                ForEach(list.templates, id: \.self) { Text($0).tag(String?.some($0)) }
            }
            .accessibilityLabel("Шаблон из папки, файл pptx")
            Text("Сначала Claude покажет план слайдов. Файл .pptx он создаст в «\(FilesAction.resultsFolder)/» только после твоего согласия.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Составить план") {
                    if files.run(.presentation, folder: folder, presentation: form) { dismiss() }
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.glassProminent)
                .disabled(files.availability(of: .presentation, folder: folder) != .available || files.session(for: folder).isRunning)
            }
            if case .needsOffice(let why) = files.availability(of: .presentation, folder: folder) {
                QuickActionReason(text: why, settings: true)
            }
        }
        .padding(20).frame(width: 420)
    }
}

extension View {
    func filesChat() -> some View { modifier(FilesChat()) }
}
