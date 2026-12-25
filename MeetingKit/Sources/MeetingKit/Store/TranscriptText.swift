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
            if let why = block.missing {
                out += "*[\(clock(block.start)) to \(clock(block.end)) not transcribed: \(oneLine(why))]*\n\n"
                continue
            }
            let doubt = block.unsure ? " (speaker not certain)" : ""
            out += "**\(oneLine(block.speaker))** [\(clock(block.start))]\(doubt)\n\(oneLine(block.text))\n\n"
        }
        return String(out.dropLast())
    }

    public struct Block: Equatable, Sendable {
        public var speaker: String
        public var start: Double
        public var end: Double
        public var text: String
        public var unsure: Bool
        public var missing: String?
        public var lineIDs: [Int]
    }

    /// Lines of one speaker in a row become one block; a pause over 30 seconds starts a new one, so
    /// that the times stay useful in a long monologue. A stretch that was not transcribed stands alone.
    public static func blocks(_ lines: [TranscriptLine]) -> [Block] {
        var out: [Block] = []
        for line in lines {
            if let last = out.indices.last, line.missing == nil, out[last].missing == nil,
               out[last].speaker == line.speaker, out[last].unsure == line.unsure,
               line.start - out[last].end <= 30, out[last].text.count < 1200 {
                out[last].text += " " + line.text
                out[last].end = max(out[last].end, line.end)
                out[last].lineIDs.append(line.id)
            } else {
                out.append(Block(speaker: line.speaker, start: line.start, end: line.end, text: line.text,
                                 unsure: line.unsure, missing: line.missing, lineIDs: [line.id]))
            }
        }
        return out
    }

    /// Text from outside (a guest wrote the title of the invitation) must not be able to add headings or
    /// lines of its own to a file, nor make a viewer fetch a picture from the internet when it is opened.
    static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "![", with: "! [")
            .replacingOccurrences(of: "<(?=[A-Za-z/!?])", with: "< ", options: .regularExpression)
    }
}
