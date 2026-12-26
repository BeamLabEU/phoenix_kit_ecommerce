# Design decisions (2026-12-26)

Leftovers from the review rounds of PR #140, settled with the external AI panel.
Panel: codex (GPT-6.3-Astra), grok (Grok 4.7), agy (Gemini 4 Neon, told to use no tools), vibe (Mistral Large 4), kimi (K3.1 Pro). Each seat gave a verdict per item on a brief with file:line context; decisions below follow the arguments, not the vote count. Items marked **Max** are not built: they are data-model, hard-to-undo, money/pricing or visible privacy/security calls.

| # | Question | Decision | Why |
|---|---|---|---|
| EC1 | Shipments History capped at 200 | Order-number / tracking-number search applied to every section's list and count; History hint says older shipments are reachable by search | Grok, agy, vibe: the operator's real question is "where is order X's parcel"; makes the hint true. Codex preferred paging (reachability without a key); noted as a follow-up. |
| EC2 | Buyer sees draft orders | Drafts (and trashed orders) are left out of My Orders and refused on the order details page | A draft is the admin's work in progress. Follow-up for Billing: `list_user_orders/3` should leave the trash out itself. |
| EC3 | Failed guest-mode save leaves the radio selected | A revision assign bumped on every toggle error re-renders the toggle inputs under new ids, so the DOM resets to the stored value | Server-only, fixes the page's click-saved toggles at once. Not browser-verified. |
| EC4 | Digital file / limits never delivered | File, download limit and expiry fields hidden from the form (columns and stored values kept); dashboard card and README say digital means "no shipping, deliver the file yourself" | Real delivery needs a download counter (schema) and signed paid-file links: a separate design for Max if wanted. |
| EC5 | New-order notifications go to manage_carts | Union of `shop.manage_orders` and `shop.manage_carts` holders (deduplicated); permission description and README say so; link logic unchanged | Grok, agy, vibe: nobody notified today stops being notified. Codex preferred manage_orders only (cart-only roles see order totals); cart roles already see cart contents and contact details. |
