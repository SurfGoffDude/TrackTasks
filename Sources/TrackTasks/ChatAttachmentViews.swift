import AppKit
import SwiftUI
import TrackTasksCore

/// A picture's thumbnail or a file's icon with its name; a click opens the copy.
struct ChatAttachmentChip: View {
    let attachment: ChatAttachment
    let url: URL
    let imageURL: URL?
    var onRemove: (() -> Void)?
    @State private var thumbnail: CGImage?

    var body: some View {
        HStack(spacing: 6) {
            Button { NSWorkspace.shared.open(url) } label: {
                HStack(spacing: 6) {
                    if let thumbnail {
                        Image(decorative: thumbnail, scale: 2)
                            .resizable().scaledToFill()
                            .frame(width: 32, height: 32)
                            .clipShape(.rect(cornerRadius: 5))
                    } else {
                        Image(systemName: attachment.image == nil ? "doc" : "photo").frame(width: 20)
                    }
                    Text(attachment.name).font(.caption).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 140, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Открыть «\(attachment.name)»")
            if let onRemove {
                Button(action: onRemove) { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .help("Убрать вложение")
                    .accessibilityLabel("Убрать \(attachment.name)")
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(.primary.opacity(0.06), in: .rect(cornerRadius: 8))
        .task(id: imageURL) {
            guard let imageURL else { return }
            thumbnail = await Task.detached(priority: .utility) { ChatAttachments.thumbnail(imageURL, side: 64) }.value
        }
    }
}

struct ChatAttachmentList: View {
    let attachments: [ChatAttachment]
    let session: ClaudeSession
    var onRemove: ((ChatAttachment) -> Void)?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments) { a in
                    ChatAttachmentChip(attachment: a, url: session.url(a), imageURL: session.imageURL(a),
                                       onRemove: onRemove.map { f in { f(a) } })
                }
            }
        }
    }
}

/// ⌘V and drops of files and pictures over the whole composer. Lies above it and takes nothing else:
/// the text field's own editor would insert a dropped file's path.
struct ChatDropArea: NSViewRepresentable {
    /// The chat's field has the focus.
    let focused: Bool
    @Binding var targeted: Bool
    let onFiles: ([ChatAttachments.Source]) -> Void

    func makeNSView(context: Context) -> Area { Area() }

    func updateNSView(_ v: Area, context: Context) {
        v.focused = focused
        v.onFiles = onFiles
        v.onTarget = { targeted = $0 }
    }

    static func dismantleNSView(_ v: Area, coordinator: ()) { v.stop() }

    final class Area: NSView {
        var focused = false
        var onFiles: (([ChatAttachments.Source]) -> Void)?
        var onTarget: ((Bool) -> Void)?
        private var monitor: Any?

        init() {
            super.init(frame: .zero)
            registerForDraggedTypes([.fileURL, .png, .tiff])
        }

        required init?(coder: NSCoder) { nil }

        // Clicks go to what is below; drags don't ask this.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                MainActor.assumeIsolated { self?.paste(e) == true } ? nil : e
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        /// true: the paste was ours. Text is left to the field.
        private func paste(_ e: NSEvent) -> Bool {
            guard focused, let window, e.window === window,
                  e.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
                  // Any keyboard layout.
                  e.characters(byApplyingModifiers: .command)?.lowercased() == "v" else { return false }
            let s = ChatAttachments.sources(.general, text: true)
            guard !s.isEmpty else { return false }
            onFiles?(s)
            return true
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            onTarget?(true)
            return .copy
        }

        override func draggingExited(_ sender: (any NSDraggingInfo)?) { onTarget?(false) }
        override func draggingEnded(_ sender: any NSDraggingInfo) { onTarget?(false) }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            let s = ChatAttachments.sources(sender.draggingPasteboard, text: false)
            guard !s.isEmpty else { return false }
            onFiles?(s)
            return true
        }
    }
}
