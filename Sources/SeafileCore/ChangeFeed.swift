import Foundation

/// Turns "library moved from commit A to commit B" into ordered change lists for the identity map.
///
/// Diffing A and B directly loses a folder rename when the folder's contents also changed in between
/// (its object id differs, so nothing pairs it). Seafile makes one commit per web or client operation,
/// so we walk the commit chain and diff each step: every step is small and renames pair exactly.
/// Long gaps (over `maxSteps`), merge commits and unknown ancestry fall back to one direct diff, which is
/// still correct, only less precise about identity (ADR-001).
public struct ChangeFeed: Sendable {
    public let client: SeafileClient
    public let repo: RepoID
    public let source: RemoteDirectorySource
    public var maxSteps = 64

    public init(client: SeafileClient, repo: RepoID, source: RemoteDirectorySource) {
        self.client = client; self.repo = repo; self.source = source
    }

    public struct Step: Sendable {
        public var from: ObjectID?   // commit id (nil = from nothing: first enumeration)
        public var to: ObjectID
        public var changes: [TreeChange]
        /// One diff across several commits (a long gap or a merge), not one commit's change.
        public var direct = false
    }

    public func changes(since known: ObjectID?, to head: ObjectID) async throws -> [Step] {
        if known == head { return [] }
        try await source.prefetch(head: head, known: known)
        let headCommit = try await client.commit(repo, head)
        guard let known else {
            return [Step(from: nil, to: head, changes: try await TreeDiff(source: source).diff(old: nil, new: headCommit.rootID))]
        }
        // Walk back from head to known along first parents.
        var chain: [Commit] = [headCommit]
        var cur = headCommit
        var linear = true
        while cur.parentID != known {
            guard cur.secondParentID == nil, let p = cur.parentID, chain.count < maxSteps else { linear = false; break }
            cur = try await client.commit(repo, p)
            chain.append(cur)
        }
        if linear && cur.secondParentID != nil { linear = false }
        let knownCommit = try await client.commit(repo, known)
        guard linear else {
            return [Step(from: known, to: head, changes: try await TreeDiff(source: source).diff(old: knownCommit.rootID, new: headCommit.rootID), direct: true)]
        }
        var steps: [Step] = []
        var prev = knownCommit
        for c in chain.reversed() {
            let ch = try await TreeDiff(source: source).diff(old: prev.rootID, new: c.rootID)
            if !ch.isEmpty { steps.append(Step(from: prev.id, to: c.id, changes: ch)) }
            prev = c
        }
        return steps
    }
}
