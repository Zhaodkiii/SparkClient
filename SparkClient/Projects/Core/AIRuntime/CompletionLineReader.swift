import Foundation

/// OpenAI-compatible endpoints emit a single JSON object per data line.
/// Non-streaming endpoints can instead return one pretty-printed JSON response.
nonisolated struct CompletionLineReader {
    enum Event: Equatable {
        case skip
        case data(Data)
        case done
    }

    private(set) var isStream = false
    private(set) var done = false
    private(set) var fallback: Data = Data()

    mutating func consume(_ line: String) -> Event {
        if line.isEmpty || line.hasPrefix(":") || line.hasPrefix("event:")
            || line.hasPrefix("id:") || line.hasPrefix("retry:") { return .skip }
        guard line.hasPrefix("data:") else {
            if !isStream {
                fallback.append(contentsOf: line.utf8)
                fallback.append(10)
            }
            return .skip
        }
        if !isStream {
            isStream = true
            fallback = Data()
        }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
        if payload.isEmpty { return .skip }
        if payload == "[DONE]" {
            done = true
            return .done
        }
        return .data(Data(payload.utf8))
    }

    func complete(finishReason: String?) -> Bool {
        done || finishReason?.isEmpty == false
    }
}
