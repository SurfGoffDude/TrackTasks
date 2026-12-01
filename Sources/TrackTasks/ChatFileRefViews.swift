import AppKit
import SwiftUI
import TrackTasksCore
import UniformTypeIdentifiers

/// A file of the folder named in a request: its icon and name; with a cross while the request is being written.
struct ChatFileChip: View {
    let file: ChatFileRef
    let folder: URL
    var missing = false
    var onRemove: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            Button {
                guard let url = ChatFileRefs.url(file, in: folder) else { return }
                // A program is only shown: opening would run it.
                if FilesResult.runs(url) { NSWorkspace.shared.activateFileViewerSelecting([url]) } else { NSWorkspace.shared.open(url) }
            } label: {
                HStack(spacing: 6) {
                    Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data))
                        .resizable().frame(width: 16, height: 16)
                    Text(file.name).font(.caption).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 160, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                        .strikethrough(missing)
                    if missing { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption) }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(missing ? "Файла «\(file.rel)» больше нет" : file.rel)
            if let onRemove {
                Button(action: onRemove) { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .help("Убрать из запроса")
                    .accessibilityLabel("Убрать \(file.name) из запроса")
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(missing ? AnyShapeStyle(Color.red.opacity(0.15)) : AnyShapeStyle(.primary.opacity(0.06)), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(missing ? "\(file.rel), файл удалён" : file.rel)
    }
}

struct ChatFileList: View {
    let files: [ChatFileRef]
    let session: ClaudeSession
    var editable = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(files) { f in
                    ChatFileChip(file: f, folder: session.cwd, missing: editable && session.missingRefs.contains(f.id),
                                 onRemove: editable ? { session.removeFile(f) } : nil)
                }
            }
        }
    }
}

/// Files from outside the folder: nothing is copied until the user says so.
struct ExternalFilesCard: View {
    let session: ClaudeSession

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Файлы вне папки", systemImage: "doc.badge.plus").font(.callout.weight(.semibold))
            Text(session.external.map(\.lastPathComponent).joined(separator: ", "))
                .font(.caption.monospaced()).lineLimit(3).truncationMode(.middle)
            Text("Claude видит только эту папку. Скопировать файлы во «\(ChatFileRefs.inbox)/»? Без копии он их не получит.")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Button("Скопировать") { session.confirmExternal() }.buttonStyle(.glassProminent)
                Button("Не добавлять") { session.declineExternal() }.buttonStyle(.glass)
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
    }
}
