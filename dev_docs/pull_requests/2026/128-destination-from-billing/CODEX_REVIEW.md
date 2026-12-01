# PR #128 · Offer the billing address at checkout

- **BUG - MEDIUM**. Changing the billing city discarded a manually selected delivery city if its name matched the previous billing city. The picker now marks an automatic selection on the cart. Manual destination writes clear the marker. The LiveView regression changes billing after checkout opens with a matching delivery city already on the cart. A separate regression reselects an automatically chosen city explicitly, then attempts a stale automatic clear.
- **BUG - MEDIUM**. An automatic carrier result could overwrite another tab's destination between the component check and the write. Automatic writes now check the destination, country, method and service under the cart row lock.
- **NITPICK**. Two identical punctuation-only strings passed the city comparison. The exact-name branch now requires a letter or number, with a regression assertion.

The checkout picker and address-suggestion suites passed with PostgreSQL (224 tests).
