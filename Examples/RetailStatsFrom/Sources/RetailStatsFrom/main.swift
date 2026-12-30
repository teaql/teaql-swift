import Foundation
import GeneratedTeaQL
import TeaQLCore
import TeaQLSQLite

let service = try SQLiteDataService(path: ":memory:")
var runtime = TeaQLRuntime()
try runtime.install(GeneratedRuntimeModule.module)
let context = UserContext(runtime: runtime, queryExecutor: service, mutationExecutor: service,
  requestPolicy: RequestPolicy { $0 }, querySQLLogEnabled: false, mutationSQLLogEnabled: false)
try await context.ensureSchema(GeneratedRuntimeModule.module)
let (a, b) = try await seed(context)

func octoberOrders() -> SalesOrderRequest<RequestDraft> {
  Q.salesOrdersWithMinimalFields()
    .withBusinessDateGreaterThanOrEqualTo(day("2026-10-01"))
    .withBusinessDateLessThan(day("2026-11-01"))
    .withCurrencyCodeIs("CNY")
    .countAs("orders").sumTotalMinorAs("amount")
}

func paid() -> SalesOrderRequest<RequestDraft> {
  octoberOrders().withOrderStatusIsPaid()
}

// One typed parent query. Every child groups, counts and sums in SQLite.
let stores = try await Q.retailStoresWithMinimalFields()
  .selectStoreCode().orderByStoreCodeAscending().limit(20)
  .statsFromSalesOrdersAs("byStatus", octoberOrders().groupByOrderStatusAs("status"))
  .statsFromSalesOrdersAs("byChannel", paid().groupBySalesChannelAs("channel"))
  .statsFromSalesOrdersAs("byMember", paid().groupByMemberAccountAs("member"))
  .statsFromSalesOrdersAs("byDay", paid().groupByBusinessDateAs("day"))
  .comment("Compare October orders by store")
  .purpose("Track conversion and paid demand by channel, member and day")
  .executeForList(context)

func row(_ key: String, _ value: TeaQLValue, _ orders: Int64, _ amount: Int64) -> TeaQLValue {
  .object([key: value, "orders": .int(orders), "amount": .int(amount)])
}

func check(_ store: RetailStore, _ alias: String, _ expected: [TeaQLValue]) throws {
  let actual = store.dynamicProperties.value(alias)
  guard actual == .array(expected) else {
    throw TeaQLError.execution("\(alias) expected \(expected), got \(String(describing: actual))")
  }
  print("  \(alias) \(String(decoding: try JSONEncoder().encode(actual), as: UTF8.self))")
}

guard stores.count == 3 else { throw TeaQLError.execution("Expected three stores") }
print("E1")
try check(stores[0], "byStatus", [row("status", .int(1001), 1, 10000), row("status", .int(1003), 1, 20000)])
try check(stores[0], "byChannel", [row("channel", .int(1001), 1, 20000)])
try check(stores[0], "byMember", [row("member", .int(a), 1, 20000)])
try check(stores[0], "byDay", [row("day", .calendarDate("2026-10-02"), 1, 20000)])
print("E2")
try check(stores[1], "byStatus", [row("status", .int(1003), 2, 120000)])
try check(stores[1], "byChannel", [row("channel", .int(1001), 1, 30000), row("channel", .int(1002), 1, 90000)])
try check(stores[1], "byMember", [row("member", .int(a), 1, 90000), row("member", .int(b), 1, 30000)])
try check(stores[1], "byDay", [row("day", .calendarDate("2026-10-03"), 1, 30000),
                               row("day", .calendarDate("2026-10-04"), 1, 90000)])
print("E3")
for alias in ["byStatus", "byChannel", "byMember", "byDay"] {
  try check(stores[2], alias, [])
}
print("PASS Case 008 · 3 stores · 4 dimensions")
