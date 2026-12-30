import TeaQLCore
import TeaQLSQLite
import Testing

struct StatsFromTests {
  let store = EntityDescriptor(name: "Store", table: "store", properties: [
    PropertyDescriptor(name: "id", type: .int, isID: true),
    PropertyDescriptor(name: "version", type: .int, isVersion: true)])
  let order = EntityDescriptor(name: "Order", table: "orders", properties: [
    PropertyDescriptor(name: "id", type: .int, isID: true),
    PropertyDescriptor(name: "version", type: .int, isVersion: true),
    PropertyDescriptor(name: "store", type: .int),
    PropertyDescriptor(name: "status", type: .int),
    PropertyDescriptor(name: "amount", type: .int)])

  @Test func ranksGroupsWithinParentsAndRetainsEmptyStores() async throws {
    let sqlite = try SQLiteDataService(path: ":memory:")
    let context = UserContext(queryExecutor: sqlite, mutationExecutor: sqlite,
      requestPolicy: RequestPolicy { $0 }, querySQLLogEnabled: false, mutationSQLLogEnabled: false)
    try await context.ensureSchema(RuntimeModule(name: "statistics", entities: [store, order]))
    for id: Int64 in 1...3 {
      _ = try await context.execute(Mutation(kind: .create, entity: store,
        values: ["id": .int(id)], auditReason: "seed stores"))
    }
    for (id, owner, status, amount): (Int64, Int64, Int64, Int64) in [
      (1, 1, 1, 5), (2, 1, 2, 6), (3, 1, 2, 7), (4, 2, 1, 8), (5, 2, 2, 9)] {
      _ = try await context.execute(Mutation(kind: .create, entity: order, values: [
        "id": .int(id), "store": .int(owner), "status": .int(status), "amount": .int(amount)
      ], auditReason: "seed grouped orders"))
    }

    var query = SelectQuery(entity: store)
    query.comment = "inspect store groups"
    query.purpose = "verify statsFrom parent partitioning"
    query.orderBy = [OrderBy("id", .ascending)]
    query.limit = 3
    var child = SelectQuery(entity: order)
    child.groupBy("status", as: "code")
    child.aggregates = [
      QueryAggregate(.count, field: "*", alias: "orders"),
      QueryAggregate(.sum, field: "amount", alias: "total")]
    child.orderBy = [OrderBy("status", .descending)]
    query.statsFrom("orders", foreignKey: "store", alias: "all", query: child)
    child.limit = 1
    child.offset = 1
    query.statsFrom("orders", foreignKey: "store", alias: "second", query: child)
    query.statsFrom("orders", foreignKey: "store", alias: "count", query: SelectQuery(entity: order),
                    singleResult: true)
    let rows = try await context.execute(query).records
    func group(_ code: Int64, _ orders: Int64, _ total: Int64) -> TeaQLValue {
      .object(["code": .int(code), "orders": .int(orders), "total": .int(total)])
    }
    try #require(rows.count == 3)
    #expect(rows[0]["all"] == .array([group(2, 2, 13), group(1, 1, 5)]))
    #expect(rows[0]["second"] == .array([group(1, 1, 5)]))
    #expect(rows[1]["second"] == .array([group(1, 1, 8)]))
    #expect(rows[0]["count"] == .int(3))
    #expect(rows[2]["all"] == .array([]))
    #expect(rows[2]["second"] == .array([]))
    #expect(rows[2]["count"] == .int(0))
  }

  @Test func rejectsLossyScalarAndDuplicateAlias() throws {
    var parent = SelectQuery(entity: store)
    parent.comment = "validate grouped query"
    parent.purpose = "prevent lost groups"
    var request = SelectQuery(entity: order)
    request.groupBy("status", as: "code")
    parent.statsFrom("orders", foreignKey: "store", alias: "one", query: request, singleResult: true)
    #expect(throws: TeaQLError.self) { try parent.validatedForExecution() }
    parent.relationAggregates = []
    parent.statsFrom("orders", foreignKey: "store", alias: "all", query: request)
    _ = try parent.validatedForExecution()
    parent.statsFrom("orders", foreignKey: "store", alias: "all", query: request)
    #expect(throws: TeaQLError.self) { try parent.validatedForExecution() }
  }
}
