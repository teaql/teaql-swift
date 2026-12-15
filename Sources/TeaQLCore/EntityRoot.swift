import Foundation

public struct EntityKey: Sendable, Hashable {
  public let entity: String
  public let id: TeaQLValue
  public init(entity: String, id: TeaQLValue) {
    precondition(!entity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    self.entity = entity
    self.id = id
  }
}

/// The provider committed, but a later caller edit still owns this ledger entry.
/// Reload the persisted object and reconcile that edit; do not replay the save.
public struct EntityCommitStateConflict: Error, Sendable, CustomStringConvertible {
  public let code = "ENTITY_PENDING_CHANGED_AFTER_COMMIT"
  public let originalKey: EntityKey
  public let persistedKey: EntityKey
  public let committedVersion: Int64
  public var description: String { "ENTITY_PENDING_CHANGED_AFTER_COMMIT: committed data must be reloaded before reconciling the preserved pending intention" }
}

/// Read-only provenance may survive replacement of a generated entity's ledger.
public final class TransactionReplayGuard: @unchecked Sendable {
  private let lock = NSLock()
  private var failure: (any Error)?

  package func fence(_ error: any Error) { lock.withLock { failure = error } }
  package func requireKnownState() throws {
    try lock.withLock { if let failure { throw failure } }
  }
}

/// Pending mutation ledger shared by one generated object graph.
public final class EntityRoot: @unchecked Sendable {
  private let lock = NSLock()
  private var changes: [EntityKey: TeaQLRecord] = [:]
  private var originalVersions: [EntityKey: Int64] = [:]
  private var newKeys: Set<EntityKey> = []
  private var deletedKeys: Set<EntityKey> = []
  private var traceChains: [EntityKey: [TraceNode]] = [:]
  private var localAuditReasons: [EntityKey: String] = [:]
  package let replayGuard = TransactionReplayGuard()

  public init() {}

  @_spi(Generated) public var transactionReplayProvenance: TransactionReplayGuard { replayGuard }

  package func fenceTransaction(_ error: any Error) {
    replayGuard.fence(error)
  }

  package func requireKnownTransactionState() throws {
    try replayGuard.requireKnownState()
  }

  public func set(_ key: EntityKey, field: String, value: TeaQLValue) {
    precondition(!field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    lock.lock(); defer { lock.unlock() }
    changes[key, default: [:]][field] = value
  }

  public func snapshot() -> [EntityKey: TeaQLRecord] {
    lock.lock(); defer { lock.unlock() }
    return changes
  }

  public func change(_ key: EntityKey) -> TeaQLRecord {
    lock.lock(); defer { lock.unlock() }; return changes[key] ?? [:]
  }

  // Short-lived graph undo, scoped to Context fields only. Do not replace a
  // caller's complete mutation snapshot, versions, trace or lifecycle flags.
  package func captureContextFields(_ key: EntityKey, fields: Set<String>) -> @Sendable () throws -> Void {
    let before = lock.withLock { (changes[key] ?? [:]).filter { fields.contains($0.key) } }
    return { [self] in lock.withLock {
      for field in fields { changes[key]?.removeValue(forKey: field) }
      if changes[key]?.isEmpty == true { changes.removeValue(forKey: key) }
      for (field, value) in before { changes[key, default: [:]][field] = value }
    } }
  }

  package func discardRestoredFields(_ key: EntityKey, snapshot: LoadedEntitySnapshot, descriptor: EntityDescriptor) {
    lock.withLock { discardRestoredFieldsLocked(key, snapshot: snapshot, descriptor: descriptor) }
  }
  private func discardRestoredFieldsLocked(_ key: EntityKey, snapshot: LoadedEntitySnapshot, descriptor: EntityDescriptor) {
      if snapshot.key == key,
        snapshot.version != 0,
        originalVersions[key] == snapshot.version,
        !newKeys.contains(key),
        !deletedKeys.contains(key),
        let pending = changes[key] {
        for (field, value) in pending {
          if let property = descriptor.property(named: field),
            field == (property.modelName ?? property.name),
            !property.isID,
            !property.isVersion {
            let aliases = [property.name, property.modelName ?? property.name, property.column]
            let known = aliases.compactMap { snapshot.record[$0] }
            if known.isEmpty || !(known.allSatisfy({ LoadedScalarRestoration.same(value, $0, property: property) })) {
              continue
            }
            changes[key]?.removeValue(forKey: field)
            continue
          }
          continue
        }
        if changes[key]?.isEmpty == true { changes.removeValue(forKey: key) }
        return
      }
      return
  }

  package struct MutationSnapshot: Sendable {
    let values: TeaQLRecord
    let version: Int64?
    let isNew: Bool
    let isDeleted: Bool
    let traceChain: [TraceNode]?
    let localAuditReason: String?
    func matches(_ other: Self) -> Bool {
      version == other.version && isNew == other.isNew && isDeleted == other.isDeleted
        && traceChain == other.traceChain && localAuditReason == other.localAuditReason
        && sameMutationRecord(values, other.values)
    }
  }

  package func mutationSnapshot(_ key: EntityKey) -> MutationSnapshot {
    lock.withLock { mutationSnapshotLocked(key) }
  }

  /// Publish runtime-validated Fix differences without overwriting a later
  /// caller edit or changing identity, version, trace or commit state.
  package func publishValidatedFix(_ values: TeaQLRecord, key: EntityKey,
    expected: MutationSnapshot, restoring snapshot: LoadedEntitySnapshot? = nil,
    descriptor: EntityDescriptor? = nil) throws -> MutationSnapshot {
    try lock.withLock {
      if !(expected.matches(mutationSnapshotLocked(key))) {
        throw MutationPolicyError.operationOutsideReviewedPlan
      }
      for (field, value) in values { changes[key, default: [:]][field] = value }
      if let snapshot, let descriptor { discardRestoredFieldsLocked(key, snapshot: snapshot, descriptor: descriptor) }
      return mutationSnapshotLocked(key)
    }
  }

  private func mutationSnapshotLocked(_ key: EntityKey) -> MutationSnapshot {
    MutationSnapshot(values: changes[key] ?? [:], version: originalVersions[key],
      isNew: newKeys.contains(key), isDeleted: deletedKeys.contains(key),
      traceChain: traceChains[key], localAuditReason: localAuditReasons[key])
  }

  /// Compare and clear under one lock. A setter racing a successful commit must
  /// retain its whole intention, including responsibility metadata and version.
  package func completeCommit(_ originalKey: EntityKey, to persistedKey: EntityKey,
    expected: MutationSnapshot, version: Int64) throws {
    try lock.withLock {
      if !(expected.matches(mutationSnapshotLocked(originalKey))) ||
        !(originalKey == persistedKey || (!hasPendingLocked(persistedKey)
                && originalVersions[persistedKey] == nil && traceChains[persistedKey] == nil
                && localAuditReasons[persistedKey] == nil)) {
        throw EntityCommitStateConflict(originalKey: originalKey, persistedKey: persistedKey,
          committedVersion: version)
      }
      try rekeyLocked(originalKey, to: persistedKey)
      clearEntityLocked(persistedKey)
      originalVersions[persistedKey] = version
    }
  }

  public func merge(from other: EntityRoot) throws {
    try requireKnownTransactionState()
    try other.requireKnownTransactionState()
    if other === self { return }
    let state = other.fullSnapshot()
    try importState(state)
  }

  /// Copy only a reached typed key. Never drain or rebind the source graph.
  public func mergeEntity(from other: EntityRoot, key: EntityKey) throws {
    try requireKnownTransactionState()
    try other.requireKnownTransactionState()
    if other === self { return }
    let state = other.fullSnapshot(key: key)
    try importState(state)
  }

  private func importState(_ state: State) throws {
    lock.lock(); defer { lock.unlock() }
    for (key, version) in state.versions { try validateVersion(key, incoming: version) }
    for (key, values) in state.changes { for (field, value) in values { changes[key, default: [:]][field] = value } }
    for (key, version) in state.versions { originalVersions[key] = version }
    newKeys.formUnion(state.newKeys); deletedKeys.formUnion(state.deletedKeys)
    for key in state.deletedKeys { changes.removeValue(forKey: key) }
    for (key, chain) in state.traces { traceChains[key] = chain }
    for (key, reason) in state.reasons { localAuditReasons[key] = reason }
  }

  private struct State {
    let changes: [EntityKey: TeaQLRecord]
    let versions: [EntityKey: Int64]
    let newKeys: Set<EntityKey>
    let deletedKeys: Set<EntityKey>
    let traces: [EntityKey: [TraceNode]]
    let reasons: [EntityKey: String]
  }

  private func fullSnapshot(key: EntityKey? = nil) -> State {
    lock.lock(); defer { lock.unlock() }
    if let key {
      return State(changes: changes[key].map { [key: $0] } ?? [:],
        versions: originalVersions[key].map { [key: $0] } ?? [:],
        newKeys: newKeys.contains(key) ? [key] : [],
        deletedKeys: deletedKeys.contains(key) ? [key] : [],
        traces: traceChains[key].map { [key: $0] } ?? [:],
        reasons: localAuditReasons[key].map { [key: $0] } ?? [:])
    }
    return State(changes: changes, versions: originalVersions, newKeys: newKeys,
      deletedKeys: deletedKeys, traces: traceChains, reasons: localAuditReasons)
  }

  public func rekey(_ oldKey: EntityKey, to newKey: EntityKey) throws {
    lock.lock(); defer { lock.unlock() }
    try rekeyLocked(oldKey, to: newKey)
  }

  private func rekeyLocked(_ oldKey: EntityKey, to newKey: EntityKey) throws {
    if oldKey == newKey { return }
    try validateVersion(newKey, incoming: originalVersions[oldKey])
    if let values = changes.removeValue(forKey: oldKey) { for (field, value) in values { changes[newKey, default: [:]][field] = value } }
    if let version = originalVersions.removeValue(forKey: oldKey) { originalVersions[newKey] = version }
    if newKeys.remove(oldKey) != nil { newKeys.insert(newKey) }
    if deletedKeys.remove(oldKey) != nil { deletedKeys.insert(newKey) }
    if let chain = traceChains.removeValue(forKey: oldKey) { traceChains[newKey] = chain }
    for (key, chain) in traceChains {
      traceChains[key] = chain.map { node in
        if node.name != oldKey.entity || node.entityID != oldKey.id { return node }
        return TraceNode(entity: node.entity, comment: node.comment, purpose: node.purpose,
          level: node.level, kind: node.kind, name: node.name, entityID: newKey.id)
      }
    }
    if let reason = localAuditReasons.removeValue(forKey: oldKey) { localAuditReasons[newKey] = reason }
  }

  public func clearEntity(_ key: EntityKey) {
    lock.lock(); defer { lock.unlock() }; clearEntityLocked(key)
  }

  private func clearEntityLocked(_ key: EntityKey) {
    changes.removeValue(forKey: key); newKeys.remove(key); deletedKeys.remove(key)
    traceChains.removeValue(forKey: key); localAuditReasons.removeValue(forKey: key)
  }

  public func setLocalAuditReason(_ key: EntityKey, reason: String) {
    lock.withLock { localAuditReasons[key] = reason }
  }
  public func localAuditReason(_ key: EntityKey) -> String? { lock.withLock { localAuditReasons[key] } }

  public func setTraceChain(_ key: EntityKey, chain: [TraceNode]) {
    lock.withLock { traceChains[key] = chain }
  }
  public func traceChain(_ key: EntityKey, fallback: TraceScopeToken) -> [TraceNode] {
    lock.withLock {
      if let chain = traceChains[key], !chain.isEmpty { return chain }
      return fallback.recover()
    }
  }

  public func setOriginalVersion(_ key: EntityKey, version: Int64) throws {
    lock.lock(); defer { lock.unlock() }
    try validateVersion(key, incoming: version)
    originalVersions[key] = version
  }

  public func acceptCommittedVersion(_ key: EntityKey, version: Int64) throws {
    try lock.withLock {
      if hasPendingLocked(key) {
        throw TeaQLError.execution("ENTITY_PENDING_CHANGES: clear committed changes before accepting a version")
      }
      originalVersions[key] = version
    }
  }

  public func hasPending(_ key: EntityKey) -> Bool {
    lock.withLock { hasPendingLocked(key) }
  }

  private func hasPendingLocked(_ key: EntityKey) -> Bool {
    newKeys.contains(key) || deletedKeys.contains(key) || !(changes[key]?.isEmpty ?? true)
  }

  private func validateVersion(_ key: EntityKey, incoming: Int64?) throws {
    if let incoming, let original = originalVersions[key], incoming != original {
      throw TeaQLError.execution("ENTITY_VERSION_CONFLICT: \(key.entity) has loaded versions \(original) and \(incoming)")
    }
  }

  public func originalVersion(_ key: EntityKey) -> Int64? {
    lock.lock(); defer { lock.unlock() }; return originalVersions[key]
  }

  public func markAsNew(_ key: EntityKey) { lock.lock(); defer { lock.unlock() }; newKeys.insert(key) }
  public func markAsPersisted(_ key: EntityKey) { lock.lock(); defer { lock.unlock() }; newKeys.remove(key); deletedKeys.remove(key) }
  public func isNew(_ key: EntityKey) -> Bool { lock.lock(); defer { lock.unlock() }; return newKeys.contains(key) }
  public func markAsDeleted(_ key: EntityKey) {
    lock.lock(); defer { lock.unlock() }; changes.removeValue(forKey: key); deletedKeys.insert(key)
  }
  public func isDeleted(_ key: EntityKey) -> Bool { lock.lock(); defer { lock.unlock() }; return deletedKeys.contains(key) }

  public func clearCommitted() {
    lock.lock(); defer { lock.unlock() }
    changes.removeAll(); newKeys.removeAll(); deletedKeys.removeAll(); traceChains.removeAll(); localAuditReasons.removeAll()
  }
}
