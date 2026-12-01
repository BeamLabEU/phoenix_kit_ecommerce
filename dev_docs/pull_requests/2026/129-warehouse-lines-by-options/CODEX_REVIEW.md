# PR #129 · Keep product options on warehouse lines

- **BUG - MEDIUM**. The settings handler inverted the current database value. Two admins clicking an unchecked box could therefore disable the feature. Each click now supplies the intended boolean value. The LiveView regression opens two sessions before either admin enables it.
- **IMPROVEMENT - MEDIUM**. The integration harness enabled the new warehouse tests whenever the module existed. It now uses the production capability check, which requires both functions used by the shop.

The combined PostgreSQL suite with locked dependencies reported 5,952 tests, zero failures and 10 exclusions. The real warehouse order-stock tests, option grouping tests and admin stock-setting tests ran separately with Warehouse commit `cecc88c` (77 tests, zero failures). These exercised the six warehouse-capability exclusions, including paid write-off, shortage handling and refund reversal.
