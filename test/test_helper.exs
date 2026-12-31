require Logger

# Test helper for PhoenixKitEcommerce.
#
# Level 1: Unit tests (schemas, changesets, pure functions) always run.
# Level 2: Integration tests (tagged `:integration` via
#          PhoenixKitEcommerce.DataCase / LiveCase) require PostgreSQL —
#          automatically excluded when the database is unavailable.
#
# First-time setup:
#
#   createdb phoenix_kit_ecommerce_test
#
# After that, `mix test` boots the repo, runs core's versioned migrations
# via `PhoenixKit.Migration.ensure_current/2`, applies this module's own
# chain (`PhoenixKitEcommerce.Migrations`) on top, and lets the Ecto
# sandbox handle isolation.

# Mix normally compiles test/support via elixirc_paths. Load those modules
# before the harness uses them, requiring source only if the BEAM is absent.
support_dir = Path.expand("support", __DIR__)

[
  {PhoenixKitEcommerce.Test.Repo, "test_repo.ex"},
  {PhoenixKitEcommerce.Test.Layouts, "test_layouts.ex"},
  {PhoenixKitEcommerce.Test.Hooks, "hooks.ex"},
  {PhoenixKitEcommerce.Test.Router, "test_router.ex"},
  {PhoenixKitEcommerce.Test.Endpoint, "test_endpoint.ex"},
  {PhoenixKitEcommerce.ActivityLogAssertions, "activity_log_assertions.ex"},
  {PhoenixKitEcommerce.NotificationAssertions, "notification_assertions.ex"},
  {PhoenixKitEcommerce.CheckoutFixtures, "checkout_fixtures.ex"},
  {PhoenixKitEcommerce.ShopifyFixtures, "shopify_fixtures.ex"},
  {PhoenixKitEcommerce.SearchFixtures, "search_fixtures.ex"},
  {PhoenixKitEcommerce.DataCase, "data_case.ex"},
  {PhoenixKitEcommerce.LiveCase, "live_case.ex"},
  {PhoenixKitEcommerce.CartApiFixtures, "cart_api_fixtures.ex"},
  {PhoenixKitEcommerce.APIFixtures, "api_fixtures.ex"},
  {PhoenixKitEcommerce.APICase, "api_case.ex"},
  {PhoenixKitEcommerce.OrderFixtures, "order_fixtures.ex"},
  {PhoenixKitEcommerce.Test.FakeOnlinePayment, "fake_online_payment.ex"},
  {PhoenixKitEcommerce.StockFixtures, "stock_fixtures.ex"},
  {PhoenixKitEcommerce.Test.ReqAdapter, "req_adapter.ex"}
]
|> Enum.each(fn {module, file} ->
  unless Code.ensure_loaded?(module), do: Code.require_file(file, support_dir)
end)

alias PhoenixKitEcommerce.Test.Repo, as: TestRepo

db_name =
  Application.get_env(:phoenix_kit_ecommerce, TestRepo, [])[:database] ||
    "phoenix_kit_ecommerce_test"

# One classified connection attempt, with the repo's OWN credentials and
# transport, before anything starts the pool.
#
# This replaces a `psql -lqt` listing. That check asked the wrong question:
# it ran as the shell's user over a unix socket, so it reported "the
# database is there" and said nothing about whether the CONFIGURED role
# could reach it over TCP. When it could not, the answer arrived minutes
# later as a pool checkout timeout that reads like a flaky test.
db_check =
  case PhoenixKit.TestSupport.PostgresPreflight.check(
         Application.get_env(:phoenix_kit_ecommerce, PhoenixKitEcommerce.Test.Repo, [])
       ) do
    :ok ->
      :exists

    {:error, _reason, message} ->
      IO.puts(:stderr, "\n" <> message)
      :not_found
  end

repo_available =
  if db_check == :not_found do
    IO.puts("""

      Cannot reach test database "#{db_name}" — integration tests excluded.
       The reason is printed above.
    """)

    false
  else
    try do
      {:ok, _} = TestRepo.start_link()

      # Build the schema directly from core's versioned migrations — same
      # call the host app makes in production. `ensure_current/2`
      # re-applies any newly-shipped Vxxx migrations on every boot.
      PhoenixKit.Migration.ensure_current(TestRepo, log: false)

      # ...then ai's chain (prompts and endpoints for the translation tools; an
      # optional dependency that is present in the test build)...
      if Code.ensure_loaded?(PhoenixKitAI.Migrations),
        do: Enum.each(PhoenixKitAI.Migrations.up_statements(), &TestRepo.query!/1)

      # ...then billing's own chain, first: this module's tables reference
      # billing's (core 3.0 creates neither), and checkout converts a cart
      # through its schemas directly.
      # `phoenix_kit_currencies` is created by CORE's migrations, but
      # billing (floor raised to "~> 0.11" for per-domain-currency) OWNS
      # extending it — `rounding_rule`, `rate_updated_at`, the partial
      # default-currency index — via its own versioned chain, never core's.
      # Without this, a freshly fetched billing (0.11+) raises
      # `undefined_column: rounding_rule` on every currency read, since
      # core's schema never grows that column itself.
      Enum.each(PhoenixKitBilling.Migrations.up_statements(), &TestRepo.query!/1)

      # ...and the module-owned chain on top. V1 was purely adoptive over
      # core's baseline, so skipping it changed nothing; V2 is not — it
      # drops the `DEFAULT 'USD'` core declares on the four `currency`
      # columns, and a test database that never ran it would still hand
      # out "USD" behind the schemas' backs. `up/1` needs an
      # `Ecto.Migration` runner, so the statements are executed directly —
      # that is exactly what `up_statements/1` exists for, and every one of
      # them is idempotent.
      Enum.each(PhoenixKitEcommerce.Migrations.up_statements(), &TestRepo.query!/1)

      # ...and, when catalogue is loaded, the entities and catalogue
      # chains — in that order, the same way catalogue's own test helper
      # runs them. Core's baseline creates the `phoenix_kit_cat_*` tables
      # in their V1 shape only; catalogue's V2 adds the per-language `slug`
      # column its `Item`/`Category` schemas insert, so a database built
      # without this chain fails every `:catalogue` test with
      # `undefined_column: slug` from inside `create_item/2`.
      if Code.ensure_loaded?(PhoenixKitCatalogue.Migrations) do
        Enum.each(PhoenixKitEntities.Migrations.up_statements("public"), &TestRepo.query!/1)
        Enum.each(PhoenixKitCatalogue.Migrations.up_statements("public"), &TestRepo.query!/1)
      end

      # ...and warehouse's: core 3.x creates no warehouse tables, and the stock
      # tests post real goods issues.
      if Code.ensure_loaded?(PhoenixKitWarehouse.Migrations) do
        Enum.each(PhoenixKitWarehouse.Migrations.up_statements("public"), &TestRepo.query!/1)
      end

      Ecto.Adapters.SQL.Sandbox.mode(TestRepo, :manual)
      true
    rescue
      e ->
        IO.puts("""

          Could not connect to test database — integration tests excluded.          The reason is printed above.
          Error: #{Exception.message(e)}
        """)

        false
    catch
      :exit, reason ->
        IO.puts("""

          Could not connect to test database — integration tests excluded.          The reason is printed above.
          Error: #{inspect(reason)}
        """)

        false
    end
  end

Application.put_env(:phoenix_kit_ecommerce, :test_repo_available, repo_available)

# Minimal PhoenixKit services needed by the context layer.
{:ok, _pid} = PhoenixKit.PubSub.Manager.start_link([])

# `PhoenixKitCatalogue.Catalogue.PubSub.broadcast/3` (fired on every
# catalogue mutation) needs a `Phoenix.PubSub` server registered as
# `PhoenixKit.PubSub` — the host app provides this in production, and
# `phoenix_kit_catalogue`'s own test suite starts it the same way. Only
# relevant when `phoenix_kit_catalogue` is loaded, so a build without it starts
# no extra process.
if Code.ensure_loaded?(PhoenixKitCatalogue) do
  case Phoenix.PubSub.Supervisor.start_link(name: PhoenixKit.PubSub) do
    {:ok, _} -> :ok
    {:error, {:already_started, _}} -> :ok
  end
end

# The permission layer resolves a sub-permission through the module
# registry: `Scope.can?/2` requires `feature_enabled?/1`, which asks the
# registry which module owns a key. Without the registry running, EVERY
# `can?/2` answers false and the authorization tests would pass for the
# wrong reason (denied because the registry is missing, not because the
# capability is). Starting it here mirrors production, where the host app
# boots it.
{:ok, _pid} = PhoenixKit.ModuleRegistry.start_link([])
:ok = PhoenixKit.ModuleRegistry.register(PhoenixKitEcommerce)

# Flows that register users go through the Hammer-backed rate limiter.
# Without this its ETS table is absent and registration crashes. Mirrors
# core's `phoenix_kit/test/test_helper.exs`.
{:ok, _pid} = PhoenixKit.Users.RateLimiter.Backend.start_link([])

# Force PhoenixKit's URL prefix cache to "/" for tests so `Routes.path/1`
# etc. produce paths the test router can match. Admin paths always get
# the default locale ("en") prefix, so our router scope is `/en/admin/shop`.
:persistent_term.put({PhoenixKit.Config, :url_prefix}, "/")

# Start the test Endpoint so Phoenix.LiveViewTest can drive our LiveViews
# via `live/2` with real URLs. Runs with `server: false`, so no port is
# opened. Only starts when the test DB is available — without DB,
# LiveView tests are excluded anyway.
if repo_available do
  {:ok, _} = PhoenixKitEcommerce.Test.Endpoint.start_link()
end

# `TranslationSweepWorker`'s self-rescheduling chain (design §4.3) needs a
# real, registered `Oban` instance to call `Oban.insert/1` /
# `Oban.cancel_job/1` against. `testing: :manual` (config/test.exs) means
# nothing it starts ever runs a job on its own — no queue, no plugins, no
# stager — every DB write it does still lands through the caller's own
# sandboxed connection, exactly like any other `Repo` call from within a
# test. Only started when the test DB is up; without it there's no
# `oban_jobs` table to point at.
if repo_available do
  {:ok, _} = Oban.start_link(Application.fetch_env!(:phoenix_kit_ecommerce, Oban))
end

integration_exclude = if repo_available, do: [], else: [:integration]

# `phoenix_kit_catalogue` is an OPTIONAL dependency — the
# `ProductSource.Catalogue` adapter's own tests need it loaded (a real
# `PhoenixKitCatalogue.Schemas.Item`/`Category` struct for the pure view
# tests, a live catalogue DB for the query tests) and are tagged
# `:catalogue` so they run whenever the package is loaded, and are excluded
# from a build that leaves it out.
catalogue_exclude =
  if Code.ensure_loaded?(PhoenixKitCatalogue) do
    []
  else
    Logger.info(
      "[test_helper] phoenix_kit_catalogue not loaded — ProductSource.Catalogue " <>
        "tests excluded. They run in any build that has the package."
    )

    [:catalogue]
  end

# The admin API's tests depend on what the build has, so each family runs only
# against a build that has what it needs. Run the suite once per build and read
# the excluded count.
#
#   :catalogue_api     a catalogue with the API (resolve_refs/2, update_items/2)
#   :old_catalogue     a catalogue WITHOUT it
#   :no_catalogue      no phoenix_kit_catalogue at all
#   :warehouse         phoenix_kit_warehouse with SourceKinds
#   :warehouse_line_options  a Warehouse that keeps product options on lines
catalogue_loaded? = Code.ensure_loaded?(PhoenixKitCatalogue)
catalogue_api? = PhoenixKitEcommerce.API.Gate.catalogue_api_ready?()

admin_api_exclude =
  [
    if(catalogue_api?, do: nil, else: :catalogue_api),
    if(catalogue_loaded? and not catalogue_api?, do: nil, else: :old_catalogue),
    if(catalogue_loaded?, do: :no_catalogue, else: nil),
    if(Code.ensure_loaded?(PhoenixKitWarehouse.SourceKinds), do: nil, else: :warehouse),
    if(PhoenixKitEcommerce.StockTracking.line_options_supported?(),
      do: nil,
      else: :warehouse_line_options
    )
  ]
  |> Enum.reject(&is_nil/1)

IO.puts("[test_helper] admin API test families excluded: #{inspect(admin_api_exclude)}")

# Billing's avatar-dropdown gate (`PhoenixKitBilling.user_menu_with_shop?/1`).
# Billing releases up to 0.21.0 do not define it, so the test that drives it
# runs once the dep resolves to a release that does.
billing_user_menu_exclude =
  if Code.ensure_loaded?(PhoenixKitBilling) and
       function_exported?(PhoenixKitBilling, :user_menu_with_shop?, 1) do
    []
  else
    Logger.info(
      "[test_helper] PhoenixKitBilling.user_menu_with_shop?/1 not available - billing " <>
        "avatar-dropdown gate test excluded. It will run automatically once " <>
        "`phoenix_kit_billing` is upgraded to a release that ships it."
    )

    [:requires_billing_user_menu]
  end

# The order tools read the revision and the external system's mark of an order,
# which billing keeps from the release that has `put_order_sync/2`. Tests of
# them are tagged :billing_order_sync and excluded on an older billing.
billing_order_sync_exclude =
  if Code.ensure_loaded?(PhoenixKitBilling) and
       function_exported?(PhoenixKitBilling, :put_order_sync, 2) do
    []
  else
    Logger.info(
      "[test_helper] PhoenixKitBilling.put_order_sync/2 not available - the order tool " <>
        "tests (:billing_order_sync) excluded. They run once `phoenix_kit_billing` is " <>
        "upgraded to a release that ships it."
    )

    [:billing_order_sync]
  end

# Online payment at checkout starts the payment through billing's
# `start_order_payment/2`. The tests of the real chain (a stubbed Stripe, the
# provider's webhook) are tagged :billing_start_order_payment and run once the
# resolved billing has the function; the rest use `FakeOnlinePayment`.
billing_start_order_payment_exclude =
  if Code.ensure_loaded?(PhoenixKitBilling) and
       function_exported?(PhoenixKitBilling, :start_order_payment, 2) do
    []
  else
    Logger.info(
      "[test_helper] PhoenixKitBilling.start_order_payment/2 not available - the real " <>
        "online-payment chain tests (:billing_start_order_payment) excluded."
    )

    [:billing_start_order_payment]
  end

# The suite runs with the shop ON, committed once here. A settings write takes a
# row lock (core's `History.lock_current/1`) and a sandbox holds it until its test
# ends, so async tests writing this key in setup queue on the one row; whichever
# waits past the 15s connection timeout fails with `query_canceled` or
# `tcp recv: closed`, in a setup that looks nothing like the cause. Serial tests
# still write it (DataCase, LiveCase), where there is nothing to queue behind.
if repo_available do
  Ecto.Adapters.SQL.Sandbox.unboxed_run(TestRepo, fn ->
    {:ok, _} = PhoenixKit.Settings.update_setting("shop_enabled", "true")
  end)
end

# The typo fallback needs the pg_trgm extension. Without it those tests are
# excluded (and counted in the summary), never silently passed.
trigram_exclude =
  if repo_available do
    try do
      Ecto.Adapters.SQL.Sandbox.unboxed_run(TestRepo, fn ->
        TestRepo.query("SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_trgm')", [])
      end)
      |> case do
        {:ok, %{rows: [[true]]}} -> []
        _other -> [:requires_pg_trgm]
      end
    rescue
      _error -> [:requires_pg_trgm]
    end
  else
    []
  end

# The claim-path exclusion test (`:analytics`) needs the optional analytics module.
analytics_exclude =
  if Code.ensure_loaded?(PhoenixKitWebAnalytics.Config) do
    []
  else
    Logger.info(
      "[test_helper] phoenix_kit_web_analytics not loaded - the claim-path exclusion " <>
        "test (:analytics) excluded."
    )

    [:analytics]
  end

# Billing's `assign_order_user/3`. Without it the shop writes the rows itself,
# which the other claim tests cover; the `:needs_billing_assign` ones are
# excluded, and counted as such.
billing_assign_exclude =
  if Code.ensure_loaded?(PhoenixKitBilling) and
       function_exported?(PhoenixKitBilling, :assign_order_user, 3) do
    []
  else
    Logger.info(
      "[test_helper] billing has no assign_order_user/3 - its tests " <>
        "(:needs_billing_assign) excluded."
    )

    [:needs_billing_assign]
  end

# Tests for behaviour that exists in local core but not in the released pin.
# They fail against Hex because the feature isn't there yet, so the default
# run skips them:
#
#     PHOENIX_KIT_PATH=../phoenix_kit mix test --include needs_unreleased_core
#
# Currently: PhoenixKit.Migrations.ModuleChain (the shared migration-version
# reader). Delete each from the tests and this line once the pin catches up.
unreleased_core_exclude = [:needs_unreleased_core]

ExUnit.start(
  exclude:
    integration_exclude ++
      unreleased_core_exclude ++
      catalogue_exclude ++
      billing_assign_exclude ++
      admin_api_exclude ++
      billing_user_menu_exclude ++
      billing_order_sync_exclude ++
      billing_start_order_payment_exclude ++
      trigram_exclude ++ analytics_exclude
)
