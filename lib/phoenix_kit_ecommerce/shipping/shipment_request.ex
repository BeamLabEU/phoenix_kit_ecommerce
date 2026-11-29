defmodule PhoenixKitEcommerce.Shipping.ShipmentRequest do
  @moduledoc """
  A request to register one shipment with the carrier
  (`c:PhoenixKitEcommerce.Shipping.Provider.create_shipment/2`).

    * `order_uuid` / `reference` - the order and its number
    * `service` - the service key of the order
    * `country` - ISO 3166-1 alpha-2 code of the destination country, or `nil`
    * `destination` - where the parcels go
    * `parcels` - what is sent
    * `recipient` - `%{name, company, email, phone, raw_phone}` from the
      order's frozen `billing_snapshot` (as the admin may have corrected it):
      `name` is the person, `company` the company of a company buyer (else
      `nil`); `phone` is in E.164 (`e164_phone/2`) or `nil`, `raw_phone` is
      the number as it was typed, for an adapter that normalises it its own
      way
    * `idempotency_key` - unique to this attempt of this shipment, and the
      same for the same attempt: a UUID string (36 characters, version 5
      layout) derived from the shipment and the moment the attempt claimed
      it. Send it where the carrier's API takes one, so a request the network
      repeated is not registered twice. A retry of a failed shipment is a
      new attempt with a new key
    * `payer` - `:shop`, or `:recipient` when the order is paid to the
      carrier on delivery (`metadata["shipping_pay_on_delivery"]`)
    * `description` - the goods, from the order lines, at most 100 characters
    * `declared_value` / `currency` - the total of the order's goods lines, in
      the order's currency
    * `cod_amount` / `cod_currency` - cash on delivery; always `nil` for now

  There is no sender: the adapter fills it from its own settings and returns
  what it used in `ShipmentResult.extra`.
  """

  alias PhoenixKit.Utils.CountryData
  alias PhoenixKitEcommerce.Shipping.{Codec, Destination, Parcel}

  @payers [:shop, :recipient]
  @description_max 100
  # Countries whose leading 0 is part of the number, not a trunk prefix, and
  # their calling codes: Italy, San Marino and the Vatican (which shares
  # Italy's +39), Côte d'Ivoire, Congo, Gabon and Benin.
  @keeps_leading_zero ~w(IT SM VA CI CG GA BJ)
  @zero_keeping_codes ["39", "378", "225", "242", "241", "229"]

  # `{trunk prefixes, lengths of the national number}` by country; the length
  # decides when the trunk digit can also begin a number. Anything else
  # drops one leading 0: the trunk prefix of most numbering plans, and a
  # habit in the countries that have none (no number there begins with 0).
  @default_trunk {["0"], nil}
  @no_trunk {[], nil}
  @trunk_prefixes Map.merge(
                    Map.new(@keeps_leading_zero, &{&1, @no_trunk}),
                    %{
                      "LT" => {["8", "0"], [8]},
                      "RU" => {["8"], [10]},
                      "KZ" => {["8"], [10]},
                      "BY" => {["80"], [9]},
                      "UA" => {["80", "0"], [9]},
                      "HU" => {["06"], nil},
                      "US" => {["1"], [10]},
                      "CA" => {["1"], [10]}
                    }
                  )

  defstruct order_uuid: nil,
            reference: nil,
            service: nil,
            country: nil,
            destination: %Destination{},
            parcels: [],
            recipient: %{name: nil, company: nil, email: nil, phone: nil, raw_phone: nil},
            idempotency_key: nil,
            payer: :shop,
            description: nil,
            declared_value: Decimal.new(0),
            currency: nil,
            cod_amount: nil,
            cod_currency: nil

  @type recipient :: %{
          name: String.t() | nil,
          company: String.t() | nil,
          email: String.t() | nil,
          phone: String.t() | nil,
          raw_phone: String.t() | nil
        }

  @type t :: %__MODULE__{
          order_uuid: String.t() | nil,
          reference: String.t() | nil,
          service: String.t() | nil,
          country: String.t() | nil,
          destination: Destination.t(),
          parcels: [Parcel.t()],
          recipient: recipient(),
          idempotency_key: String.t() | nil,
          payer: :shop | :recipient,
          description: String.t() | nil,
          declared_value: Decimal.t(),
          currency: String.t() | nil,
          cod_amount: Decimal.t() | nil,
          cod_currency: String.t() | nil
        }

  @doc "Serialises the request into a JSON-safe map."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = request), do: Codec.encode(request)

  @doc "Builds a request from a map with string or atom keys; garbage becomes `nil`."
  @spec from_map(term()) :: t() | nil
  def from_map(%__MODULE__{} = request), do: request

  def from_map(map) when is_map(map) do
    %__MODULE__{
      order_uuid: map |> Codec.get(:order_uuid) |> Codec.string(),
      reference: map |> Codec.get(:reference) |> Codec.string(),
      service: map |> Codec.get(:service) |> Codec.string(),
      country: map |> Codec.get(:country) |> Codec.country(),
      destination:
        map |> Codec.get(:destination) |> Codec.struct_from(Destination) || %Destination{},
      parcels: map |> Codec.get(:parcels) |> Codec.list(&Codec.struct_from(&1, Parcel)),
      recipient: map |> Codec.get(:recipient) |> recipient(),
      idempotency_key: map |> Codec.get(:idempotency_key) |> Codec.string(),
      payer: map |> Codec.get(:payer) |> Codec.atom(@payers) || :shop,
      description: map |> Codec.get(:description) |> Codec.string() |> description(),
      declared_value: map |> Codec.get(:declared_value) |> Codec.decimal() || Decimal.new(0),
      currency: map |> Codec.get(:currency) |> Codec.string(),
      cod_amount: map |> Codec.get(:cod_amount) |> Codec.decimal(),
      cod_currency: map |> Codec.get(:cod_currency) |> Codec.string()
    }
  end

  def from_map(_other), do: nil

  @doc """
  The recipient part of a request from a map with string or atom keys
  (`name`, `company`, `email`, `phone`, `raw_phone`). Blank values become
  `nil`; the
  phones are kept as given (see `e164_phone/2`).
  """
  @spec recipient(term()) :: recipient()
  def recipient(map) when is_map(map) do
    %{
      name: map |> Codec.get(:name) |> present(),
      company: map |> Codec.get(:company) |> present(),
      email: map |> Codec.get(:email) |> present(),
      phone: map |> Codec.get(:phone) |> present(),
      raw_phone: map |> Codec.get(:raw_phone) |> present()
    }
  end

  def recipient(_other), do: %{name: nil, company: nil, email: nil, phone: nil, raw_phone: nil}

  @doc "Cuts a description to #{@description_max} characters; blank becomes `nil`."
  @spec description(term()) :: String.t() | nil
  def description(text) when is_binary(text) do
    case text |> String.trim() |> String.slice(0, @description_max) do
      "" -> nil
      cut -> cut
    end
  end

  def description(_other), do: nil

  @doc """
  A phone number in E.164 (`+` and 8 to 15 digits), or `nil`.

  Spaces, dashes, dots and brackets are dropped. A number that starts with
  `+` or `00` already has its country code. Any other number takes the
  calling code of `country` (ISO 3166-1 alpha-2) in place of the country's
  national trunk prefix:

    * `0` in most countries (`"040 123 4567"` for `"FI"` is
      `"+358401234567"`). Where there is no trunk prefix (Estonia, Latvia,
      Poland, Czechia, Portugal...) a 0 typed before the number is dropped
      the same way: no number there begins with 0. Italy, San Marino, the
      Vatican, Côte d'Ivoire, Congo, Gabon and Benin keep their leading `0`,
      which is part of their numbers;
    * `8` or `0` in Lithuania, `8` in Russia and Kazakhstan, `80` in Belarus,
      `0` or `80` in Ukraine, `1` in the US and Canada: these are dropped only
      when what is left has the length of the country's numbers, since the
      same digit can begin a number (St Petersburg is `812`), and a number
      that fits neither form is `nil` rather than a guess;
    * `06` in Hungary.

  An `(0)` written next to a country code is the trunk prefix and is dropped,
  except in those seven countries, where it is the number's own `0`. A trunk
  typed right after the country code follows the same national rule:
  `"+49 0151 ..."` drops its `0`, `"+370 8 612 34567"` its `8`. A number that
  still begins with 0 afterwards (outside those seven) is `nil`, nationally
  or after the code: Hungary's `030 ...` is not its `06` trunk, and neither
  is `"+7 0 495 ..."` Russia's `8`. `nil` also when there is
  no number, the number has other characters, or it has no country code and
  `country` gives none.
  """
  @spec e164_phone(term(), term()) :: String.t() | nil
  # `~` marks an `(0)` below, so a typed one makes the number unusable.
  def e164_phone(phone, country) when is_binary(phone) do
    if String.contains?(phone, "~"), do: nil, else: normalised(phone, Codec.country(country))
  end

  def e164_phone(_phone, _country), do: nil

  defp normalised(phone, country) do
    compact =
      phone
      |> String.replace(~r/\(\s*0\s*\)/u, "~")
      |> String.replace(~r/[\s\-\.\(\)\/]/u, "")

    digits =
      case compact do
        "+" <> rest -> international(rest)
        "00" <> rest -> international(rest)
        local -> national(local, country)
      end

    if is_binary(digits) and Regex.match?(~r/\A[1-9]\d{7,14}\z/, digits), do: "+" <> digits
  end

  # `~` marks an `(0)`. After the country code, a trunk typed out of habit
  # follows the national rule of the code's countries (one rule when they
  # share it, e.g. Russia and Kazakhstan on +7): "+49 0151 ..." drops its 0,
  # "+370 8 612 34567" its 8. A 0 the rule leaves is no number there (outside
  # `@zero_keeping_codes`): `nil`. A code this data does not know is left as
  # typed.
  defp international(digits) do
    case code_of(digits) do
      nil ->
        String.replace(digits, "~", "")

      {code, countries} ->
        rest = String.replace_prefix(digits, code, "")

        if code in @zero_keeping_codes,
          do: code <> String.replace(rest, "~", "0"),
          else: after_code(code, String.replace(rest, "~", ""), countries)
    end
  end

  defp after_code(code, rest, countries) do
    number =
      case countries |> Enum.map(&Map.get(@trunk_prefixes, &1, @default_trunk)) |> Enum.uniq() do
        [{prefixes, lengths}] -> without_trunk(rest, prefixes, lengths)
        _rules_differ -> rest
      end

    with number when is_binary(number) <- number,
         :ok <- significant(number, nil),
         do: code <> number
  end

  # The longest calling code `digits` begins with, and its countries.
  defp code_of(digits) do
    found =
      for %{country_code: code, alpha2: country} <- CountryData.list_countries(),
          is_binary(code) and code != "" and String.starts_with?(digits, code),
          do: {code, country}

    case found do
      [] ->
        nil

      found ->
        code = found |> Enum.map(&elem(&1, 0)) |> Enum.max_by(&String.length/1)
        {code, for({^code, country} <- found, do: country)}
    end
  end

  defp national(local, country) do
    {prefixes, lengths} = Map.get(@trunk_prefixes, country, @default_trunk)
    local = String.replace(local, "~", if(country in @keeps_leading_zero, do: "0", else: ""))

    with code when is_binary(code) <- calling_code(country),
         number when is_binary(number) <- without_trunk(local, prefixes, lengths),
         :ok <- significant(number, country),
         do: code <> number
  end

  # Only the countries in `@keeps_leading_zero` have numbers that begin with 0.
  defp significant("0" <> _rest, country) when country not in @keeps_leading_zero, do: :unsure
  defp significant(_number, _country), do: :ok

  defp without_trunk(local, prefixes, nil) do
    case Enum.find(prefixes, &String.starts_with?(local, &1)) do
      nil -> local
      prefix -> String.replace_prefix(local, prefix, "")
    end
  end

  defp without_trunk(local, prefixes, lengths) do
    if String.length(local) in lengths,
      do: local,
      else: Enum.find_value(prefixes, &trunk_dropped(local, &1, lengths))
  end

  defp trunk_dropped(local, prefix, lengths) do
    rest = String.replace_prefix(local, prefix, "")
    if String.starts_with?(local, prefix) and String.length(rest) in lengths, do: rest
  end

  defp calling_code(country) do
    case country |> Codec.country() |> CountryData.get_country() do
      %{country_code: code} when is_binary(code) and code != "" -> code
      _ -> nil
    end
  end

  defp present(value) do
    case Codec.string(value) do
      nil -> nil
      text -> if String.trim(text) == "", do: nil, else: String.trim(text)
    end
  end
end
