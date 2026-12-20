# Open items

Items not ready for a `# TODO` in the code. Moved from `AGENTS.md` on 2026-12-20.


- **Remove the `compat/` namespace** (and `elixirc_options:
  [ignore_module_conflict: true]` in `mix.exs`) one release after the one
  that ships it deprecated. Core no longer references
  `PhoenixKit.Modules.Shop`; what remains is checking each host for the old
  names.
- **Deprecate `phoenix_kit_shop_products` / `phoenix_kit_shop_categories` and
  the two slug projections** in favour of `phoenix_kit_catalogue` once the
  storefront switches — by a host-side `COMMENT ON TABLE … 'deprecated …'`,
  never a DROP, and not part of this chain.
