import Foundation

/// Parses ICY (Shoutcast/Icecast) response headers and in-band metadata blocks.
enum ICYMetadataParser {
    /// Static `icy-*`/`ice-*` response headers normalized to lowercase keys.
    ///
    /// `icy-metaint` is framing control rather than metadata and is excluded.
    static func headerFields(from responseHeaders: [String: String]) -> [String: String] {
        var fields: [String: String] = [:]
        for (rawName, rawValue) in responseHeaders {
            let name = rawName.lowercased()
            guard name.hasPrefix("icy-") || name.hasPrefix("ice-") else { continue }
            guard name != "icy-metaint" else { continue }
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            fields[name] = value
        }
        return fields
    }

    /// Parses a null-padded ICY metadata block into its `Key='value'` fields.
    static func parseMetadataBlock(_ data: Data) -> [String: String] {
        let bytes = [UInt8](data)
        var start = 0
        var end = bytes.count
        while start < end, bytes[start] == 0 { start += 1 }
        while end > start, bytes[end - 1] == 0 { end -= 1 }
        guard start < end else { return [:] }
        let slice = Data(bytes[start..<end])
        let text = String(data: slice, encoding: .utf8)
            ?? String(data: slice, encoding: .isoLatin1)
            ?? ""
        return parseMetadataText(text)
    }

    static func parseMetadataText(_ text: String) -> [String: String] {
        var fields: [String: String] = [:]
        var index = text.startIndex
        let end = text.endIndex

        func skipSeparators() {
            while index < end {
                let character = text[index]
                if character == ";" || character == " " || character == "\t"
                    || character == "\r" || character == "\n" || character == "\0" {
                    index = text.index(after: index)
                } else {
                    break
                }
            }
        }

        while true {
            skipSeparators()
            guard index < end else { break }
            let keyStart = index
            while index < end, text[index] != "=" {
                index = text.index(after: index)
            }
            guard index < end else { break }
            let key = String(text[keyStart..<index])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            index = text.index(after: index)
            while index < end, text[index] == " " || text[index] == "\t" {
                index = text.index(after: index)
            }
            guard !key.isEmpty else { break }

            let value: String
            if index < end, text[index] == "'" || text[index] == "\"" {
                let quote = text[index]
                index = text.index(after: index)
                var characters = ""
                while index < end {
                    let character = text[index]
                    if character == "\\" {
                        let next = text.index(after: index)
                        if next < end {
                            characters.append(text[next])
                            index = text.index(after: next)
                            continue
                        }
                        characters.append(character)
                        index = next
                        continue
                    }
                    if character == quote {
                        let afterQuote = text.index(after: index)
                        var lookahead = afterQuote
                        while lookahead < end,
                              text[lookahead] == " " || text[lookahead] == "\t" {
                            lookahead = text.index(after: lookahead)
                        }
                        if lookahead == end || text[lookahead] == ";" {
                            index = afterQuote
                            break
                        }
                    }
                    characters.append(character)
                    index = text.index(after: index)
                }
                value = characters
            } else {
                let valueStart = index
                while index < end, text[index] != ";" {
                    index = text.index(after: index)
                }
                value = String(text[valueStart..<index])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            fields[key] = value
        }
        return fields
    }
}

/// Incremental state machine that separates logical audio bytes from
/// interleaved ICY metadata blocks after every `metaint` audio bytes.
struct ICYStreamDemuxer: Sendable {
    private enum State: Sendable {
        case audio(remaining: Int)
        case metadataLength
        case metadata(remaining: Int)
    }

    let metaint: Int
    private var state: State
    private var metadataBuffer = Data()

    init(metaint: Int) {
        precondition(metaint > 0)
        self.metaint = metaint
        self.state = .audio(remaining: metaint)
    }

    mutating func consume(
        _ data: Data
    ) -> (consumed: Int, audio: Data, metadataBlocks: [Data]) {
        let bytes = [UInt8](data)
        var index = 0
        var audio = Data()
        var metadataBlocks: [Data] = []
        let count = bytes.count

        while index < count {
            switch state {
            case .audio(let remaining):
                let take = min(remaining, count - index)
                audio.append(contentsOf: bytes[index..<(index + take)])
                index += take
                let left = remaining - take
                state = left == 0 ? .metadataLength : .audio(remaining: left)
            case .metadataLength:
                let units = Int(bytes[index])
                index += 1
                if units == 0 {
                    state = .audio(remaining: metaint)
                } else {
                    metadataBuffer.removeAll(keepingCapacity: true)
                    metadataBuffer.reserveCapacity(units * 16)
                    state = .metadata(remaining: units * 16)
                }
            case .metadata(let remaining):
                let take = min(remaining, count - index)
                metadataBuffer.append(contentsOf: bytes[index..<(index + take)])
                index += take
                let left = remaining - take
                if left == 0 {
                    metadataBlocks.append(metadataBuffer)
                    metadataBuffer = Data()
                    state = .audio(remaining: metaint)
                } else {
                    state = .metadata(remaining: left)
                }
            }
        }
        return (count, audio, metadataBlocks)
    }
}
