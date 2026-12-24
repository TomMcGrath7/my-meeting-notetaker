import Foundation

/// The readable transcript: one block per change of speaker, with the time it starts.
public enum TranscriptText {
    public static func markdown(_ meeting: Meeting, _ lines: [TranscriptLine]) -> String {
        var out = "# \(oneLine(meeting.title))\n\n"
        if !meeting.problems.isEmpty {
            out += meeting.problems.map { "> Note: \(oneLine($0))\n" }.joined() + "\n"
        }
        if lines.isEmpty { return out + "Nothing was transcribed.\n" }
        for block in blocks(lines) {
            let doubt = block.unsure ? " (speaker not certain)" : ""
            out += "**\(oneLine(block.speaker))** [\(clock(block.start))]\(doubt)\n\(oneLine(block.text))\n\n"
        }
        return String(out.dropLast())
    }

    public struct Block: Equatable, Sendable {
        public var speaker: String
        public var start: Double
        public var text: String
        public var unsure: Bool
        public var lineIDs: [Int]
    }

    /// Lines of one speaker in a row become one block; a pause over 30 seconds starts a new one, so
    /// that the times stay useful in a long monologue.
    public static func blocks(_ lines: [TranscriptLine]) -> [Block] {
        var out: [Block] = []
        var lastEnd = 0.0
        for line in lines {
            if let last = out.indices.last, out[last].speaker == line.speaker, out[last].unsure == line.unsure,
               line.start - lastEnd <= 30, out[last].text.count < 1200 {
                out[last].text += " " + line.text
                out[last].lineIDs.append(line.id)
            } else {
                out.append(Block(speaker: line.speaker, start: line.start, text: line.text,
                                 unsure: line.unsure, lineIDs: [line.id]))
            }
            lastEnd = max(lastEnd, line.end)
        }
        return out
    }

    /// Text from outside must not be able to add headings or lines of its own to a file.
    static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }
}
