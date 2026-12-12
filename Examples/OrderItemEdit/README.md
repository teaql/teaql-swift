# Edit an order line

From the repository root, use the Swift toolchain in `.swift-version` and
the SQLite development library to run the order desk.

```sh
swift run teaql-order-item-edit
swift run teaql-order-item-edit 9
```

The desk loads an existing line from an in-memory SQLite database. Its quantity
starts at 2. The customer receives a JSON object, changes the quantity to 5
by default, and submits the same `_secureDocRef`. The desk checks the restored
ID and saves with an optimistic version check. The final JSON comes from
a fresh database read and contains a reference to the updated version.

Each run starts a new database and generates its own key. Set
`TEAQL_SECURE_DOC_REF_KEY` to a Base64-encoded 32-byte key to supply your own.
