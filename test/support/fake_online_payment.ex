defmodule PhoenixKitEcommerce.Test.FakeOnlinePayment do
  @moduledoc """
  Stand-in for `PhoenixKitBilling.start_order_payment/2` in the online-payment
  tests, so they run the same on a billing that lacks it. Point
  `PhoenixKitEcommerce.OnlinePayment` at it with `put_result/1`; every call is
  sent to the process that set it up as `{:start_order_payment, order, opts}`.
  `reset/0` removes the override (the real billing module is used again).
  """

  @env_key :online_payment_module
  @result_key :fake_online_payment_result
  @owner_key :fake_online_payment_owner

  @doc "Uses the fake and makes it answer `result` (an `{:ok, _}` or `{:error, _}`, or `:raise` to raise)."
  def put_result(result) do
    Application.put_env(:phoenix_kit_ecommerce, @env_key, __MODULE__)
    Application.put_env(:phoenix_kit_ecommerce, @result_key, result)
    Application.put_env(:phoenix_kit_ecommerce, @owner_key, self())
  end

  @doc "Uses a billing module without `start_order_payment/2` (an older billing)."
  def put_old_billing do
    Application.put_env(:phoenix_kit_ecommerce, @env_key, PhoenixKitEcommerce.Test.OldBilling)
  end

  def reset do
    Application.delete_env(:phoenix_kit_ecommerce, @env_key)
    Application.delete_env(:phoenix_kit_ecommerce, @result_key)
    Application.delete_env(:phoenix_kit_ecommerce, @owner_key)
  end

  def start_order_payment(order, opts) do
    if owner = Application.get_env(:phoenix_kit_ecommerce, @owner_key),
      do: send(owner, {:start_order_payment, order, opts})

    case Application.get_env(:phoenix_kit_ecommerce, @result_key, {:error, :not_set}) do
      :raise -> raise "start_order_payment failed"
      result -> result
    end
  end
end

defmodule PhoenixKitEcommerce.Test.OldBilling do
  @moduledoc "A billing module as old releases are: no `start_order_payment/2`."
end

defmodule PhoenixKitEcommerce.Test.FakeProviders do
  @moduledoc """
  Stand-in for `PhoenixKitBilling.Providers`, so the tests run the same on a
  billing that lacks these functions: PayPal has no hosted checkout, and
  EveryPay takes SEK only (no test cart is in it). Every provider is switched
  on and configured until `disable/1` says otherwise.
  `use_fake/0` points `PhoenixKitEcommerce.OnlinePayment` at it, `use_old/0` at
  a module without the function (an older billing), `reset/0` at the real one.
  """

  @env_key :billing_providers_module
  @off_key :fake_providers_off

  def use_fake, do: Application.put_env(:phoenix_kit_ecommerce, @env_key, __MODULE__)

  @doc """
  `use_fake/0` until the test ends. The shop then offers a provider billing has
  no credentials for, and billing itself still refuses to start a payment, so
  nothing leaves the machine.
  """
  def use_fake_for_test do
    use_fake()
    ExUnit.Callbacks.on_exit({__MODULE__, :reset}, &reset/0)
  end

  def use_old,
    do:
      Application.put_env(
        :phoenix_kit_ecommerce,
        @env_key,
        PhoenixKitEcommerce.Test.OldProviders
      )

  def reset do
    Application.delete_env(:phoenix_kit_ecommerce, @env_key)
    Application.delete_env(:phoenix_kit_ecommerce, @off_key)
  end

  @doc "Switches `provider` off, as an admin does in billing's settings."
  def disable(provider),
    do: Application.put_env(:phoenix_kit_ecommerce, @off_key, [provider | off()])

  @doc "Switches `provider` back on."
  def enable(provider),
    do: Application.put_env(:phoenix_kit_ecommerce, @off_key, List.delete(off(), provider))

  defp off, do: Application.get_env(:phoenix_kit_ecommerce, @off_key, [])

  def all_providers, do: [:stripe, :paypal, :razorpay, :everypay]

  def provider_enabled?(provider) when is_atom(provider), do: to_string(provider) not in off()

  def hosted_checkout?(provider), do: to_string(provider) != "paypal"

  def supports_currency?(provider, currency),
    do: to_string(provider) != "everypay" or currency == "SEK"
end

defmodule PhoenixKitEcommerce.Test.OldProviders do
  @moduledoc "The providers module of a billing without `hosted_checkout?/1`."
end

defmodule PhoenixKitEcommerce.Test.ConfiguredProviders do
  @moduledoc """
  Writes the settings that make one of billing's own providers switched on and
  configured, for a test that asks the installed billing what it can take.
  Do not place an order under it: billing would call the provider.
  """

  alias PhoenixKit.Settings

  # {setting, value in the test, value afterwards}
  @settings %{
    stripe: [
      {"billing_stripe_enabled", "true", "false"},
      {"billing_stripe_secret_key", "sk_test_shop", ""}
    ],
    paypal: [
      {"billing_paypal_enabled", "true", "false"},
      {"billing_paypal_client_id", "test-client", ""},
      {"billing_paypal_client_secret", "test-secret", ""}
    ],
    everypay: [
      {"billing_everypay_enabled", "true", "false"},
      {"billing_everypay_api_username", "test-user", ""},
      {"billing_everypay_api_secret", "test-secret", ""},
      {"billing_everypay_account_name", "EUR3D1", ""}
    ]
  }

  def configure!(provider \\ :stripe) do
    settings = Map.fetch!(@settings, provider)
    for {key, value, _after} <- settings, do: {:ok, _} = Settings.update_setting(key, value)

    ExUnit.Callbacks.on_exit({__MODULE__, provider}, fn ->
      for {key, _value, value} <- settings, do: Settings.update_setting(key, value)
    end)
  end
end
