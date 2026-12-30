import Foundation
import GeneratedTeaQL
import TeaQLCore

func day(_ iso: String) -> Date {
  ISO8601DateFormatter().date(from: iso + "T00:00:00Z")!
}

func seed(_ context: UserContext) async throws -> (Int64, Int64) {
  let reason = "Seed case 008 in a fresh in-memory database"
  let purpose = "Verify store statistics"
  var region = try await Q.salesRegions().comment(reason).purpose(purpose).newEntity(context)
  region.updateRetailGroup(1)
  region.updateRegionCode("EAST")
  region.updateName("East District")
  let east = try await region.auditAs(reason).save(context)
  let eastID = try E.salesRegion(east).id().eval()!

  func store(_ code: String) async throws -> Int64 {
    var entity = try await Q.retailStores().comment(reason).purpose(purpose).newEntity(context)
    entity.updateSalesRegion(eastID)
    entity.updateStoreCode(code)
    entity.updateName(code)
    entity.updateFloorSqm(800)
    let saved = try await entity.auditAs(reason).save(context)
    return try E.retailStore(saved).id().eval()!
  }
  func member(_ code: String) async throws -> Int64 {
    var entity = try await Q.memberAccounts().comment(reason).purpose(purpose).newEntity(context)
    entity.updateRetailGroup(1)
    entity.updateMemberCode(code)
    let saved = try await entity.auditAs(reason).save(context)
    return try E.memberAccount(saved).id().eval()!
  }

  let e1 = try await store("E1"), e2 = try await store("E2")
  _ = try await store("E3")
  let a = try await member("A"), b = try await member("B")
  func order(_ no: String, _ date: String, _ store: Int64, _ member: Int64,
             _ channel: Int64, _ status: Int64, _ amount: Int64, currency: String = "CNY") async throws {
    var entity = try await Q.salesOrders().comment(reason).purpose(purpose).newEntity(context)
    entity.updateRetailStore(store)
    entity.updateMemberAccount(member)
    entity.updateOrderNumber(no)
    entity.updateBusinessDate(day(date))
    entity.updateSalesChannel(channel)
    entity.updateOrderStatus(status)
    entity.updateCurrencyCode(currency)
    entity.updateTotalMinor(amount)
    entity.updateCostMinor(amount / 2)
    _ = try await entity.auditAs(reason).save(context)
  }
  try await order("O1", "2026-10-02", e1, a, 1001, 1003, 20000)
  try await order("O2", "2026-10-02", e1, a, 1001, 1001, 10000)
  try await order("O3", "2026-10-03", e2, b, 1001, 1003, 30000)
  try await order("O4", "2026-10-04", e2, a, 1002, 1003, 90000)
  try await order("O5", "2026-11-01", e1, a, 1002, 1003, 70000)
  try await order("O6", "2026-10-04", e2, b, 1002, 1003, 60000, currency: "USD")
  return (a, b)
}
