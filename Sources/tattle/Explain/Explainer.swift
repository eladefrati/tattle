import Foundation
import Observation

/// The explain step: knowledge base first, the model only when asked, and an answer kept as
/// an exact-item rule with source `llm`, for the code it was given for (`CodeIdentity`).
@MainActor @Observable
final class Explainer {
    let store: RuleStore
    let settings: AppSettings
    var makeRedactor: @MainActor () -> Redactor
    /// Builds the provider for the configured command. Tests substitute a fake.
    var makeProvider: @MainActor (String) -> any ExplainProvider
    /// The last prompt sent, after redaction, verbatim. Shown in Settings.
    private(set) var lastPrompt: String?
    private let digests: FileDigests
    /// The calls not answered yet, by what each is about.
    @ObservationIgnored private var calls: [ExplainRequest.Subject: Task<Rule, Error>] = [:]

    init(
        store: RuleStore, settings: AppSettings, makeRedactor: @escaping @MainActor () -> Redactor = { .current },
        makeProvider: @escaping @MainActor (String) -> any ExplainProvider = { ShellProvider(command: $0) },
        digests: FileDigests = FileDigests()
    ) {
        self.digests = digests
        self.store = store
        self.settings = settings
        self.makeRedactor = makeRedactor
        self.makeProvider = makeProvider
    }

    /// What the knowledge base already says, if anything. Never reaches the model. A file an
    /// identity rests on is read only when an answer was kept for that file. When the kept
    /// answers cannot be read, the shipped rules still answer: they do not depend on the
    /// database, which another process can damage (ADR-0005).
    func lookup(_ request: ExplainRequest) async throws -> Rule? {
        let candidates: [Rule]
        do {
            candidates = try store.candidates(kind: request.kind, key: request.key)
        } catch {
            Log.knowledge.error("kept answers unreadable, answering from the shipped rules: \(error, privacy: .public)")
            candidates = try store.shippedCandidates(kind: request.kind, key: request.key)
        }
        var identity: String?
        if let asked = request.identity, asked.contentFile == nil || candidates.contains(where: { asked.wasStored(as: $0.identity) }) {
            identity = await stored(asked)
        }
        return candidates.first { $0.answers(request, identity: identity) }
    }

    /// The identity as kept with an answer: nil when the file it rests on cannot be read.
    private func stored(_ identity: CodeIdentity) async -> String? {
        guard let file = identity.contentFile else { return identity.text }
        return await digests.digest(of: file).map(identity.stored(digest:))
    }

    /// Asks the model and stores its answer, unless nothing could tell a later item by this
    /// key from this one: then the answer is returned with no id, for the views waiting for it
    /// alone. That is code with no identity, and a host the model was not shown as it is: a
    /// private address or a name only this network resolves goes out redacted, and on another
    /// network it is another device. Throws `RuleStoreError.alreadyConfirmed`, before any model
    /// call, when the user has confirmed the stored answer for the item: it is asked about
    /// again only after the user forgets that answer (`RuleStore.forget`).
    func ask(_ request: ExplainRequest) async throws -> Rule {
        try await startCall(request).value
    }

    /// The call `ask` waits for: the one already in flight for the item, or a new one. It is
    /// paid for once started, so it runs to its end whoever stops waiting. Called only from
    /// the explain button.
    func startCall(_ request: ExplainRequest) -> Task<Rule, Error> {
        if let call = call(for: request) { return call }
        let subject = request.subject
        guard Self.isOneItem(request) else { return Task { try await answer(request) } }
        let call = Task {
            defer { calls[subject] = nil }
            return try await answer(request)
        }
        calls[subject] = call
        return call
    }

    /// The call in flight for the item, if there is one.
    func call(for request: ExplainRequest) -> Task<Rule, Error>? {
        Self.isOneItem(request) ? calls[request.subject] : nil
    }

    /// Whether two requests with this one's subject are about one item. Code nothing
    /// identifies shares its subject with any other of its name.
    private static func isOneItem(_ request: ExplainRequest) -> Bool {
        request.kind == .host || request.identity != nil
    }

    private func answer(_ request: ExplainRequest) async throws -> Rule {
        var known: String?
        if let asked = request.identity { known = await stored(asked) }
        let identity = known ?? ""
        let key = Rule(kind: request.kind, match: .exact, pattern: request.key, purpose: "", source: .llm, identity: identity)
        let redactor = makeRedactor()
        let isShown = request.kind != .host || redactor.redact(key: request.key, of: request.kind) == request.key
        let isKept = isShown && (!key.needsIdentity || known != nil)
        if isKept, let kept = try store.confirmedRule(replacedBy: key) { throw RuleStoreError.alreadyConfirmed(kept.id!) }
        let provider = makeProvider(settings.providerCommand)
        let prompt = Prompt.build(instructions: settings.promptInstructions, request: request, redactor: redactor)
        lastPrompt = prompt
        let output = try await provider.explain(prompt)
        let answer = try LLMAnswer.parse(output)
        let rule = Rule(
            kind: request.kind, match: .exact, pattern: request.key,
            owner: answer.owner, purpose: answer.purpose, why: answer.why, care: answer.care, category: answer.category,
            risk: answer.risk, confidence: answer.confidence, source: .llm, identity: identity)
        return isKept ? try store.save(rule) : rule
    }
}
