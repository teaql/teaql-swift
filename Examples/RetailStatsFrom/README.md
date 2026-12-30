# Case 008 · Store sales in four dimensions

Which orders converted, and where did paid sales come from? The [Swift report](Sources/RetailStatsFrom/main.swift) answers both questions for each store with one typed parent request. It uses four `statsFromSalesOrdersAs` calls over the same sales-order collection. Each child request defines its own filters, grouping key and two measures.

Run from the repository root with Swift 6 and the SQLite development headers and Node.js.

```sh
bash Examples/RetailStatsFrom/verify.sh
```

The script checks generated fixture hashes, builds against this runtime checkout and runs an in-memory SQLite example. The [fixture](Sources/RetailStatsFrom/Seed.swift) uses generated, audited writes. It includes a November order and a USD order to test both boundaries of the report's scope.

## What to expect

All four arrays contain October 2026 CNY orders. Each row carries a group key, `orders` and `amount` in fen. The status view includes drafts. The channel, member and day views use the generated `withOrderStatusIsPaid()` predicate to include paid orders only.

| Dimension | E1 | E2 |
| --- | --- | --- |
| `byStatus` | Draft 10,000 and paid 20,000 | Two paid orders totaling 120,000 |
| `byChannel` | Online 20,000 | Online 30,000 and counter 90,000 |
| `byMember` | A 20,000 | A 90,000 and B 30,000 |
| `byDay` | Oct 2, 20,000 | Oct 3, 30,000 and Oct 4, 90,000 |

E3 has no orders. It remains in the result with four empty arrays. The program verifies every group and both measures, including the two paid E2 orders that share a status. Member keys in the output are generated IDs.

One terminal call loads the stores. The runtime batches all store IDs for each dimension, and SQLite groups by the store key and the requested dimension. This fixture uses five report reads in total. The application only reads and checks the returned groups.

## Generated sources

[model.xml](model.xml) is the Case 008 retail model. The [swift-lib-core fixture](swift-lib-core/fixture-manifest.json) was generated with the local development generator that supports typed `statsFrom`. The [application manifest](Package.swift) selects the matching runtime from this checkout. Published packages may predate this API.

Inspect the model-aware query surface with the same generator before changing the report.

```sh
cd Examples/RetailStatsFrom
cargo teaql swift-assist-query/retail_store.sales_order_list --input model.xml
cargo teaql swift-assist-query/sales_order.order_status --input model.xml
cargo teaql swift-assist-query/sales_order.total_minor --input model.xml
```
