import Foundation

public indirect enum TeaQLExpression: Sendable, Hashable, Codable {
  case equal(String, TeaQLValue)
  case notEqual(String, TeaQLValue)
  case greaterThan(String, TeaQLValue)
  case greaterThanOrEqual(String, TeaQLValue)
  case lessThan(String, TeaQLValue)
  case lessThanOrEqual(String, TeaQLValue)
  case between(String, TeaQLValue, TeaQLValue)
  case contains(String, String)
  case notContains(String, String)
  case startsWith(String, String)
  case notStartsWith(String, String)
  case endsWith(String, String)
  case notEndsWith(String, String)
  case soundingLike(String, String)
  case inList(String, [TeaQLValue])
  case notInList(String, [TeaQLValue])
  case inSubquery(String, RelationQueryPlan, String)
  case notInSubquery(String, RelationQueryPlan, String)
  case isNull(String)
  case isNotNull(String)
  case and([TeaQLExpression])
  case or([TeaQLExpression])
}

public enum SortDirection: String, Sendable, Codable { case ascending, descending }

public struct OrderBy: Sendable, Hashable, Codable {
  public let field: String
  public let direction: SortDirection

  public init(_ field: String, _ direction: SortDirection) {
    self.field = field
    self.direction = direction
  }
}

public enum AggregateFunction: String, Sendable, Hashable, Codable {
  case count, min, max, sum, avg
}

public struct QueryAggregate: Sendable, Hashable, Codable {
  public let function: AggregateFunction
  public let field: String
  public let alias: String

  public init(_ function: AggregateFunction, field: String, alias: String) {
    self.function = function
    self.field = field
    self.alias = alias
  }
}

public struct RelationLoad: Sendable, Hashable, Codable {
  public private(set) var operation: QueryOperation? = nil
  private enum CodingKeys: String, CodingKey { case name, traceName, localKey, foreignKey, many, query }
  /// Hydration result key, which may differ from the logical model relation.
  public let name: String
  public let traceName: String?
  public let localKey: String
  public let foreignKey: String
  public let many: Bool
  public let query: RelationQueryPlan

  public init(
    name: String, localKey: String, foreignKey: String, many: Bool, query: SelectQuery,
    traceName: String? = nil, operation: QueryOperation? = nil
  ) {
    self.name = name
    self.traceName = traceName
    self.operation = operation
    self.localKey = localKey
    self.foreignKey = foreignKey
    self.many = many
    self.query = RelationQueryPlan(query)
  }
}

public struct RelationAggregateLoad: Sendable, Hashable, Codable {
  public private(set) var operation: QueryOperation? = nil
  private enum CodingKeys: String, CodingKey { case relationName, foreignKey, alias, query, singleResult, isStatsFrom }
  public let relationName: String
  public let foreignKey: String
  public let alias: String
  public let query: RelationQueryPlan
  public let singleResult: Bool
  public let isStatsFrom: Bool?

  public init(
    relationName: String, foreignKey: String, alias: String, query: SelectQuery,
    singleResult: Bool = true, operation: QueryOperation? = nil, isStatsFrom: Bool? = nil
  ) {
    self.relationName = relationName
    self.foreignKey = foreignKey
    self.alias = alias
    self.query = RelationQueryPlan(query)
    self.singleResult = singleResult
    self.isStatsFrom = isStatsFrom
    self.operation = operation
  }
}

/// An owned child-query snapshot. Arrays break the recursive value layout while
/// preserving nested loading plans; no ambient Context graph is retained.
public struct RelationQueryPlan: Sendable, Hashable, Codable {
  public static func == (left: Self, right: Self) -> Bool { left.makeQuery() == right.makeQuery() }
  public func hash(into hasher: inout Hasher) { makeQuery().hash(into: &hasher) }
  public let comment: String?
  public let purpose: String?
  package var requestScope: QueryRequestScope? = nil
  package var pageCountOperation: QueryOperation? = nil
  private enum CodingKeys: String, CodingKey {
    case entity, filter, orderBy, offset, limit, hardLimit, projection, groupBy, groupByAliases, aggregates,
      partitionBy, topNProbeParentThreshold, relations, relationAggregates, facets, comment, purpose
  }
  public let entity: EntityDescriptor
  public let filter: TeaQLExpression?
  public let orderBy: [OrderBy]
  public let offset: Int
  public let limit: Int?
  public let hardLimit: Int
  public let projection: [String]
  public let groupBy: [String]
  public let groupByAliases: [String: String]?
  public let aggregates: [QueryAggregate]
  public let partitionBy: String?
  public let topNProbeParentThreshold: Int?
  private let relations: [RelationLoad]?
  private let relationAggregates: [RelationAggregateLoad]?
  private let facets: [FacetRequest]?

  public init(_ query: SelectQuery) {
    comment = query.comment; purpose = query.purpose
    requestScope = query.requestScope; pageCountOperation = query.pageCountOperation
    entity = query.entity
    filter = query.filter
    orderBy = query.orderBy
    offset = query.offset
    limit = query.limit
    hardLimit = query.hardLimit
    projection = query.projection
    groupBy = query.groupBy
    groupByAliases = query.groupByAliases
    aggregates = query.aggregates
    partitionBy = query.partitionBy
    topNProbeParentThreshold = query.topNProbeParentThreshold
    relations = query.relations
    relationAggregates = query.relationAggregates
    facets = query.facets
  }

  public func makeQuery() -> SelectQuery {
    var query = SelectQuery(entity: entity)
    query.filter = filter
    query.orderBy = orderBy
    query.offset = offset
    query.limit = limit
    query.hardLimit = hardLimit
    query.projection = projection
    query.groupBy = groupBy
    query.groupByAliases = groupByAliases
    query.aggregates = aggregates
    query.partitionBy = partitionBy
    query.topNProbeParentThreshold = topNProbeParentThreshold
    query.relations = relations ?? []
    query.relationAggregates = relationAggregates ?? []
    query.facets = facets ?? []
    query.comment = comment; query.purpose = purpose
    query.requestScope = requestScope; query.pageCountOperation = pageCountOperation
    return query
  }
}

public struct FacetRequest: Sendable, Hashable, Codable {
  public private(set) var operation: QueryOperation? = nil
  private enum CodingKeys: String, CodingKey { case name, relationName, query, includeAllFacets }
  public let name: String
  public let relationName: String
  public let query: RelationQueryPlan
  public let includeAllFacets: Bool

  public init(
    name: String, relationName: String, query: SelectQuery, includeAllFacets: Bool = true,
    operation: QueryOperation? = nil
  ) {
    self.name = name
    self.relationName = relationName
    self.query = RelationQueryPlan(query)
    self.includeAllFacets = includeAllFacets
    self.operation = operation
  }
}

public struct SelectQuery: Sendable, Hashable, Codable {
  public static func == (left: Self, right: Self) -> Bool {
    left.entity == right.entity && left.filter == right.filter && left.orderBy == right.orderBy
      && left.offset == right.offset && left.limit == right.limit && left.hardLimit == right.hardLimit
      && left.projection == right.projection && left.groupBy == right.groupBy && left.groupByAliases == right.groupByAliases && left.aggregates == right.aggregates
      && left.partitionBy == right.partitionBy && left.relations == right.relations
      && left.relationAggregates == right.relationAggregates && left.facets == right.facets
      && left.comment == right.comment && left.purpose == right.purpose && left.tracePath == right.tracePath
      && left.continuousPage == right.continuousPage && left.idSetPagination == right.idSetPagination
      && left.topNProbeParentThreshold == right.topNProbeParentThreshold
      && left.pageCountOperation == right.pageCountOperation
  }
  public func hash(into hasher: inout Hasher) {
    hasher.combine(entity); hasher.combine(filter); hasher.combine(orderBy); hasher.combine(offset)
    hasher.combine(limit); hasher.combine(hardLimit); hasher.combine(projection); hasher.combine(groupBy)
    hasher.combine(groupByAliases); hasher.combine(aggregates); hasher.combine(partitionBy); hasher.combine(relations); hasher.combine(relationAggregates)
    hasher.combine(facets); hasher.combine(comment); hasher.combine(purpose); hasher.combine(tracePath)
    hasher.combine(continuousPage); hasher.combine(idSetPagination); hasher.combine(topNProbeParentThreshold)
    hasher.combine(pageCountOperation)
  }
  package var requestScope: QueryRequestScope? = nil
  public var pageCountOperation: QueryOperation? = nil
  // Only a derived stats query may rank grouped rows within the parent partition.
  package var statsFromPartition = false
  public var traceChain: [TraceNode] { requestScope?.recover() ?? [] }
  private enum CodingKeys: String, CodingKey {
    case entity, filter, orderBy, offset, limit, hardLimit, projection, groupBy, groupByAliases, aggregates,
      partitionBy, relations, relationAggregates, facets, comment, purpose, tracePath,
      continuousPage, idSetPagination, topNProbeParentThreshold
  }
  public static let defaultHardLimit = 10_000

  public let entity: EntityDescriptor
  public var filter: TeaQLExpression?
  public var orderBy: [OrderBy] = []
  public var offset: Int = 0
  public var limit: Int?
  public var hardLimit: Int = Self.defaultHardLimit
  public var projection: [String] = []
  public var groupBy: [String] = []
  /// Optional for decoding older query snapshots. Keys are grouped model/native
  /// property names; values are literal result aliases, never SQL expressions.
  public var groupByAliases: [String: String]?
  public var aggregates: [QueryAggregate] = []
  /// Internal relation-loading scope. When paired with a limit, the slice is
  /// applied independently to every distinct value of this field.
  public var partitionBy: String?
  public var relations: [RelationLoad] = []
  public var relationAggregates: [RelationAggregateLoad] = []
  public var facets: [FacetRequest] = []
  public var comment: String?
  public var purpose: String?
  public var tracePath: [TraceNode] = []
  public var continuousPage: ContinuousPageFetchOptions?
  public var idSetPagination: IdSetPaginationOptions?
  public var topNProbeParentThreshold: Int?

  public init(entity: EntityDescriptor) { self.entity = entity }

  @discardableResult
  public mutating func groupBy(_ field: String, as alias: String) -> Self {
    if !groupBy.contains(field) { groupBy.append(field) }
    var aliases = groupByAliases ?? [:]
    aliases[field] = alias
    groupByAliases = aliases
    return self
  }

  @discardableResult
  public mutating func topNProbeParentThreshold(_ threshold: Int) -> Self {
    precondition(threshold >= 0, "Top-N probe parent threshold must not be negative")
    topNProbeParentThreshold = threshold
    return self
  }

  @discardableResult
  public mutating func relationQuery(
    _ name: String, localKey: String, foreignKey: String, many: Bool = true,
    query: SelectQuery, traceName: String? = nil, operation: QueryOperation? = nil
  ) -> Self {
    relations.append(
      RelationLoad(
        name: name, localKey: localKey, foreignKey: foreignKey, many: many, query: query,
        traceName: traceName, operation: operation))
    return self
  }

  @discardableResult
  public mutating func relationAggregate(
    _ relationName: String, foreignKey: String, alias: String, query: SelectQuery,
    singleResult: Bool = true, operation: QueryOperation? = nil
  ) -> Self {
    relationAggregates.append(
      RelationAggregateLoad(
        relationName: relationName, foreignKey: foreignKey, alias: alias, query: query,
        singleResult: singleResult, operation: operation))
    return self
  }

  /// Attach all child groups and measures to each matching parent.
  @discardableResult
  public mutating func statsFrom(
    _ relationName: String, foreignKey: String, alias: String, query: SelectQuery,
    singleResult: Bool = false, operation: QueryOperation = QueryOperation("aggregate", method: "statsFrom")
  ) -> Bool {
    relationAggregates.append(RelationAggregateLoad(
      relationName: relationName, foreignKey: foreignKey, alias: alias, query: query,
      singleResult: singleResult, operation: operation, isStatsFrom: true))
    return true
  }

  private func validateStatistics() throws {
    for load in relationAggregates where load.isStatsFrom == true {
      let child = load.query
      guard groupBy.isEmpty, aggregates.isEmpty, entity.idProperty != nil,
            entity.property(named: load.alias) == nil, !load.alias.hasPrefix("_"),
            !load.alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !relations.contains(where: { $0.name == load.alias }),
            relationAggregates.filter({ $0.alias == load.alias }).count == 1 else {
        throw TeaQLError.unsupportedQueryCapability("statsFrom requires entities and a distinct result alias")
      }
      guard !load.singleResult || (child.groupBy.isEmpty && child.aggregates.count <= 1) else {
        throw TeaQLError.unsupportedQueryCapability("Scalar statsFrom requires one ungrouped measure")
      }
      guard child.entity.property(named: load.foreignKey) != nil,
            !child.groupBy.contains(load.foreignKey),
            child.orderBy.allSatisfy({ child.groupBy.contains($0.field) }) else {
        throw TeaQLError.unsupportedQueryCapability("statsFrom requires a parent key and orders on grouping fields")
      }
      let names = child.groupBy.map { child.groupByAliases?[$0] ?? $0 }
        + (child.aggregates.isEmpty ? [load.alias] : child.aggregates.map(\.alias))
      let keys = names.map { $0.lowercased() }
      guard Set(keys).count == keys.count, !keys.contains(where: { $0.hasPrefix("__teaql_") }) else {
        throw TeaQLError.unsupportedQueryCapability("Reserved or duplicate statsFrom result alias")
      }
    }
  }

  public func validatedForExecution() throws -> Self {
    try validateStatistics()
    _ = try QueryIntent(comment: comment, purpose: purpose)
    guard hardLimit > 0, hardLimit <= Self.defaultHardLimit else {
      throw TeaQLError.invalidHardLimit(hardLimit)
    }
    if let limit {
      guard limit > 0 else { throw TeaQLError.invalidLimit(limit) }
      if requestScope?.parent == nil {
        guard limit <= hardLimit else {
          throw TeaQLError.hardLimitExceeded(limit: limit, hardLimit: hardLimit)
        }
      }
    }
    guard offset >= 0 else { throw TeaQLError.invalidOffset(offset) }
    var validated = self
    // Entity projections preserve persistence identity and relation assembly
    // keys. Aggregate/group results are not entity rows and must stay unchanged.
    if !validated.projection.isEmpty && aggregates.isEmpty && groupBy.isEmpty {
      let structural = entity.properties.filter { $0.isID || $0.isVersion }.map(\.name)
        + relations.map(\.localKey)
      for field in structural where !validated.projection.contains(field) {
        validated.projection.append(field)
      }
    }
    return validated
  }
}

public struct IdSetPaginationOptions: Sendable, Hashable, Codable {
  public let namespace: String
  public let ttlSeconds: Int
  public let maxIds: Int

  public init(namespace: String = "default", ttlSeconds: Int = 600, maxIds: Int = 3_000_000) {
    precondition(!namespace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    precondition(ttlSeconds > 0)
    precondition(maxIds > 0)
    self.namespace = namespace
    self.ttlSeconds = ttlSeconds
    self.maxIds = maxIds
  }
}

public struct ContinuousPageFetchOptions: Sendable, Hashable, Codable {
  public let namespace: String
  public let ttlSeconds: Int

  public init(namespace: String = "default", ttlSeconds: Int = 600) {
    precondition(!namespace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    precondition(ttlSeconds > 0)
    self.namespace = namespace
    self.ttlSeconds = ttlSeconds
  }
}

public enum TeaQLError: Error, Sendable, Equatable {
  case missingComment
  case missingPurpose
  case missingAuditReason
  case missingResource(String)
  case invalidHardLimit(Int)
  case invalidLimit(Int)
  case hardLimitExceeded(limit: Int, hardLimit: Int)
  case invalidOffset(Int)
  case unknownEntity(String)
  case unknownProperty(entity: String, property: String)
  case optimisticLock(entity: String, id: TeaQLValue, expectedVersion: Int64)
  case execution(String)
  case unsupportedQueryCapability(String)
}

public struct QueryResult: Sendable {
  // Context-owned handoff for recursive relation assembly only. Not a record
  // field, projection alias, wire property, or mutation-ledger input.
  var relationAttachmentKeys: [TeaQLValue] = []

  func attachingRelationKeys(_ keys: [TeaQLValue]) -> Self {
    var copy = self
    copy.relationAttachmentKeys = keys
    return copy
  }

  public let records: [TeaQLRecord]
  public let backend: String
  public let trace: [TraceNode]
  public let metadata: SQLExecutionMetadata?
  public let facets: [String: SmartList<TeaQLRecord>]
  /// Query-only per-row relation results. These never become record fields,
  /// wire values, or mutation-ledger snapshots.
  public let loadedRelations: [Int: [String: QueryResult]]

  public init(
    records: [TeaQLRecord],
    backend: String,
    trace: [TraceNode] = [],
    metadata: SQLExecutionMetadata? = nil,
    facets: [String: SmartList<TeaQLRecord>] = [:],
    loadedRelations: [Int: [String: QueryResult]] = [:]
  ) {
    self.records = records
    self.backend = backend
    self.trace = trace
    self.metadata = metadata
    self.facets = facets
    self.loadedRelations = loadedRelations
  }
}

public struct TeaQLPage<Entity: Sendable>: Sendable {
  public let items: SmartList<Entity>
  public let total: Int
  public let offset: Int
  public let limit: Int

  public init(items: SmartList<Entity>, total: Int, offset: Int, limit: Int) {
    self.items = items
    self.total = total
    self.offset = offset
    self.limit = limit
  }
}

public struct TraceNode: Sendable, Hashable, Codable {
  public let level: Int
  public let kind: String
  public let name: String
  public let entity: String
  public let comment: String
  public let purpose: String
  public let entityID: TeaQLValue?

  public init(
    entity: String, comment: String, purpose: String,
    level: Int = 0, kind: String = "request", name: String? = nil,
    entityID: TeaQLValue? = nil
  ) {
    self.level = level
    self.kind = kind
    self.name = name ?? entity
    self.entity = entity
    self.comment = comment
    self.purpose = purpose
    self.entityID = entityID
  }
}
