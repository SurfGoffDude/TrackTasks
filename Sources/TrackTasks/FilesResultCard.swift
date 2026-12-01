import AppKit
import SwiftUI
import TrackTasksCore

/// Under an answer of the «Файлы» chat: what the run changed in the folder, by comparison with the copy.
struct FilesResultCard: View {
    let result: FilesResult
    let session: ClaudeSession
    @State private var block: String?
    @State private var preview: String?
    @State private var working = false
    @State private var asking = false
    /// Edited after the run: path → fingerprint to pass to put it back anyway.
    @State private var conflicts: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(result.summary, systemImage: "doc.on.doc").font(.callout.weight(.medium))
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("Вернуть всё") { asking = true }
                    .disabled(block != nil || working || result.changes.all.isEmpty)
                    .help(block ?? "Вернуть папку к состоянию до запуска: новое уйдёт в Корзину")
                    .accessibilityLabel("Вернуть всё к состоянию до запуска")
                    .accessibilityHint(block ?? "Новые файлы уйдут в Корзину")
            }
            if let block {
                Label(block, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(result.groups, id: \.group) { g in
                Text(g.group.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(g.group == .source ? Color.orange : .secondary)
                    .accessibilityAddTraits(.isHeader)
                ForEach(g.items) { row($0, g.group) }
            }
            if let n = result.omitted {
                Text("И ещё \(n) — «Вернуть всё» берёт их из копии.").font(.caption).foregroundStyle(.secondary)
            }
            if !result.changes.unverified.isEmpty {
                Text("Не удалось сверить: " + result.changes.unverified.prefix(5).joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.04), in: .rect(cornerRadius: 10))
        .task(id: session.isBusy) { block = session.restoreBlock(result) }
        .confirmationDialog("Вернуть папку к состоянию до запуска?", isPresented: $asking) {
            Button("Вернуть всё", role: .destructive) { put(nil) }
        } message: {
            Text("Изменённые и удалённые файлы вернутся, новые уйдут в Корзину. Правки после запуска не затираются без вопроса.")
        }
    }

    private func row(_ c: FilesChange, _ g: FilesResult.Group) -> some View {
        let url = c.kind == .deleted ? nil : FilesResult.openable(folder: session.cwd, path: c.path)
        let name = (c.path as NSString).lastPathComponent, dir = (c.path as NSString).deletingLastPathComponent
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: icon(g)).foregroundStyle(g == .source ? Color.orange : .secondary).frame(width: 16)
                VStack(alignment: .leading, spacing: 0) {
                    Text(name).font(.callout).lineLimit(1).truncationMode(.middle)
                    if !dir.isEmpty { Text(dir).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head) }
                }
                Text(g.badge)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(g == .source ? Color.orange.opacity(0.25) : Color.primary.opacity(0.08), in: .capsule)
                Spacer(minLength: 4)
                if let url, !c.isFolder {
                    Button { preview = c.path } label: { Label("Просмотр", systemImage: "eye") }
                        .help("Просмотр без запуска программы")
                        .accessibilityLabel("Просмотр \(name)")
                        .popover(isPresented: Binding(get: { preview == c.path }, set: { if !$0 { preview = nil } })) {
                            QuickLookView(url: url).frame(width: 440, height: 360)
                        }
                }
                if let url {
                    if !FilesResult.runs(url) { Button { NSWorkspace.shared.open(url) } label: { Label("Открыть", systemImage: "arrow.up.forward.app") }
                        .help("Открыть в программе по умолчанию")
                        .accessibilityLabel("Открыть \(name) в программе по умолчанию") }
                    Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Label("Показать в Finder", systemImage: "folder") }
                        .help("Показать в Finder")
                        .accessibilityLabel("Показать \(name) в Finder")
                }
                Button { put([c.path]) } label: {
                    Label(c.kind == .new ? "В Корзину" : "Вернуть прежнюю версию", systemImage: c.kind == .new ? "trash" : "arrow.uturn.backward")
                }
                .disabled(block != nil || working || !c.restorable)
                .help(block ?? (c.restorable ? (c.kind == .new ? "Убрать новый файл в Корзину" : "Вернуть версию до запуска") : "Вернуть нечем: файла нет в копии"))
                .accessibilityLabel(c.kind == .new ? "Убрать \(name) в Корзину" : c.kind == .deleted ? "Вернуть удалённый \(name)" : "Вернуть прежнюю версию \(name)")
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            if let f = conflicts[c.path] {
                HStack {
                    Label("Изменён после запуска, оставлен как есть", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    Button("Вернуть всё равно") { put([c.path], confirmed: [c.path: f]) }
                        .font(.caption)
                        .accessibilityLabel("Вернуть \(name) всё равно, потеряв правки после запуска")
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func icon(_ g: FilesResult.Group) -> String {
        switch g {
        case .source: "pencil.circle.fill"
        case .newResult, .newOther: "plus.circle"
        case .changedResult: "pencil.circle"
        case .deleted: "minus.circle"
        }
    }

    private func put(_ paths: [String]?, confirmed: [String: String] = [:]) {
        working = true
        Task {
            let done = await session.restore(result, paths: paths, confirmed: confirmed)
            working = false
            block = session.restoreBlock(result)
            guard let done else { return }
            for p in paths ?? Array(conflicts.keys) { conflicts[p] = nil }
            for (p, f) in done.conflicts { conflicts[p] = f }
        }
    }
}
