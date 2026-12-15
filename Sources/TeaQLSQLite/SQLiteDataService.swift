import CSQLite
import Dispatch
import Foundation
import TeaQLCore
import TeaQLSQL

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func sqliteText(_ pointer: UnsafeRawPointer?, count: Int32) -> String? {
  if let pointer, count >= 0 {
    return String(bytes: UnsafeBufferPointer(
      start: pointer.assumingMemoryBound(to: UInt8.self), count: Int(count)), encoding: .utf8)
  }
  return nil
}

private final class SQLiteDecimalAccumulator {
  var total: Decimal?
}

private func decimalFunctionError(_ context: OpaquePointer?, _ message: String) {
  message.withCString { sqlite3_result_error(context, $0, -1) }
}

private func sqliteCompatibleSoundex(_ input: String?) -> String {
  if let input {
    let letters = input.uppercased().utf8.filter { $0 >= 65 && $0 <= 90 }
    if let first = letters.first {
      func code(_ byte: UInt8) -> UInt8 {
        switch byte {
        case 66, 70, 80, 86: 1
        case 67, 71, 74, 75, 81, 83, 88, 90: 2
        case 68, 84: 3
        case 76: 4
        case 77, 78: 5
        case 82: 6
        default: 0
        }
      }
      var bytes: [UInt8] = [first]
      var previous = code(first)
      for letter in letters.dropFirst() {
        let current = code(letter)
        if current != 0 && current != previous { bytes.append(48 + current) }
        if bytes.count == 4 { break }
        previous = current
      }
      while bytes.count < 4 { bytes.append(48) }
      return String(decoding: bytes, as: UTF8.self)
    }
    return "?000"
  }
  return "?000"
}

public enum SQLiteError: Error, Sendable, Equatable, CustomStringConvertible {
  case open(String)
  case sqlite(code: Int32, message: String, sql: String?)
  case unsupportedValue(String)

  public var description: String {
    switch self {
    case .open(let message): "Unable to open SQLite database: \(message)"
    case .sqlite(let code, let message, let sql):
      "SQLite \(code): \(message)\(sql.map { " [\($0)]" } ?? "")"
    case .unsupportedValue(let value): "Unsupported SQLite value: \(value)"
    }
  }
}

public actor SQLiteDataService: UserContextTransactionExecutor, GraphTransactionExecutor, SchemaExecutor, RelationTopNPlanning, SQLDiagnosticExecutor, SQLCountDiagnosticExecutor, QueryIntentProvenanceExecutor, InternalIDGenerator {
  private let handle: SQLiteHandle
  private var database: OpaquePointer { handle.pointer }
  private let compiler = SQLiteCompiler()
  private var graphTransactionActive = false
  private let connectionGate = GraphTransactionGate()
  private var contextTransactionOwner: UUID?
  private var connectionInvalidated = false
  public let path: String
  public nonisolated var idSetDataSourceIdentity: String { "sqlite:\(path)" }
  public nonisolated var relationTopNPolicy: RelationTopNPolicy { .alwaysProbe }

  private func withConnection<T>(checkCancellation: Bool = true, _ operation: () throws -> T) async throws -> T {
    await connectionGate.acquire()
    defer { connectionGate.release(evidence: []) }
    if checkCancellation { try Task.checkCancellation() }
    try requireUsableConnection()
    return try operation()
  }

  private func requireUsableConnection() throws {
    if connectionInvalidated {
      throw TeaQLError.execution("SQLite connection was invalidated after an unconfirmed transaction")
    }
  }

  private func requireOwner(_ access: SQLiteTransactionAccess) throws {
    try access.requireOpen()
    if contextTransactionOwner != access.id {
      throw TeaQLError.execution("TRANSACTION_CONTEXT_EXPIRED: the transaction callback has ended")
    }
    try Task.checkCancellation()
  }

  public init(path: String) throws {
    self.path = path
    let existed = FileManager.default.fileExists(atPath: path)
    var handle: OpaquePointer?
    let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
    if sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle {
      self.handle = SQLiteHandle(handle)
      sqlite3_busy_timeout(handle, 5_000)
      try Self.registerDecimalFunctions(handle)
      if !existed { print("TeaQL SQLite: database not found; created \(path)") }
      return
    }
    let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
    if let handle { sqlite3_close(handle) }
    throw SQLiteError.open(message)
  }

  private static func registerDecimalFunctions(_ database: OpaquePointer) throws {
    let collationStatus = sqlite3_create_collation_v2(
      database, "TEAQL_DECIMAL", SQLITE_UTF8, nil,
      { _, leftCount, leftPointer, rightCount, rightPointer in
        let left = sqliteText(leftPointer, count: leftCount) ?? ""
        let right = sqliteText(rightPointer, count: rightCount) ?? ""
        if let leftValue = parseExactDecimal(left),
          let rightValue = parseExactDecimal(right)
        {
          if leftValue < rightValue { return -1 }
          if leftValue > rightValue { return 1 }
          return 0
        }
        // The CHECK constraint rejects malformed values. A collation must
        // still define a total order for a preexisting or manually edited DB.
        switch left.compare(right) {
        case .orderedAscending: return -1
        case .orderedDescending: return 1
        case .orderedSame: return 0
        }
      }, nil)
    if collationStatus != SQLITE_OK {
      throw SQLiteError.sqlite(code: collationStatus,
        message: String(cString: sqlite3_errmsg(database)), sql: nil)
    }
    let validationStatus = sqlite3_create_function_v2(
      database, "teaql_decimal_valid", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil,
      { context, count, values in
        if let context,
          count == 1,
          let values,
          let value = values[0],
          sqlite3_value_type(value) == SQLITE_TEXT,
          let textPointer = sqlite3_value_text(value),
          sqlite3_value_bytes(value) <= 256,
          let text = sqliteText(textPointer, count: sqlite3_value_bytes(value)) {
          sqlite3_result_int(context, parseExactDecimal(text) == nil ? 0 : 1)
          return
        }
        sqlite3_result_int(context, 0)
        return
      }, nil, nil, nil)
    if validationStatus != SQLITE_OK {
      throw SQLiteError.sqlite(code: validationStatus,
        message: String(cString: sqlite3_errmsg(database)), sql: nil)
    }
    let aggregateStatus = sqlite3_create_function_v2(
      database, "teaql_decimal_sum", 1, SQLITE_UTF8, nil, nil,
      { context, count, values in
        if let context, count == 1, let values, let value = values[0] {
          if sqlite3_value_type(value) == SQLITE_NULL { return }
          if sqlite3_value_type(value) == SQLITE_TEXT,
            let textPointer = sqlite3_value_text(value),
            sqlite3_value_bytes(value) <= 256,
            let text = sqliteText(textPointer, count: sqlite3_value_bytes(value)),
            let next = parseExactDecimal(text) {
            if let rawSlot = sqlite3_aggregate_context(
                      context, Int32(MemoryLayout<UnsafeMutableRawPointer?>.size)) {
              let slot = rawSlot.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
              if slot.pointee == nil {
                slot.pointee = Unmanaged.passRetained(SQLiteDecimalAccumulator()).toOpaque()
              }
              let accumulator = Unmanaged<SQLiteDecimalAccumulator>
                .fromOpaque(slot.pointee!).takeUnretainedValue()
              if let current = accumulator.total {
                var left = current
                var right = next
                var sum = Decimal()
                if !(NSDecimalAdd(&sum, &left, &right, .plain) == .noError) {
                  decimalFunctionError(context, "exact Decimal SUM exceeds supported precision")
                  return
                }
                accumulator.total = sum
                return
              }
              accumulator.total = next
              return
            }
            sqlite3_result_error_nomem(context); return
          }
          decimalFunctionError(context, "invalid exact Decimal input")
          return
        }
        return
      },
      { context in
        if let context, let rawSlot = sqlite3_aggregate_context(context, 0) {
          let slot = rawSlot.assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
          if let pointer = slot.pointee {
            slot.pointee = nil
            let accumulator = Unmanaged<SQLiteDecimalAccumulator>.fromOpaque(pointer).takeRetainedValue()
            if let total = accumulator.total {
              String(describing: total).withCString {
                sqlite3_result_text(context, $0, -1, sqliteTransient)
              }
              return
            }
            sqlite3_result_null(context); return
          }
          sqlite3_result_null(context); return
        }
        sqlite3_result_null(context); return
      }, nil)
    if aggregateStatus != SQLITE_OK {
      throw SQLiteError.sqlite(code: aggregateStatus,
        message: String(cString: sqlite3_errmsg(database)), sql: nil)
    }
  }

  private func ensureEntitySchemas(_ entities: [EntityDescriptor]) throws {
    for entity in entities {
      try executeSQL(compiler.createTable(entity))
      try ensureExactDecimalColumns(entity)
      let idColumn = entity.properties.first(where: { $0.isID })?.column ?? "id"
      for property in entity.properties
      where property.isRelation || property.name.hasSuffix("Id") || property.name.hasSuffix("_id") {
        let index = "idx_\(entity.table)_\(property.column)_id_desc"
        try executeSQL("CREATE INDEX IF NOT EXISTS \(quote(index)) ON \(quote(entity.table)) (\(quote(property.column)), \(quote(idColumn)) DESC)")
      }
    }
    try executeSQL(
      """
      CREATE TABLE IF NOT EXISTS teaql_row_audit_event (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          entity_type TEXT NOT NULL,
          entity_id TEXT,
          operation TEXT NOT NULL,
          reason TEXT NOT NULL,
          actor TEXT,
          category TEXT,
          occurred_at TEXT NOT NULL
      )
      """)
    if try scalarInt64(
      "SELECT COUNT(*) FROM pragma_table_info('teaql_row_audit_event') WHERE name = 'category'",
      parameters: []) == 0
    {
      try executeSQL("ALTER TABLE teaql_row_audit_event ADD COLUMN category TEXT")
    }
    try executeSQL(
      """
      CREATE TABLE IF NOT EXISTS teaql_id_space (
          type_name TEXT NOT NULL PRIMARY KEY,
          current_level INTEGER NOT NULL
      )
      """)
  }

  private func ensureExactDecimalColumns(_ entity: EntityDescriptor) throws {
    for property in entity.properties where property.type == .decimal {
      let count = try scalarInt64(
        "SELECT COUNT(*) FROM pragma_table_info(?) WHERE name = ? AND upper(type) = 'DECIMAL_TEXT'",
        parameters: [.string(entity.table), .string(property.column)])
      if count != 1 {
        throw TeaQLError.execution(
          "SQLite Decimal column \(entity.table).\(property.column) uses a legacy or missing schema; explicitly migrate exact Decimal storage before retrying")
      }
      let explain = "EXPLAIN SELECT 1 FROM \(quote(entity.table)) NOT INDEXED WHERE \(quote(property.column)) = ?"
      var statement: OpaquePointer?
      if sqlite3_prepare_v2(database, explain, -1, &statement, nil) == SQLITE_OK, let statement {
        defer { sqlite3_finalize(statement) }
        var correctCollation = false
        while sqlite3_step(statement) == SQLITE_ROW {
          if let opcodePointer = sqlite3_column_text(statement, 1), let p4Pointer = sqlite3_column_text(statement, 5) {
            let opcode = String(cString: opcodePointer)
            let p4 = String(cString: p4Pointer)
            if (opcode == "Eq" || opcode == "Ne") && p4.hasPrefix("TEAQL_DECIMAL") {
              correctCollation = true
            }
            continue
          }
          continue
        }
        if !correctCollation {
          throw TeaQLError.execution(
            "SQLite Decimal column \(entity.table).\(property.column) lacks TEAQL_DECIMAL collation; explicitly migrate before retrying")
        }
        let ddlQuery = "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?"
        var ddlStatement: OpaquePointer?
        if sqlite3_prepare_v2(database, ddlQuery, -1, &ddlStatement, nil) == SQLITE_OK, let ddlStatement {
          defer { sqlite3_finalize(ddlStatement) }
          try bind([.string(entity.table)], to: ddlStatement)
          if sqlite3_step(ddlStatement) == SQLITE_ROW, let ddlPointer = sqlite3_column_text(ddlStatement, 0) {
            let ddl = String(cString: ddlPointer)
            let column = quote(property.column)
            let requiredCheck = "CHECK (\(column) IS NULL OR teaql_decimal_valid(\(column)))"
            if !(sqliteDDLCode(ddl).contains(requiredCheck)) {
              throw TeaQLError.execution(
                "SQLite Decimal column \(entity.table).\(property.column) lacks exact-value validation; explicitly migrate before retrying")
            }
            continue
          }
          throw currentError(sql: ddlQuery)
        }
        throw currentError(sql: ddlQuery)
      }
      throw currentError(sql: explain)
    }
  }

  /// Provider SPI. Application code calls `context.ensureSchema(module)`.
  package func ensureSchema(_ module: RuntimeModule, context: UserContext) async throws {
    try await withConnection {
      try ensureSoundexFunction()
      try ensureEntitySchemas(module.entities)
    }
  }

  private func ensureSoundexFunction() throws {
    let status = sqlite3_create_function_v2(
      database, "soundex", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil,
      { context, count, values in
        if let context, count == 1, let values, let value = values[0] {
          let input = sqlite3_value_type(value) == SQLITE_NULL
            ? nil : sqliteText(sqlite3_value_text(value), count: sqlite3_value_bytes(value))
          let encoded = sqliteCompatibleSoundex(input)
          encoded.withCString { sqlite3_result_text(context, $0, -1, sqliteTransient) }
          return
        }
        return
      }, nil, nil, nil)
    if status != SQLITE_OK {
      throw SQLiteError.sqlite(code: status, message: String(cString: sqlite3_errmsg(database)), sql: nil)
    }
  }

  /// Creation reserves a durable ID in its own transaction. Never join a
  /// business graph transaction: its rollback must not recycle a returned ID.
  public func nextID(for entity: String, context: UserContext) async throws -> Int64 {
    try await withConnection { try reserveID(for: entity) }
  }

  private func reserveID(for entity: String) throws -> Int64 {
    try Task.checkCancellation()
    if entity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      throw InternalIDError.invalidEntityName
    }
    if graphTransactionActive { throw InternalIDError.activeGraph }
    try executeSQL("BEGIN IMMEDIATE")
    do {
      try executeSQL("CREATE TABLE IF NOT EXISTS teaql_id_space (type_name TEXT NOT NULL PRIMARY KEY, current_level INTEGER NOT NULL)")
      let id = try allocateID(typeName: entity)
      if !(id > 0) { throw InternalIDError.invalidValue(id) }
      try Task.checkCancellation()
      try executeSQL("COMMIT")
      return id
    } catch {
      try? executeSQL("ROLLBACK")
      throw error
    }
  }

  /// Advances an ID space after model-defined roots or constants are seeded.
  /// The floor is monotonic and is never allowed to move backwards.
  public func ensureIDFloor(typeName: String, floor: Int64) async throws {
    try await withConnection { try ensureIDFloorUnleased(typeName: typeName, floor: floor) }
  }

  private func ensureIDFloorUnleased(typeName: String, floor: Int64) throws {
    if !(floor >= 0) {
      throw TeaQLError.execution("Invalid ID space floor \(floor) for \(typeName)")
    }
    if graphTransactionActive {
      try ensureIDFloorInCurrentTransaction(typeName: typeName, floor: floor)
      return
    }
    try executeSQL("BEGIN IMMEDIATE")
    do {
      try ensureIDFloorInCurrentTransaction(typeName: typeName, floor: floor)
      try executeSQL("COMMIT")
    } catch {
      try? executeSQL("ROLLBACK")
      throw error
    }
  }

  private func ensureIDFloorInCurrentTransaction(typeName: String, floor: Int64) throws {
    try executeSQL(
      "CREATE TABLE IF NOT EXISTS teaql_id_space (type_name TEXT NOT NULL PRIMARY KEY, current_level INTEGER NOT NULL)")
    for attempt in 1...100 {
      switch try scalarInt64(
              "SELECT current_level FROM teaql_id_space WHERE type_name = ?",
              parameters: [.string(typeName)]) {
      case let current?:
        if current >= floor { return }
        try run(
          "UPDATE teaql_id_space SET current_level = ? WHERE type_name = ? AND current_level = ?",
          parameters: [.int(floor), .string(typeName), .int(current)])
        if sqlite3_changes(database) == 1 { return }
      default:
        do {
          try run(
            "INSERT INTO teaql_id_space(type_name, current_level) VALUES (?, ?)",
            parameters: [.string(typeName), .int(floor)])
          if sqlite3_changes(database) == 1 { return }
        } catch {
          if try scalarInt64(
            "SELECT current_level FROM teaql_id_space WHERE type_name = ?",
            parameters: [.string(typeName)]) == nil { throw error }
        }
      }
      if attempt == 100 {
        throw TeaQLError.execution(
          "Unable to synchronize ID space floor for \(typeName) after 100 optimistic-lock attempts")
      }
    }
  }

  public func execute(_ request: QueryRequest) async throws -> QueryResult {
    do { return try await executeDiagnosed(request) }
    catch let failure as SQLExecutionFailure { throw failure.cause }
  }

  package func queryIntentProvenance(_ request: QueryRequest) throws -> SQLExecutionMetadata {
    let compiled = try compiler.compile(request.query)
    // Only the invocation-local intent source includes pre-decoration operands.
    // Physical SQL, bindings, returned metadata and safe sink records do not.
    return SQLExecutionMetadata(operation: .select, parameterizedSQL: compiled.sql,
      parameters: compiled.parameters + compiled.intentOperands.map(\.value),
      debugSQL: "", elapsedMicros: 0, resultSummary: "",
      parameterLogPolicies: compiled.parameterLogPolicies + compiled.intentOperands.map(\.policy),
      generatedSQL: compiled.generatedSQL)
  }

  package func executeDiagnosed(_ request: QueryRequest) async throws -> QueryResult {
    try await withConnection { try executeCurrentQuery(request) }
  }

  func executeDiagnosed(_ request: QueryRequest, owner: SQLiteTransactionAccess) throws -> QueryResult {
    try requireOwner(owner)
    return try executeCurrentQuery(request)
  }

  private func executeCurrentQuery(_ request: QueryRequest) throws -> QueryResult {
    let query = request.query
    let compiled = try compiler.compile(query)
    let startedAt = DispatchTime.now().uptimeNanoseconds
    let observation = SQLTelemetryObservationContext.observer?.beginSQL(operation: "select", entity: query.entity.name)
    let records: [TeaQLRecord]
    do { records = try fetch(compiled, entity: query.entity, query: query); observation?.finish(success: true) }
    catch {
      observation?.finish(success: false)
      throw SQLExecutionFailure(cause: error, metadata: SQLExecutionMetadata(
        operation: .select, comment: query.comment, purpose: query.purpose,
        tracePath: querySQLTrace(request), traceChain: request.scope.recover(),
        parameterizedSQL: compiled.sql, parameters: compiled.parameters, debugSQL: "",
        elapsedMicros: elapsedMicros(since: startedAt), resultSummary: "statement failed; row count unknown",
        parameterLogPolicies: compiled.parameterLogPolicies, generatedSQL: compiled.generatedSQL,
        executionOutcome: "failure").withTelemetryCorrelation(observation?.correlation))
    }
    return QueryResult(
      records: records,
      backend: "sqlite",
      trace: [
        TraceNode(entity: request.originEntity, comment: request.intent.comment, purpose: request.intent.purpose)
      ],
      metadata: SQLExecutionMetadata(
        operation: .select,
        comment: query.comment,
        purpose: query.purpose,
        tracePath: querySQLTrace(request), traceChain: request.scope.recover(),
        parameterizedSQL: compiled.sql,
        parameters: compiled.parameters,
        debugSQL: "",
        elapsedMicros: elapsedMicros(since: startedAt),
        resultCount: records.count,
        resultSummary: "\(records.count) rows returned",
        parameterLogPolicies: compiled.parameterLogPolicies,
        generatedSQL: compiled.generatedSQL, executionOutcome: "success").withTelemetryCorrelation(observation?.correlation)
    )
  }

  public func count(_ request: QueryRequest) async throws -> Int {
    do { return try await countDiagnosed(request).count }
    catch let failure as SQLExecutionFailure { throw failure.cause }
  }

  package func countDiagnosed(_ request: QueryRequest) async throws -> SQLCountResult {
    try await withConnection { try countCurrentQuery(request) }
  }

  func countDiagnosed(_ request: QueryRequest, owner: SQLiteTransactionAccess) throws -> SQLCountResult {
    try requireOwner(owner)
    return try countCurrentQuery(request)
  }

  private func countCurrentQuery(_ request: QueryRequest) throws -> SQLCountResult {
    let query = request.query
    let compiled = try compiler.compileCount(query)
    let startedAt = DispatchTime.now().uptimeNanoseconds
    let observation = SQLTelemetryObservationContext.observer?.beginSQL(operation: "count", entity: query.entity.name)
    var succeeded = false
    defer { observation?.finish(success: succeeded) }
    func metadata(count: Int? = nil) -> SQLExecutionMetadata {
      SQLExecutionMetadata(operation: .select, comment: query.comment, purpose: query.purpose,
        tracePath: querySQLTrace(request), traceChain: request.scope.recover(), parameterizedSQL: compiled.sql,
        parameters: compiled.parameters, debugSQL: "", elapsedMicros: elapsedMicros(since: startedAt),
        resultCount: count == nil ? nil : 1,
        resultSummary: count.map { "\($0) records counted" } ?? "statement failed; count unknown",
        parameterLogPolicies: compiled.parameterLogPolicies, generatedSQL: compiled.generatedSQL,
        executionOutcome: count == nil ? "failure" : "success").withTelemetryCorrelation(observation?.correlation)
    }
    do {
      var prepared: OpaquePointer?
      if sqlite3_prepare_v2(database, compiled.sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared {
        defer { sqlite3_finalize(statement) }
        try bind(compiled.parameters, to: statement)
        if !(sqlite3_step(statement) == SQLITE_ROW) { throw currentError(sql: compiled.sql) }
        let count = Int(sqlite3_column_int64(statement, 0))
        succeeded = true
        return SQLCountResult(count: count, metadata: metadata(count: count))
      }
      throw currentError(sql: compiled.sql)
    } catch {
      throw SQLExecutionFailure(cause: error, metadata: metadata())
    }
  }

  public func execute(_ request: MutationRequest) async throws -> MutationResult {
    do { return try await executeDiagnosed(request) }
    catch let failure as SQLExecutionFailure { throw failure.cause }
  }

  package func executeDiagnosed(_ request: MutationRequest) async throws -> MutationResult {
    try await withConnection { try executeCurrentMutation(request, joined: graphTransactionActive) }
  }

  func executeDiagnosed(_ request: MutationRequest, owner: SQLiteTransactionAccess) throws -> MutationResult {
    try requireOwner(owner)
    return try executeCurrentMutation(request, joined: true)
  }

  private func executeCurrentMutation(_ request: MutationRequest, joined: Bool) throws -> MutationResult {
    // The nonthrowing intent-bearing request constructor is also used by
    // trusted infrastructure. Re-admit here, before even opening a transaction.
    let mutation = try request.mutation.validatedForExecution()
    if joined {
      let result = try performMutation(mutation)
      if result.affectedRows > 0 { try insertAudit(mutation, generatedValues: result.generatedValues) }
      return result
    }
    try executeSQL("BEGIN IMMEDIATE")
    do {
      let result = try performMutation(mutation)
      if result.affectedRows > 0 { try insertAudit(mutation, generatedValues: result.generatedValues) }
      try executeSQL("COMMIT")
      return result
    } catch {
      try? executeSQL("ROLLBACK")
      throw error
    }
  }

  public func beginGraphTransaction() async throws {
    try await withConnection {
      if graphTransactionActive {
        throw TeaQLError.execution("A graph transaction is already active")
      }
      try executeSQL("BEGIN IMMEDIATE")
      graphTransactionActive = true
    }
  }

  public func commitGraphTransaction() async throws {
    try await withConnection(checkCancellation: false) {
      if !graphTransactionActive { throw TeaQLError.execution("No graph transaction is active") }
      try executeSQL("COMMIT")
      graphTransactionActive = false
    }
  }

  public func rollbackGraphTransaction() async throws {
    try await withConnection(checkCancellation: false) {
      if !graphTransactionActive { throw TeaQLError.execution("No graph transaction is active") }
      defer { graphTransactionActive = false }
      try executeSQL("ROLLBACK")
    }
  }

  public func beginUserContextTransaction() async throws -> any UserContextTransactionLease {
    await connectionGate.acquire()
    do {
      try Task.checkCancellation()
      try requireUsableConnection()
      if graphTransactionActive {
        throw TeaQLError.execution("SQLite already owns a graph transaction")
      }
      try executeSQL("BEGIN IMMEDIATE")
      let access = SQLiteTransactionAccess()
      contextTransactionOwner = access.id
      return SQLiteTransactionLease(service: self, access: access)
    } catch {
      connectionGate.release(evidence: [])
      throw error
    }
  }

  func finishUserContextTransaction(_ access: SQLiteTransactionAccess, commit: Bool) throws {
    if contextTransactionOwner != access.id { throw TransactionOutcomeUnknown() }
    access.close()
    defer {
      access.finish()
      contextTransactionOwner = nil
      connectionGate.release(evidence: [])
    }
    do { try executeSQL(commit ? "COMMIT" : "ROLLBACK") }
    catch {
      if sqlite3_get_autocommit(database) == 0 {
        if commit { try? executeSQL("ROLLBACK") }
        if sqlite3_get_autocommit(database) == 0 { connectionInvalidated = true }
      }
      throw TransactionOutcomeUnknown()
    }
  }

  public func auditEvents() async throws -> [TeaQLRecord] {
    try await withConnection { try readAuditEvents() }
  }

  private func readAuditEvents() throws -> [TeaQLRecord] {
    let descriptor = EntityDescriptor(
      name: "TeaQLRowAuditEvent", table: "teaql_row_audit_event",
      properties: [
        PropertyDescriptor(name: "id", type: .int, isID: true),
        PropertyDescriptor(name: "entityType", column: "entity_type", type: .string),
        PropertyDescriptor(name: "entityID", column: "entity_id", type: .string, nullable: true),
        PropertyDescriptor(name: "operation", type: .string),
        PropertyDescriptor(name: "reason", type: .string),
        PropertyDescriptor(name: "actor", type: .string, nullable: true),
        PropertyDescriptor(name: "category", type: .string, nullable: true),
        PropertyDescriptor(name: "occurredAt", column: "occurred_at", type: .timestamp),
      ])
    var query = SelectQuery(entity: descriptor)
    query.comment = "Inspect immutable TeaQL row audit events"
    query.purpose = "Verify mutation governance"
    query.orderBy = [OrderBy("id", .ascending)]
    return try fetch(compiler.compile(query), entity: descriptor)
  }

  private func performMutation(_ mutation: Mutation) throws -> MutationResult {
    switch mutation.kind {
    case .create: return try insert(mutation)
    case .update: return try update(mutation)
    case .delete, .recover: return try transitionVersion(mutation)
    }
  }

  private func mutationFailure(_ error: any Error, mutation: Mutation, operation: SQLExecutionOperation,
    sql: String, values: [TeaQLValue], policies: [SQLParameterLogPolicy], startedAt: UInt64,
    affectedRows: Int? = nil, executionOutcome: String = "failure",
    correlation: SQLTelemetryCorrelation? = nil) -> SQLExecutionFailure {
    SQLExecutionFailure(cause: error, metadata: SQLExecutionMetadata(
      operation: operation, auditReason: mutation.auditReason,
      tracePath: mutationSQLTrace(mutation, operation: operation.rawValue),
      mutationLineage: mutation.mutationLineage ?? [],
      parameterizedSQL: sql, parameters: values, debugSQL: "", elapsedMicros: elapsedMicros(since: startedAt),
      affectedRows: affectedRows,
      resultSummary: affectedRows.map { "\($0) rows affected" } ?? "statement failed; row count unknown",
      parameterLogPolicies: policies, generatedSQL: true, executionOutcome: executionOutcome)
        .withTelemetryCorrelation(correlation))
  }

  private func runObserved(_ sql: String, parameters: [TeaQLValue],
    observation: (any SQLTelemetryObservation)?) throws {
    do { try run(sql, parameters: parameters); observation?.finish(success: true) }
    catch { observation?.finish(success: false); throw error }
  }

  private func insert(_ mutation: Mutation) throws -> MutationResult {
    var mutation = mutation
    var insertValues = try normalizedValues(mutation.values, for: mutation.entity)
    if let id = mutation.entity.idProperty {
      func prepareIdentifier() throws {
        if insertValues[id.name] == nil {
          insertValues[id.name] = .int(try allocateID(typeName: mutation.entity.name))
          return
        }
        if case .int(let explicitID) = insertValues[id.name] {
          try ensureIDFloorInCurrentTransaction(typeName: mutation.entity.name, floor: explicitID)
        }
      }
      try prepareIdentifier()
    }
    if let version = mutation.entity.versionProperty {
      insertValues[version.name] = .int(1)
    }
    if let id = mutation.entity.idProperty.flatMap({ insertValues[$0.name] }) {
      mutation.id = id
      mutation.mutationLineage = TraceChain.assignedLineage(mutation.mutationLineage ?? [],
        key: EntityKey(entity: mutation.entity.name, id: id))
    }
    let properties = try insertValues.keys.sorted().map {
      try requireProperty($0, mutation.entity)
    }
    if properties.isEmpty { throw TeaQLError.execution("Insert values must not be empty") }
    let sql =
      "INSERT INTO \(quote(mutation.entity.table)) (\(properties.map { quote($0.column) }.joined(separator: ", "))) VALUES (\(Array(repeating: "?", count: properties.count).joined(separator: ", ")))"
    let values = properties.map { insertValues[$0.name] ?? .null }
    let startedAt = DispatchTime.now().uptimeNanoseconds
    let observation = SQLTelemetryObservationContext.observer?.beginSQL(operation: "insert", entity: mutation.entity.name)
    do { try runObserved(sql, parameters: values, observation: observation) }
    catch {
      throw mutationFailure(error, mutation: mutation, operation: .insert, sql: sql, values: values,
        policies: properties.map { .field($0.name, in: mutation.entity) }, startedAt: startedAt,
        correlation: observation?.correlation)
    }
    let affected = Int(sqlite3_changes(database))
    var generated: TeaQLRecord = [:]
    if let id = mutation.entity.idProperty, mutation.values[id.name] == nil {
      generated[id.name] = insertValues[id.name]
    }
    let metadata = SQLExecutionMetadata(
        operation: .insert,
        auditReason: mutation.auditReason,
        tracePath: mutationSQLTrace(mutation, operation: "insert"),
        mutationLineage: mutation.mutationLineage ?? [],
        parameterizedSQL: sql,
        parameters: values,
        debugSQL: "",
        elapsedMicros: elapsedMicros(since: startedAt),
        affectedRows: affected,
        resultSummary: "\(affected) rows affected",
        parameterLogPolicies: properties.map { .field($0.name, in: mutation.entity) }, generatedSQL: true, executionOutcome: "success")
          .withTelemetryCorrelation(observation?.correlation)
    let (record, read) = try fetchPersistedRecord(entity: mutation.entity,
        id: generated[mutation.entity.idProperty?.name ?? "id"]
          ?? mutation.values[mutation.entity.idProperty?.name ?? "id"], write: metadata)
    return MutationResult(affectedRows: affected, generatedValues: generated,
      persistedRecord: record, metadata: metadata.includingStatements([metadata, read]))
  }

  private func allocateID(typeName: String) throws -> Int64 {
    for attempt in 1...100 {
      if let current = try scalarInt64(
        "SELECT current_level FROM teaql_id_space WHERE type_name = ?",
        parameters: [.string(typeName)])
      {
        if !(current < Int64.max) { throw TeaQLError.execution("ID space overflow for \(typeName)") }
        let next = current + 1
        try run(
          "UPDATE teaql_id_space SET current_level = ? WHERE type_name = ? AND current_level = ?",
          parameters: [.int(next), .string(typeName), .int(current)])
        let changed = Int(sqlite3_changes(database))
        if changed == 1 { return next }
        if changed != 0 {
          throw TeaQLError.execution(
            "ID space update for \(typeName) changed \(changed) rows on attempt \(attempt)")
        }
        continue
      }
      do {
        try run(
          "INSERT INTO teaql_id_space(type_name, current_level) VALUES (?, 1)",
          parameters: [.string(typeName)])
        if sqlite3_changes(database) == 1 { return 1 }
      } catch {
        if try scalarInt64(
          "SELECT current_level FROM teaql_id_space WHERE type_name = ?",
          parameters: [.string(typeName)]) == nil
        {
          throw error
        }
      }
    }
    throw TeaQLError.execution(
      "Unable to allocate ID for \(typeName) after 100 optimistic-lock attempts")
  }

  private func update(_ mutation: Mutation) throws -> MutationResult {
    if let id = mutation.id, let idProperty = mutation.entity.idProperty {
      let versionProperty = mutation.entity.versionProperty
      let normalized = try normalizedValues(mutation.values, for: mutation.entity)
      let properties = try normalized.keys.sorted()
        .filter { $0 != idProperty.name && $0 != versionProperty?.name }
        .map { try requireProperty($0, mutation.entity) }
      var assignments = properties.map { "\(quote($0.column)) = ?" }
      var values = properties.map { normalized[$0.name] ?? .null }
      var policies = properties.map { SQLParameterLogPolicy.field($0.name, in: mutation.entity) }
      var whereSQL = "\(quote(idProperty.column)) = ?"
      if let versionProperty {
        let next = try MutationVersion.next(for: .update, original: mutation.expectedVersion)
        assignments.append("\(quote(versionProperty.column)) = ?")
        values.append(.int(next))
        policies.append(.field(versionProperty.name, in: mutation.entity))
        whereSQL += " AND \(quote(versionProperty.column)) = ?"
      }
      values.append(id)
      policies.append(.field(idProperty.name, in: mutation.entity))
      if let versionProperty, let expected = mutation.expectedVersion {
        values.append(.int(expected))
        policies.append(.field(versionProperty.name, in: mutation.entity))
      }
      if assignments.isEmpty { throw TeaQLError.execution("Update values must not be empty") }
      let sql =
        "UPDATE \(quote(mutation.entity.table)) SET \(assignments.joined(separator: ", ")) WHERE \(whereSQL)"
      let startedAt = DispatchTime.now().uptimeNanoseconds
      let observation = SQLTelemetryObservationContext.observer?.beginSQL(operation: "update", entity: mutation.entity.name)
      do { try runObserved(sql, parameters: values, observation: observation) }
      catch {
        throw mutationFailure(error, mutation: mutation, operation: .update, sql: sql, values: values,
          policies: policies, startedAt: startedAt, correlation: observation?.correlation)
      }
      let changed = Int(sqlite3_changes(database))
      if changed == 0, let expected = mutation.expectedVersion {
        throw mutationFailure(TeaQLError.optimisticLock(entity: mutation.entity.name, id: id, expectedVersion: expected),
          mutation: mutation, operation: .update, sql: sql, values: values, policies: policies,
          startedAt: startedAt, affectedRows: 0, executionOutcome: "success", correlation: observation?.correlation)
      }
      let metadata = SQLExecutionMetadata(
          operation: .update,
          auditReason: mutation.auditReason,
          tracePath: mutationSQLTrace(mutation, operation: "update"),
          mutationLineage: mutation.mutationLineage ?? [],
          parameterizedSQL: sql,
          parameters: values,
          debugSQL: "",
          elapsedMicros: elapsedMicros(since: startedAt),
          affectedRows: changed,
          resultSummary: "\(changed) rows affected", parameterLogPolicies: policies, generatedSQL: true, executionOutcome: "success")
            .withTelemetryCorrelation(observation?.correlation)
      if !(changed > 0) { return MutationResult(affectedRows: changed, metadata: metadata) }
      let (record, read) = try fetchPersistedRecord(entity: mutation.entity, id: id, write: metadata)
      return MutationResult(affectedRows: changed, persistedRecord: record,
        metadata: metadata.includingStatements([metadata, read]))
    }
    throw TeaQLError.execution("Update requires entity ID metadata and an ID value")
  }

  private func transitionVersion(_ mutation: Mutation) throws -> MutationResult {
    if let id = mutation.id, let idProperty = mutation.entity.idProperty {
      if let versionProperty = mutation.entity.versionProperty, let expected = mutation.expectedVersion {
        let next = try MutationVersion.next(for: mutation.kind, original: expected)
        let operation: SQLExecutionOperation = mutation.kind == .delete ? .delete : .recover
        let sql =
          "UPDATE \(quote(mutation.entity.table)) SET \(quote(versionProperty.column)) = ? WHERE \(quote(idProperty.column)) = ? AND \(quote(versionProperty.column)) = ?"
        let values: [TeaQLValue] = [.int(next), id, .int(expected)]
        let policies: [SQLParameterLogPolicy] = [.field(versionProperty.name, in: mutation.entity),
          .field(idProperty.name, in: mutation.entity), .field(versionProperty.name, in: mutation.entity)]
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let observation = SQLTelemetryObservationContext.observer?.beginSQL(operation: operation.rawValue, entity: mutation.entity.name)
        do { try runObserved(sql, parameters: values, observation: observation) }
        catch {
          throw mutationFailure(error, mutation: mutation, operation: operation, sql: sql, values: values,
            policies: policies, startedAt: startedAt, correlation: observation?.correlation)
        }
        let changed = Int(sqlite3_changes(database))
        if changed == 0 {
          throw mutationFailure(TeaQLError.optimisticLock(entity: mutation.entity.name, id: id, expectedVersion: expected),
            mutation: mutation, operation: operation, sql: sql, values: values, policies: policies,
            startedAt: startedAt, affectedRows: 0, executionOutcome: "success", correlation: observation?.correlation)
        }
        let metadata = SQLExecutionMetadata(
            operation: operation,
            auditReason: mutation.auditReason,
            tracePath: mutationSQLTrace(mutation, operation: operation.rawValue),
            mutationLineage: mutation.mutationLineage ?? [],
            parameterizedSQL: sql,
            parameters: values,
            debugSQL: "",
            elapsedMicros: elapsedMicros(since: startedAt),
            affectedRows: changed,
            resultSummary: "\(changed) rows affected",
            parameterLogPolicies: [.field(versionProperty.name, in: mutation.entity),
              .field(idProperty.name, in: mutation.entity), .field(versionProperty.name, in: mutation.entity)],
            generatedSQL: true, executionOutcome: "success").withTelemetryCorrelation(observation?.correlation)
        let (record, read) = try fetchPersistedRecord(entity: mutation.entity, id: id, write: metadata)
        // Triggers may replace the computed transition. Both result views must
        // describe the same row read inside this transaction, not a prediction.
        if let persistedVersion = record[versionProperty.name] {
          return MutationResult(affectedRows: changed, generatedValues: [versionProperty.name: persistedVersion],
            persistedRecord: record, metadata: metadata.includingStatements([metadata, read]))
        }
        throw TeaQLError.execution("Persisted version transition is missing its version field")
      }
      throw TeaQLError.execution("Version transition requires version metadata and expectedVersion")
    }
    throw TeaQLError.execution("Version transition requires entity ID metadata and an ID value")
  }

  private func insertAudit(_ mutation: Mutation, generatedValues: TeaQLRecord) throws {
    let id = mutation.id ?? generatedValues["id"]
      ?? mutation.entity.idProperty.flatMap { mutation.values[$0.name] }
    try run(
      "INSERT INTO teaql_row_audit_event (entity_type, entity_id, operation, reason, actor, category, occurred_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
      parameters: [
        .string(mutation.entity.name),
        id.map { .string(render($0)) } ?? .null,
        .string(mutation.kind.rawValue),
        .string(mutation.auditReason!),
        mutation.actor.map(TeaQLValue.string) ?? .null,
        mutation.auditCategory.map(TeaQLValue.string) ?? .null,
        .string(ISO8601DateFormatter().string(from: Date())),
      ]
    )
  }

  private func fetch(_ compiled: CompiledSQL, entity: EntityDescriptor,
    query: SelectQuery? = nil) throws -> [TeaQLRecord]
  {
    var statement: OpaquePointer?
    if sqlite3_prepare_v2(database, compiled.sql, -1, &statement, nil) == SQLITE_OK, let statement {
      defer { sqlite3_finalize(statement) }
      try bind(compiled.parameters, to: statement)
      let grouped = query.map { !$0.aggregates.isEmpty || !$0.groupBy.isEmpty } ?? false
      var resultTypes: [String: PropertyType] = [:]
      var resultProperties: [String: PropertyDescriptor] = [:]
      if let query {
        for field in query.groupBy {
          if let property = entity.property(named: field) {
            let alias = query.groupByAliases?[field] ?? property.name
            resultTypes[alias] = property.type
            resultProperties[alias] = property
          }
        }
        for aggregate in query.aggregates {
          if aggregate.function == .count {
            resultTypes[aggregate.alias] = .int
            continue
          }
          if let property = entity.property(named: aggregate.field) {
            // SUM/AVG of the physical 0/1 representation are numeric results,
            // not a new Boolean. MIN/MAX and group keys retain the source type.
            if property.type == .bool && (aggregate.function == .sum || aggregate.function == .avg) {
              resultTypes[aggregate.alias] = .int
              continue
            }
            resultTypes[aggregate.alias] = property.type
            resultProperties[aggregate.alias] = property
          }
        }
      }
      var records: [TeaQLRecord] = []
      while true {
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
          var record: TeaQLRecord = [:]
          for index in 0..<sqlite3_column_count(statement) {
            let column = String(cString: sqlite3_column_name(statement, index))
            let property = grouped ? nil : entity.properties.first {
              $0.column.caseInsensitiveCompare(column) == .orderedSame
            }
            record[property?.name ?? column] = try decode(statement, index: index,
              type: grouped ? resultTypes[column] : property?.type,
              property: grouped ? resultProperties[column] : property, entity: entity)
          }
          records.append(record)
        case SQLITE_DONE: return records
        default: throw currentError(sql: compiled.sql)
        }
      }
    }
    throw currentError(sql: compiled.sql)
  }

  private func fetchPersistedRecord(
    entity: EntityDescriptor, id: TeaQLValue?, write: SQLExecutionMetadata
  ) throws -> (TeaQLRecord, SQLExecutionMetadata) {
    if let id, let idProperty = entity.idProperty {
      let columns = entity.properties.map { quote($0.column) }.joined(separator: ", ")
      let compiled = CompiledSQL(
        sql: "SELECT \(columns) FROM \(quote(entity.table)) WHERE \(quote(idProperty.column)) = ?",
        parameters: [id], parameterLogPolicies: [.field(idProperty.name, in: entity)], generatedSQL: true
      )
      let startedAt = DispatchTime.now().uptimeNanoseconds
      var resultCount: Int?
      let observation = SQLTelemetryObservationContext.observer?.beginSQL(operation: "readback", entity: entity.name)
      defer { observation?.finish(success: resultCount != nil) }
      let intent = try MutationIntent(comment: write.auditReason).readbackIntent()
      var readQuery = SelectQuery(entity: entity)
      readQuery.filter = .equal(idProperty.name, id)
      let request = QueryRequest(query: readQuery, intent: intent)
      func readMetadata(rejected: Bool = false) -> SQLExecutionMetadata {
        SQLExecutionMetadata(operation: .select, comment: intent.comment,
          purpose: intent.purpose, auditReason: write.auditReason,
          tracePath: TraceChain.readback(write.tracePath), traceChain: request.scope.recover(),
          mutationLineage: write.mutationLineage,
          parameterizedSQL: compiled.sql, parameters: compiled.parameters,
          debugSQL: "", elapsedMicros: elapsedMicros(since: startedAt), resultCount: resultCount,
          resultSummary: resultCount.map { "\($0) rows returned" + (rejected ? "; persisted snapshot rejected" : "") }
            ?? "readback failed; row count unknown",
          parameterLogPolicies: compiled.parameterLogPolicies, generatedSQL: true,
          executionOutcome: resultCount == nil ? "failure" : "success").withTelemetryCorrelation(observation?.correlation)
      }
      do {
        let records = try fetch(compiled, entity: entity)
        resultCount = records.count
        if records.count != 1 {
          throw TeaQLError.execution("Persisted state refresh expected one \(entity.name) row; found \(records.count)")
        }
        return (records[0], readMetadata())
      } catch {
        let read = readMetadata(rejected: true)
        throw SQLExecutionFailure(cause: error, diagnostics: [SQLFailureDiagnostic(metadata: write),
          SQLFailureDiagnostic(metadata: read, intentSource: write)])
      }
    }
    throw TeaQLError.execution(
      "Persisted state refresh requires entity ID metadata and an ID value")
  }

  private func executeSQL(_ sql: String) throws { try run(sql, parameters: []) }

  private func mutationSQLTrace(_ mutation: Mutation, operation: String) -> [TraceNode] {
    let reason = mutation.auditReason ?? ""
    return TraceChain.canonical((mutation.mutationLineage ?? [
      TraceNode(entity: mutation.entity.name, comment: reason, purpose: "", kind: "auditReason")
    ]) + [
      TraceNode(entity: mutation.entity.name, comment: "", purpose: "", kind: "entity",
        entityID: mutation.id ?? mutation.entity.idProperty.flatMap { mutation.values[$0.name] }),
    ], backend: "sqlite", operation: operation)
  }

  private func querySQLTrace(_ request: QueryRequest) -> [TraceNode] {
    // Origin and intent belong to the request, not supplied diagnostic frames.
    return TraceChain.canonical([
      TraceNode(entity: request.originEntity, comment: request.intent.comment, purpose: "", kind: "comment"),
      TraceNode(entity: request.originEntity, comment: request.intent.purpose, purpose: "", kind: "purpose"),
    ] + request.query.tracePath.filter { $0.kind.lowercased() == "relation" },
      backend: "sqlite", operation: "select")
  }

  private func elapsedMicros(since startedAt: UInt64) -> UInt64 {
    (DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000
  }

  private func run(_ sql: String, parameters: [TeaQLValue]) throws {
    var statement: OpaquePointer?
    if sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement {
      defer { sqlite3_finalize(statement) }
      try bind(parameters, to: statement)
      if !(sqlite3_step(statement) == SQLITE_DONE) { throw currentError(sql: sql) }
      return
    }
    throw currentError(sql: sql)
  }

  private func scalarInt64(_ sql: String, parameters: [TeaQLValue]) throws -> Int64? {
    var statement: OpaquePointer?
    if sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement {
      defer { sqlite3_finalize(statement) }
      try bind(parameters, to: statement)
      switch sqlite3_step(statement) {
      case SQLITE_ROW: return sqlite3_column_int64(statement, 0)
      case SQLITE_DONE: return nil
      default: throw currentError(sql: sql)
      }
    }
    throw currentError(sql: sql)
  }

  private func bind(_ values: [TeaQLValue], to statement: OpaquePointer) throws {
    for (offset, value) in values.enumerated() {
      let index = Int32(offset + 1)
      let result: Int32
      switch value {
      case .null: result = sqlite3_bind_null(statement, index)
      case .bool(let value): result = sqlite3_bind_int(statement, index, value ? 1 : 0)
      case .int(let value): result = sqlite3_bind_int64(statement, index, value)
      case .uint(let value) where value <= UInt64(Int64.max):
        result = sqlite3_bind_int64(statement, index, Int64(value))
      case .double(let value):
        if !value.isFinite { throw SQLiteError.unsupportedValue("non-finite floating-point value") }
        result = sqlite3_bind_double(statement, index, value)
      case .decimal(let value): result = try bindText(String(describing: value), statement, index)
      case .string(let value): result = try bindText(value, statement, index)
      case .calendarDate(let value): result = try bindText(value, statement, index)
      case .localDateTime(let value): result = try bindText(value, statement, index)
      case .timestamp(let value): result = sqlite3_bind_int64(statement, index, value)
      case .date(let value):
        result = try bindText(ISO8601DateFormatter().string(from: value), statement, index)
      case .data(let value):
        result = value.withUnsafeBytes { bytes in
          sqlite3_bind_blob(
            statement, index, bytes.baseAddress, Int32(bytes.count), sqliteTransient)
        }
      case .array, .object:
        result = try bindText(
          String(data: try JSONEncoder().encode(value), encoding: .utf8)!, statement, index)
      default: throw SQLiteError.unsupportedValue(render(value))
      }
      if result != SQLITE_OK { throw currentError(sql: nil) }
    }
  }

  private func bindText(_ value: String, _ statement: OpaquePointer, _ index: Int32) throws -> Int32 {
    if let count = Int32(exactly: value.utf8.count) {
      // -1 means strlen, not the Swift string length. NUL is valid ordinary
      // text and must also reach the Decimal CHECK rather than hiding a suffix.
      return value.withCString { sqlite3_bind_text(statement, index, $0, count, sqliteTransient) }
    }
    throw TeaQLError.execution("SQLite text exceeds the supported byte length")
  }

  private func decode(_ statement: OpaquePointer, index: Int32,
    type: PropertyType?, property: PropertyDescriptor?, entity: EntityDescriptor) throws -> TeaQLValue
  {
    let storageType = sqlite3_column_type(statement, index)
    if type == .bool && storageType != SQLITE_NULL {
      if let property {
        if storageType != SQLITE_INTEGER {
          throw CheckException([ModeledBoolean.invalidValue(entity: entity, property: property)])
        }
        let value = sqlite3_column_int64(statement, index)
        if !(value == 0 || value == 1) {
          throw CheckException([ModeledBoolean.invalidValue(entity: entity, property: property)])
        }
        return .bool(value == 1)
      }
      throw TeaQLError.execution("Boolean result lacks source field metadata")
    }
    if type == .decimal && storageType != SQLITE_NULL && storageType != SQLITE_TEXT {
      throw TeaQLError.execution("SQLite Decimal value is not stored as exact text; migrate the column before reading")
    }
    switch storageType {
    case SQLITE_NULL: return .null
    case SQLITE_INTEGER:
      let value = sqlite3_column_int64(statement, index)
      if type == .timestamp { return .timestamp(value) }
      return .int(value)
    case SQLITE_FLOAT:
      let value = sqlite3_column_double(statement, index)
      if !value.isFinite {
        throw SQLiteError.unsupportedValue("non-finite stored floating-point value")
      }
      return .double(value)
    case SQLITE_BLOB:
      let count = Int(sqlite3_column_bytes(statement, index))
      if let bytes = sqlite3_column_blob(statement, index) {
        return .data(Data(bytes: bytes, count: count))
      }
      return .data(Data())
    default:
      let textPointer = sqlite3_column_text(statement, index)
      let byteCount = sqlite3_column_bytes(statement, index)
      if type == .decimal && byteCount > 256 {
        throw TeaQLError.execution("SQLite Decimal text is invalid or exceeds supported precision")
      }
      if let text = sqliteText(textPointer, count: byteCount) {
        if type == .decimal {
          if let decimal = parseExactDecimal(text) {
            return .decimal(decimal)
          }
          throw TeaQLError.execution("SQLite Decimal text is invalid or exceeds supported precision")
        }
        if type == .date {
          // `.date` is used by generated Swift `Date` properties for both
          // calendar dates and audit instants. Preserve a full ISO-8601 instant
          // as a typed Date; only the date-only storage form is a calendar date.
          if let instant = ISO8601DateFormatter().date(from: text) { return .date(instant) }
          return .calendarDate(text)
        }
        if type == .localDateTime { return .localDateTime(text) }
        if type == .timestamp {
          if let date = ISO8601DateFormatter().date(from: text) { return .date(date) }
          let formatter = DateFormatter()
          formatter.locale = Locale(identifier: "en_US_POSIX")
          formatter.timeZone = TimeZone(secondsFromGMT: 0)
          formatter.dateFormat = type == .date ? "yyyy-MM-dd" : "yyyy-MM-dd HH:mm:ss"
          if let date = formatter.date(from: text) { return .date(date) }
        }
        return .string(text)
      }
      throw TeaQLError.execution("SQLite text contains invalid UTF-8")
    }
  }

  private func currentError(sql: String?) -> SQLiteError {
    .sqlite(
      code: sqlite3_errcode(database), message: String(cString: sqlite3_errmsg(database)), sql: sql)
  }

  private func normalizedValues(
    _ values: TeaQLRecord, for entity: EntityDescriptor
  ) throws -> TeaQLRecord {
    var normalized: TeaQLRecord = [:]
    for (inputName, value) in values {
      let property = try requireProperty(inputName, entity)
      if let violation = ModeledBoolean.violation(value, entity: entity, property: property) {
        throw CheckException([violation])
      }
      if let existing = normalized[property.name], existing != value {
        throw TeaQLError.execution(
          "Conflicting mutation values for \(entity.name).\(property.name)")
      }
      normalized[property.name] = value
    }
    return normalized
  }

  private func requireProperty(_ name: String, _ entity: EntityDescriptor) throws
    -> PropertyDescriptor
  {
    if let property = entity.property(named: name) {
      return property
    }
    throw TeaQLError.unknownProperty(entity: entity.name, property: name)
  }

  private func quote(_ identifier: String) -> String {
    "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
  }

  private func render(_ value: TeaQLValue) -> String {
    switch value {
    case .null: "null"
    case .bool(let value): String(value)
    case .int(let value): String(value)
    case .uint(let value): String(value)
    case .double(let value): String(value)
    case .decimal(let value): String(describing: value)
    case .string(let value): value
    case .calendarDate(let value): value
    case .localDateTime(let value): value
    case .timestamp(let value): String(value)
    case .date(let value): ISO8601DateFormatter().string(from: value)
    case .data: "<data>"
    case .array: "<array>"
    case .object: "<object>"
    }
  }
}

private final class SQLiteHandle: @unchecked Sendable {
  let pointer: OpaquePointer

  init(_ pointer: OpaquePointer) { self.pointer = pointer }
  deinit { sqlite3_close(pointer) }
}
