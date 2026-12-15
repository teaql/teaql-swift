import Foundation

public struct RequestIntentError: Error, Sendable, Equatable, CustomStringConvertible {
  public let code: String
  public let field: String
  public let requestKind: String
  public init(code: String, field: String, requestKind: String) {
    self.code = code; self.field = field; self.requestKind = requestKind
  }
  public var description: String {
    "\(code): \(requestKind) request requires a non-blank \(field); supply it on this request"
  }
}

// Rust Unicode White_Space semantics. Foundation's character sets are not the
// contract: BOM and zero-width space are not blank intent, NEL is blank intent.
private func requiredIntent(_ text: String?, kind: String, field: String) throws -> String {
  func whitespace(_ value: UInt32) -> Bool {
    switch value {
    case 0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A,
      0x2028, 0x2029, 0x202F, 0x205F, 0x3000: true
    default: false
    }
  }
  if let text, !text.unicodeScalars.allSatisfy({ whitespace($0.value) }) {
    return text
  }
  throw RequestIntentError(code: field == "purpose" ? "QUERY_PURPOSE_REQUIRED" : "REQUEST_COMMENT_REQUIRED",
    field: field, requestKind: kind)
}

public struct QueryIntent: Sendable, Hashable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
  public let comment: String
  public let purpose: String
  public init(comment: String?, purpose: String?) throws {
    self.comment = try requiredIntent(comment, kind: "query", field: "comment")
    self.purpose = try requiredIntent(purpose, kind: "query", field: "purpose")
  }
  private enum CodingKeys: String, CodingKey { case comment, purpose }
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(comment: try? values.decode(String.self, forKey: .comment),
      purpose: try? values.decode(String.self, forKey: .purpose))
  }
  public var description: String { "QueryIntent(<redacted>)" }
  public var debugDescription: String { description }
}

public struct MutationIntent: Sendable, Hashable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
  public let comment: String
  public var auditReason: String { comment }
  public init(comment: String?) throws {
    self.comment = try requiredIntent(comment, kind: "mutation", field: "comment")
  }
  private enum CodingKeys: String, CodingKey { case comment }
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(comment: try? values.decode(String.self, forKey: .comment))
  }
  public func readbackIntent() throws -> QueryIntent {
    try QueryIntent(comment: comment, purpose: "verify the persisted mutation result")
  }
  public var description: String { "MutationIntent(<redacted>)" }
  public var debugDescription: String { description }
}

/// Request ownership is independent of Context, optional trace and builder copies.
public struct QueryRequest: Sendable {
  private let payload: SelectQuery
  public let intent: QueryIntent
  public let originEntity: String
  public let scope: QueryRequestScope
  private let invalidOwner: Bool
  public init(query: SelectQuery) throws {
    let scope = try query.requestScope ?? QueryRequestScope(entity: query.entity.name,
      intent: QueryIntent(comment: query.comment, purpose: query.purpose))
    self = try Self(query: query, scope: scope, originEntity: scope.root.entity).bindingTree()
  }
  public init(query: SelectQuery, intent: QueryIntent) {
    self.init(query: query, scope: QueryRequestScope(entity: query.entity.name, intent: intent),
      originEntity: query.entity.name)
  }
  private init(query: SelectQuery, scope: QueryRequestScope, originEntity: String) {
    self.payload = query
    self.invalidOwner = query.requestScope.map { $0.root !== scope.root } ?? false
    self.scope = scope
    self.intent = try! QueryIntent(comment: scope.comment, purpose: scope.purpose)
    self.originEntity = originEntity
  }
  public var query: SelectQuery {
    var value = payload
    value.comment = intent.comment
    value.purpose = intent.purpose
    value.requestScope = scope
    return value
  }
  public func withQuery(_ query: SelectQuery) -> Self {
    Self(query: query, scope: scope, originEntity: originEntity)
  }
  package func derive(_ query: SelectQuery, scope: QueryRequestScope) -> Self {
    Self(query: query, scope: scope, originEntity: originEntity)
  }
  package func derive(_ query: SelectQuery) throws -> Self {
    if let child = query.requestScope, child !== scope, child.root === scope.root {
      return derive(query, scope: child)
    }
    throw TeaQLError.execution("QUERY_SCOPE_OWNER_MISMATCH")
  }
  package func bindingTree() throws -> Self {
    if invalidOwner { throw TeaQLError.execution("QUERY_SCOPE_OWNER_MISMATCH") }
    func bind(_ body: SelectQuery, _ owner: QueryRequestScope, depth: Int = 0) throws -> SelectQuery {
      if !(depth < 128) { throw TeaQLError.execution("QUERY_SCOPE_DEPTH_EXCEEDED") }
      var result = body
      result.requestScope = owner; result.comment = owner.comment; result.purpose = owner.purpose
      func local(_ query: SelectQuery) -> String? {
        query.requestScope?.explicitComment ?? (query.requestScope == nil ? query.comment : nil)
      }
      func ownedChild(_ child: SelectQuery, operation: QueryOperation?) throws -> QueryRequestScope {
        if let captured = child.requestScope, captured !== owner, captured.root === owner.root {
          var cursor = captured.parent
          while let current = cursor {
            if current === owner { return captured }; cursor = current.parent
          }
          if owner.parent?.isFacet == true && captured.parent === owner.parent { return captured }
        }
        let parent = operation.map(owner.derive) ?? owner.helper(entity: body.entity.name, comment: "load relation")
        return try parent.child(entity: child.entity.name, comment: local(child))
      }
      result.relations = try body.relations.map { relation in
        let child = relation.query.makeQuery()
        return RelationLoad(name: relation.name, localKey: relation.localKey, foreignKey: relation.foreignKey,
          many: relation.many, query: try bind(child, ownedChild(child, operation: relation.operation), depth: depth + 1),
          traceName: relation.traceName, operation: relation.operation)
      }
      result.facets = try body.facets.map { facet in
        let child = facet.query.makeQuery()
        let parent = owner.facet(facet.operation, relation: facet.relationName, alias: facet.name)
        let nested = try parent.child(entity: child.entity.name, comment: local(child))
        return FacetRequest(name: facet.name, relationName: facet.relationName,
          query: try bind(child, nested, depth: depth + 1), includeAllFacets: facet.includeAllFacets,
          operation: facet.operation)
      }
      result.relationAggregates = try body.relationAggregates.map { aggregate in
        let child = aggregate.query.makeQuery()
        let nested: QueryRequestScope
        func nestedScope() throws -> QueryRequestScope {
          if let facet = owner.parent, facet.isFacet {
            let helper = facet.helper(entity: child.entity.name, comment: "aggregate \(facet.relation)")
            if let comment = local(child) {
              return try helper.child(entity: child.entity.name, comment: comment)
            }
            return helper
          }
          if let operation = aggregate.operation, local(child) == nil {
            return owner.derive(operation)
          }
          return try ownedChild(child, operation: aggregate.operation)
        }
        nested = try nestedScope()
        return RelationAggregateLoad(relationName: aggregate.relationName, foreignKey: aggregate.foreignKey,
          alias: aggregate.alias, query: try bind(child, nested, depth: depth + 1),
          singleResult: aggregate.singleResult, operation: aggregate.operation)
      }
      return result
    }
    return withQuery(try bind(query, scope))
  }
}

/// The root comment is the audit reason; no second required purpose is added.
public struct MutationRequest: Sendable {
  private let payload: Mutation
  public let intent: MutationIntent
  public init(mutation: Mutation) throws {
    self.init(mutation: try mutation.validatedForExecution(), intent: try MutationIntent(comment: mutation.auditReason))
  }
  public init(mutation: Mutation, comment: String?) throws {
    try MutationVersion.validate(mutation)
    self.init(mutation: mutation, intent: try MutationIntent(comment: comment))
  }
  public init(mutation: Mutation, intent: MutationIntent) {
    self.payload = mutation
    self.intent = intent
  }
  public var mutation: Mutation {
    var value = payload
    value.auditReason = intent.auditReason
    if value.mutationLineage?.isEmpty != false {
      value.mutationLineage = [TraceNode(entity: value.entity.name, comment: intent.auditReason,
        purpose: "", kind: "auditReason", entityID: value.id
          ?? value.entity.idProperty.flatMap { value.values[$0.name] })]
    }
    return value
  }
  public func withMutation(_ mutation: Mutation) -> Self { Self(mutation: mutation, intent: intent) }
}

/// A graph callback cannot use a child's reason to fill a missing root reason.
public struct GraphMutationRequest: Sendable {
  public let intent: MutationIntent
  public init(comment: String?) throws { intent = try MutationIntent(comment: comment) }
}

/// A batch owns its root intent independently of annotated children. Values
/// are snapshots; Context executes every item in one explicit graph session.
public struct MutationBatchRequest: Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
  private let payload: [Mutation]
  public let intent: MutationIntent

  public init(mutations: [Mutation], comment: String?) throws {
    intent = try MutationIntent(comment: comment)
    payload = mutations
  }

  private enum CodingKeys: String, CodingKey { case comment, mutations }
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    // Root validation precedes even decoding children. A trace or child reason
    // cannot substitute for the required property.
    intent = try MutationIntent(comment: try? values.decode(String.self, forKey: .comment))
    payload = try values.decode([Mutation].self, forKey: .mutations)
  }
  public func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(intent.comment, forKey: .comment)
    try values.encode(payload, forKey: .mutations)
  }

  public var mutations: [Mutation] {
    payload.map { source in
      let local = (try? MutationIntent(comment: source.auditReason)) ?? intent
      var item = MutationRequest(mutation: source, intent: local).mutation
      var lineage = item.mutationLineage ?? []
      // Like Rust's native batch, a container has no entity identity of its
      // own. Materialize its reason using the item's first responsibility type.
      // Repeated root text is one semantic slot and retains the original ID.
      if let first = lineage.first(where: { $0.kind.lowercased() == "auditreason" }),
         first.comment != intent.comment {
        lineage.insert(TraceNode(entity: first.entity, comment: intent.comment,
          purpose: "", kind: "auditReason", name: first.name), at: 0)
      }
      item.mutationLineage = lineage.enumerated().map { index, node in
        TraceNode(entity: node.entity, comment: node.comment, purpose: node.purpose,
          level: index, kind: node.kind, name: node.name, entityID: node.entityID)
      }
      item.auditReason = intent.comment
      return item
    }
  }

  public var description: String { "MutationBatchRequest(items: \(payload.count), intent: <redacted>)" }
  public var debugDescription: String { description }
}
