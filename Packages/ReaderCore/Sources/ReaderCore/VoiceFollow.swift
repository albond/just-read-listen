/// Where the text goes when it follows the voice in the scroll layout; works on column heights only.
public enum VoiceFollow {
    /// The text's new top, or nil when the text stays where it is.
    /// `line` and `lineHeight` are the voice's line; `kept` the top of the line kept above it; `sentenceLast` the
    /// top of the sentence's last line when the voice has just started it.
    public static func newTop(top: Double, bottom: Double, line: Double, lineHeight: Double, kept: Double,
                              sentenceLast: Double?) -> Double? {
        let room = bottom - top
        // The kept lines never push the voice's own line off the foot of a room of few lines, and the text has no
        // height above its start.
        let aim = max(0, min(line, max(kept, line + lineHeight - room)))
        let inSight = line >= top - 1 && line + lineHeight <= bottom
        guard inSight else { return aim }
        guard let last = sentenceLast else {
            // A word within the sentence moves the text only when the voice would leave the room.
            return nil
        }
        // A new sentence that fits as the text stands leaves it where it is.
        if last + lineHeight <= bottom { return nil }
        // One that does not moves the text now, at its start, only when it starts in the lower half of the room, so
        // every move brings in at least half a room of new lines; one higher up waits until its words reach the foot,
        // and the text moves a whole room then. A move that would bring in a line or two, only to be followed by
        // another a few lines on, is what throws the eyes about. The text never moves back for it.
        return line - top > room / 2 && aim > top + 1 ? aim : nil
    }
}
