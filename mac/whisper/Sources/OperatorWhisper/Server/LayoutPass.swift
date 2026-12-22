import Foundation

/// Operator Dev's layout pass (Text/Layout.swift): the layout prompt as ids, on the Operator server
/// (the greedy `rewrite` call) when it is on, else or when a call fails on this Mac's Qwen
/// (Cleaner.layout, a little slower). Both draft from the open block and the new sentences,
/// which the reply mostly copies. Without either, the sentences are appended as they are.
final class LayoutPass {
    let prompt: PromptTokens
    private let client: ServerClient?
    private let local: () -> (any LocalCleaner)?
    private let record: (_ server: Bool, _ failure: String?) -> Void
    /// The server's model (nil: its default).
    var model: String?

    init(prompt: PromptTokens, client: ServerClient?, local: @escaping () -> (any LocalCleaner)? = { nil },
         record: @escaping (Bool, String?) -> Void = { _, _ in }) {
        self.prompt = prompt
        self.client = client
        self.local = local
        self.record = record
    }

    /// Lays out `new` after the state's open block.
    func lay(_ state: inout LayoutState, new: String) {
        let started = ProcessInfo.processInfo.systemUptime
        let tokenizer = prompt.tokenizer
        let input = prompt.tokens(LayoutPrompt.part(done: state.frozen, open: state.open, new: new))
        let copy = tokenizer.encode(state.open.isEmpty ? new : state.open + " " + new)
        let limit = copy.count * 2 + 16
        var reply: String?
        var location = "server"
        if let client {
            switch client.rewrite(prefix: prompt.layoutFixed, tokens: prompt.special, input: input, limit: limit,
                                  stop: [tokenizer.turnEnd, tokenizer.endOfText], drafts: [copy + [tokenizer.turnEnd], tokenizer.encode(new)], model: model) {
            case .success(let answer):
                record(true, nil)
                reply = tokenizer.decode(answer.tokens)
            case .failure(let failure):
                record(false, "layout: \(failure)")
                ReviewTrace.record("qwenLayout", status: "failed", ["location": "server", "model": model ?? "server default",
                    "input": state.open.isEmpty ? new : state.open + " " + new, "promptTokens": prompt.layoutFixed + input])
            }
        }
        var revision: String?
        if reply == nil {
            location = "local"
            let cleaner = local()
            revision = cleaner?.loadedRevision
            reply = cleaner?.layout(input, copy: copy, limit: limit)
        }
        ReviewTrace.record("qwenLayout", status: reply == nil ? "unavailable" : "completed", [
            "location": location, "model": model ?? "qwen35-4b", "revision": revision as Any? ?? NSNull(),
            "input": state.open.isEmpty ? new : state.open + " " + new, "before": state.frozen,
            "output": reply as Any? ?? NSNull(), "promptTokens": prompt.layoutFixed + input,
        ])
        state.calls += 1
        state.seconds += ProcessInfo.processInfo.systemUptime - started
        state.apply(reply, new: new)
        ReviewTrace.record("layoutValidation", kind: "deterministic", ["input": reply as Any? ?? NSNull(), "output": state.text,
            "rejectedCount": state.rejected])
    }
}
