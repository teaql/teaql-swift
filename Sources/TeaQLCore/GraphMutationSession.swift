import Foundation

/// Persistence succeeded; downstream cleanup or audit delivery failed. Retrying the
/// mutation itself would be wrong. Causes remain available to trusted code.
public struct GraphCommittedError: Error, Sendable, CustomStringConvertible {
  public let committed = true
  public let causes: [any Error]
  public var description: String { "Graph committed; \(causes.count) completion callbacks or audit deliveries failed" }
  package init(causes: [any Error]) { self.causes = causes }
}

/// Immutable responsibility branch. No push/pop state lives on UserContext.
public final class TraceScopeToken: Sendable {
  public let parent: TraceScopeToken?
  public let node: TraceNode
  fileprivate let owner: UUID?

  public convenience init(parent: TraceScopeToken? = nil, key: EntityKey, reason: String) throws {
    try self.init(parent: parent, key: key, reason: reason, owner: nil)
  }

  fileprivate init(parent: TraceScopeToken?, key: EntityKey, reason: String, owner: UUID?) throws {
    _ = try MutationIntent(comment: reason)
    self.parent = parent
    self.owner = owner
    self.node = TraceNode(entity: key.entity, comment: reason, purpose: "",
      kind: "auditReason", name: key.entity, entityID: key.id)
  }

  public func recover() -> [TraceNode] {
    var result: [TraceNode] = []
    var cursor: TraceScopeToken? = self
    while let scope = cursor { result.append(scope.node); cursor = scope.parent }
    return result.reversed().enumerated().map { index, node in
      TraceNode(entity: node.entity, comment: node.comment, purpose: node.purpose,
        level: index, kind: node.kind, name: node.name, entityID: node.entityID)
    }
  }

  public func assigning(_ originalKey: EntityKey, to savedKey: EntityKey) throws -> TraceScopeToken {
    if node.name != originalKey.entity || node.entityID != originalKey.id { return self }
    return try TraceScopeToken(parent: parent, key: savedKey, reason: node.comment, owner: owner)
  }
}

/// One explicit graph invocation. Generated traversal passes both this session
/// and immutable parent tokens; independent roots never implicitly join it.
@_spi(Generated) public enum GraphMutationTraversal: Hashable, Sendable {
  case preflight, write
}

public final class GraphMutationSession: @unchecked Sendable {
  private let id = UUID()
  public let intent: MutationIntent
  public let fixTime: Date
  let checkerConfiguration: CheckerMessageConfiguration?
  let checkerOrigin: String?
  package let policy: MutationPolicyCoordinator
  package let preparedMutations = PreparedGraphMutations()
  private let lock = NSLock()
  private var active = true
  private var preparing = false
  private var commitActions: [@Sendable () throws -> Void] = []
  private var rollbackActions: [@Sendable () throws -> Void] = []
  private var auditEvents: [(AuditEvent, [TeaQLValue])] = []
  private var privacyValues: [TeaQLValue] = []
  private var loadedProvenance: SQLExecutionMetadata?
  private var fixEvidence: [FixEvidence] = []
  private var persistedRecords: [EntityKey: TeaQLRecord] = [:]
  private var replayGuards: [ObjectIdentifier: TransactionReplayGuard] = [:]
  private var readbackLedgers: [EntityRoot] = []
  private struct VisitKey: Hashable {
    let ledger: ObjectIdentifier
    let entity: EntityKey
  }
  private struct Visit {
    // Retain the ledger for this invocation so an ObjectIdentifier cannot be reused.
    let ledger: EntityRoot
    let descriptor: EntityDescriptor
    let version: Int64
    let values: TeaQLRecord
  }
  private var visits: [GraphMutationTraversal: [VisitKey: Visit]] = [:]

  package init(intent: MutationIntent, policy: MutationPolicyCoordinator, fixTime: Date,
    checkerConfiguration: CheckerMessageConfiguration? = nil, checkerOrigin: String? = nil) {
    self.intent = intent; self.policy = policy; self.fixTime = fixTime
    self.checkerConfiguration = checkerConfiguration; self.checkerOrigin = checkerOrigin
  }

  package func ensureActive() throws {
    try lock.withLock {
      if !active { throw TeaQLError.execution("Graph Mutation Session is already closed") }
    }
  }

  package func beginPreparation() throws {
    try ensureActive()
    preparedMutations.requireSnapshots()
    lock.withLock { preparing = true }
  }

  package func endPreparation() throws {
    try ensureActive()
    try preparedMutations.sealAndValidate()
    lock.withLock { preparing = false }
  }

  package func requireProviderAccess() throws {
    try ensureActive()
    try lock.withLock {
      if preparing { throw TeaQLError.execution("GRAPH_PREPARATION_CANNOT_ACCESS_PROVIDER") }
    }
  }

  /// Value copies of one generated entity share a ledger and temporary identity.
  /// Reaching that entity twice is not a second operation. Keep the phases and
  /// invocations separate; never silently merge conflicting versions or values.
  @_spi(Generated) public func visitEntity<E: TeaQLMutationRootedEntity>(
    _ entity: E, phase: GraphMutationTraversal
  ) throws -> Bool {
    try lock.withLock {
      if !active || !(preparing == (phase == .preflight)) {
        throw TeaQLError.execution("GRAPH_TRAVERSAL_OUTSIDE_PHASE")
      }
      let ledger = entity.teaqlEntityRoot, key = entity.teaqlEntityKey
      let replayGuard = ledger.replayGuard
      replayGuards[ObjectIdentifier(replayGuard)] = replayGuard
      if let origin = entity.teaqlReplayProvenance { replayGuards[ObjectIdentifier(origin)] = origin }
      let identity = VisitKey(ledger: ObjectIdentifier(ledger), entity: key)
      let values = pendingMutationRecord(entity, rooted: entity)
      if let prior = visits[phase]?[identity] {
        if prior.descriptor != E.descriptor ||
          prior.version != entity.version ||
          !(sameMutationRecord(prior.values, values)) {
          throw MutationPolicyError.operationOutsideReviewedPlan
        }
        return false
      }
      visits[phase, default: [:]][identity] = Visit(ledger: ledger,
        descriptor: E.descriptor, version: entity.version, values: values)
      return true
    }
  }

  /// One invocation owns these authoritative readbacks; they never live on
  /// UserContext or on a generated entity and cannot authorize another write.
  package func recordPersisted(_ mutation: Mutation, result: MutationResult, sourceKey: EntityKey?, sourceLedger: EntityRoot? = nil) throws {
    try lock.withLock {
      if !(active && !preparing) { throw TeaQLError.execution("GRAPH_READBACK_OUTSIDE_EXECUTION") }
      if result.affectedRows > 0, let record = result.persistedRecord {
        try preparedMutations.recordAssignedID(mutation, result: result, ledger: sourceLedger, source: sourceKey)
        let property = mutation.entity.idProperty
        let aliases = property.map { [$0.name, $0.modelName ?? $0.name, $0.column] } ?? ["id"]
        let id = aliases.lazy.compactMap({ record[$0] }).first
          ?? result.generatedValues["id"] ?? mutation.id
        if let sourceKey, sourceKey.entity != mutation.entity.name {
          throw TeaQLError.execution("GRAPH_READBACK_ENTITY_MISMATCH")
        }
        if let id { persistedRecords[EntityKey(entity: mutation.entity.name, id: id)] = record }
        if let sourceKey { persistedRecords[sourceKey] = record }
        return
      }
      return
    }
  }

  package func track(_ ledger: EntityRoot?) {
    trackProvenance(ledger?.replayGuard)
  }

  package func trackProvenance(_ guardForReplay: TransactionReplayGuard?) {
    if let guardForReplay {
      lock.withLock { replayGuards[ObjectIdentifier(guardForReplay)] = guardForReplay }
      return
    }
    return
  }

  package func trackReadback(_ ledger: EntityRoot?) {
    if let ledger {
      lock.withLock { readbackLedgers.append(ledger) }
      return
    }
    return
  }

  @_spi(Generated) public func readback() throws -> GraphReadback {
    try lock.withLock {
      if !(active && !preparing) { throw TeaQLError.execution("GRAPH_READBACK_OUTSIDE_EXECUTION") }
      let readback = GraphReadback(records: persistedRecords)
      if !persistedRecords.isEmpty { readbackLedgers.append(readback.root) }
      return readback
    }
  }

  public func scope(key: EntityKey, localReason: String? = nil,
                    parent: TraceScopeToken? = nil) throws -> TraceScopeToken {
    try ensureActive()
    if let parent {
      if parent.owner != id {
        throw TeaQLError.execution("Trace scope belongs to a different Graph Mutation Session")
      }
      if let localReason, (try? MutationIntent(comment: localReason)) != nil {
        return try TraceScopeToken(parent: parent, key: key, reason: localReason, owner: id)
      }
      return parent
    }
    return try TraceScopeToken(parent: nil, key: key, reason: intent.comment, owner: id)
  }

  public func afterCommit(_ action: @escaping @Sendable () throws -> Void) throws {
    try lock.withLock {
      if !active { throw TeaQLError.execution("Graph Mutation Session is already closed") }
      commitActions.append(action)
    }
  }

  public func afterRollback(_ action: @escaping @Sendable () throws -> Void) throws {
    try lock.withLock {
      if !active { throw TeaQLError.execution("Graph Mutation Session is already closed") }
      rollbackActions.append(action)
    }
  }

  package func recordFixEvidence(_ value: FixEvidence) { lock.withLock { fixEvidence.append(value) } }
  package func recordProvenance(_ values: [TeaQLValue]) { lock.withLock { privacyValues.append(contentsOf: values) } }
  package func recordLoadedProvenance(_ source: SQLExecutionMetadata) {
    lock.withLock { loadedProvenance = LogPrivacy.inheritIntent(source, inherited: loadedProvenance) }
  }
  package func bufferAudit(_ event: AuditEvent, values: [TeaQLValue]) throws {
    try lock.withLock {
      if !active { throw TeaQLError.execution("Graph Mutation Session is already closed") }
      auditEvents.append((event, values)); privacyValues.append(contentsOf: values)
    }
  }
  package var intentProvenance: SQLExecutionMetadata {
    lock.withLock {
      let current = SQLExecutionMetadata(operation: .select, parameterizedSQL: "", parameters: privacyValues,
        debugSQL: "", elapsedMicros: 0, resultSummary: "",
        parameterLogPolicies: Array(repeating: .unknown, count: privacyValues.count), generatedSQL: true)
      return LogPrivacy.inheritIntent(current, inherited: loadedProvenance)!
    }
  }
  package struct Completion: Sendable {
    let commitActions: [@Sendable () throws -> Void]
    let rollbackActions: [@Sendable () throws -> Void]
    let events: [AuditEvent]
    let evidence: [FixEvidence]
    let replayGuards: [TransactionReplayGuard]
    let readbacks: [EntityRoot]

    func rollback() {
      for action in rollbackActions.reversed() { try? action() }
      for ledger in readbacks { ledger.fenceTransaction(TransactionReadbackRolledBack()) }
    }

    func fence() {
      for guardForReplay in replayGuards { guardForReplay.fence(TransactionOutcomeUnknown()) }
      for ledger in readbacks { ledger.fenceTransaction(TransactionOutcomeUnknown()) }
    }
  }

  package func finish(succeeded: Bool) -> Completion {
    lock.withLock {
      precondition(active)
      active = false
      preparedMutations.clear()
      let oldSecrets = loadedProvenance.map(LogPrivacy.privateValues) ?? []
      let events = succeeded ? auditEvents.map { event, values in
        AuditEvent(entity: event.entity, entityID: event.entityID, operation: event.operation,
          reason: LogPrivacy.scrub(event.reason, values: privacyValues + values + oldSecrets), actor: event.actor,
          category: event.category, occurredAt: event.occurredAt,
          mutationGovernance: event.mutationGovernance,
          mutationLineage: TraceChain.maskLineage(event.mutationLineage ?? [], values: privacyValues + values + oldSecrets))
      } : []
      let completion = Completion(commitActions: succeeded ? commitActions : [], rollbackActions: rollbackActions,
        events: events, evidence: fixEvidence, replayGuards: Array(replayGuards.values), readbacks: readbackLedgers)
      commitActions = []; rollbackActions = []; auditEvents = []; privacyValues = []; loadedProvenance = nil
      persistedRecords = [:]
      visits = [:]
      replayGuards = [:]; readbackLedgers = []
      return completion
    }
  }
}

/// Shared provider coordination only; never owns lineage or graph callbacks.
package final class GraphTransactionGate: @unchecked Sendable {
  package enum Reentry { @TaskLocal static var active: Set<UUID> = [] }
  package enum Preparation { @TaskLocal static var active: Set<UUID> = [] }
  package let id = UUID()
  private let lock = NSLock()
  private var occupied = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var retainedFixEvidence: [FixEvidence] = []

  package init() {}

  package func acquire() async {
    while true {
      if lock.withLock({ if occupied { return false }; occupied = true; return true }) { return }
      await withCheckedContinuation { continuation in
        let resume = lock.withLock {
          if !occupied { return true }; waiters.append(continuation); return false
        }
        if resume { continuation.resume() }
      }
    }
  }
  package func release(evidence: [FixEvidence]) {
    let waiter = lock.withLock {
      retainedFixEvidence = evidence; occupied = false
      return waiters.isEmpty ? nil : waiters.removeFirst()
    }
    waiter?.resume()
  }
  // A synchronous standalone preflight does not acquire provider coordination.
  // Retaining its completed receipt must not release another call's gate.
  package func retainFixEvidence(_ evidence: [FixEvidence]) {
    lock.withLock { retainedFixEvidence = evidence }
  }
  package var lastFixEvidence: [FixEvidence] { lock.withLock { retainedFixEvidence } }
}
