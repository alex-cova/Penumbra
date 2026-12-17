import Foundation

/// A chat-style text model that streams its answer. Edit prediction and inline assist use it;
/// the host supplies the concrete model (in Umbra, whichever AI provider the user picked).
///
/// The stream yields text deltas in order. A model that has to restart its answer (a retry after a
/// dropped connection) must not replay the text it already yielded; implementations drop the partial
/// answer and finish with an error instead, so callers never see a spliced response.
public protocol AITextStreamingModel: Sendable {
    func stream(system: String, prompt: String, maxOutputTokens: Int) -> AsyncThrowingStream<String, Error>
}

extension AITextStreamingModel {
    /// The whole answer, or the error that ended the stream. Stops early (returning what it has)
    /// when the task is cancelled, so callers check `Task.isCancelled` before using the result.
    public func collect(system: String, prompt: String, maxOutputTokens: Int) async throws -> String {
        var text = ""
        for try await delta in stream(system: system, prompt: prompt, maxOutputTokens: maxOutputTokens) {
            if Task.isCancelled {
                break
            }
            text += delta
        }
        return text
    }
}
