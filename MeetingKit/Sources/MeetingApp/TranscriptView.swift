#if os(macOS)
import AppKit
import MeetingKit
import SwiftUI

/// The transcript as text that can be selected and copied, with what is being said right now in grey at its end.
struct TranscriptView: NSViewRepresentable {
    let lines: [TranscriptLine]
    let open: [AudioChannel: String]

    func makeCoordinator() -> TranscriptPage { TranscriptPage() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.textContainerInset = NSSize(width: 4, height: 6)
            view.setAccessibilityLabel("Transcript")
        }
        context.coordinator.watch(scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.write(lines, open, into: scroll)
    }
}

/// Puts only what is new into the text, so that a selection further up stays, and scrolls along until the owner
/// scrolls up.
@MainActor
final class TranscriptPage: NSObject {
    private var lines: [TranscriptLine] = []
    private var open: [AudioChannel: String] = [:]
    private var pieces: [Piece] = []
    private var follows = true

    func watch(_ scroll: NSScrollView) {
        NotificationCenter.default.addObserver(self, selector: #selector(ownerScrolled(_:)),
                                               name: NSScrollView.didLiveScrollNotification, object: scroll)
    }

    @objc private func ownerScrolled(_ notification: Notification) {
        guard let scroll = notification.object as? NSScrollView else { return }
        follows = Self.isAtEnd(scroll)
    }

    private static func isAtEnd(_ scroll: NSScrollView) -> Bool {
        guard let view = scroll.documentView else { return true }
        return scroll.documentVisibleRect.maxY >= view.frame.maxY - 40
    }

    func write(_ lines: [TranscriptLine], _ open: [AudioChannel: String], into scroll: NSScrollView) {
        guard lines != self.lines || open != self.open,
              let view = scroll.documentView as? NSTextView, let storage = view.textStorage else { return }
        self.lines = lines
        self.open = open
        // Scrolling with the keyboard is not told.
        if view.window?.firstResponder === view { follows = Self.isAtEnd(scroll) }

        let new = Piece.all(lines, open)
        var same = 0, start = 0
        while same < pieces.count, same < new.count, pieces[same] == new[same] {
            start += new[same].string.utf16.count
            same += 1
        }
        let rest = NSMutableAttributedString()
        for piece in new[same...] { rest.append(piece.styled) }
        storage.replaceCharacters(in: NSRange(location: start, length: storage.length - start), with: rest)
        pieces = new
        if follows { view.scrollToEndOfDocument(nil) }
    }
}

/// What one voice said: a line with the name and the time, and the words under it.
private struct Piece: Equatable {
    var head: String
    var words: String
    /// Grey: still a guess, or not transcribed.
    var isPale = false

    var string: String { "\(head)\n\(words)\n\n" }

    @MainActor
    var styled: NSAttributedString {
        let out = NSMutableAttributedString(string: "\(head)\n", attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        out.append(NSAttributedString(string: "\(words)\n\n", attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: isPale ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ]))
        return out
    }

    static func all(_ lines: [TranscriptLine], _ open: [AudioChannel: String]) -> [Piece] {
        var out: [Piece] = []
        for block in TranscriptText.blocks(lines) {
            let from = MeetingKit.clock(block.start)
            if let why = block.missing {
                out.append(Piece(head: "\(from) to \(MeetingKit.clock(block.end)), not transcribed", words: why, isPale: true))
            } else {
                out.append(Piece(head: "\(block.speaker)\(block.unsure ? " (not sure)" : ""), \(from)", words: block.text))
            }
        }
        if let words = open[.me], !words.isEmpty { out.append(Piece(head: "You, now", words: words, isPale: true)) }
        if let words = open[.them], !words.isEmpty { out.append(Piece(head: "Others, now", words: words, isPale: true)) }
        return out
    }
}
#endif
