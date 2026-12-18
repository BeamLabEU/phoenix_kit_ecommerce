defmodule PhoenixKitEcommerce.Shipping.DestinationSuggestion do
  @moduledoc """
  The billing address, read as a place to deliver to.

  The checkout hands it to the destination picker so the shopper does not
  type the same city and street twice. It is only a suggestion: the picker
  shows it in its fields, the shopper changes whatever is wrong, and only a uniquely matched city can be stored automatically.

  Built from either source of the billing address: the form data of a guest
  or of "new details" (`from_billing_data/1`, string keys) and a saved
  `PhoenixKitBilling.BillingProfile` (`from_profile/1`). Both give `nil` when
  there is no city and no address line. Texts are trimmed, blank ones are
  absent, and they are capped like the picker's own inputs.

  The address line is split into street, house and apartment on a best-effort
  basis, and the shopper sees the result in the form:

    * a house number is taken only at the very end of the line
      (`"Paldiski mnt 167-6"`, `"Hauptstraße 5a"`) or at its very start
      (`"123 Main St"`), and only when the rest has no digit of its own. It is
      up to four digits and a letter: a longer run is a postcode
      (`"10115 Berlin"` stays whole). A dash after it gives the apartment;
    * after a comma, what follows is the apartment only when it is a bare
      number of up to three digits (`"Laisvės al. 3, 44"`) or one of the
      apartment words (`apt`, `flat`, `unit`, `suite`, `krt`, `korter`, `kv`,
      `wohnung`... see `@apartment_words`) and a number of up to four digits
      (`"Tartu mnt 12, krt 4"`, `"Main St 5, Suite 1200"`). A city or district with a number
      (`"Dublin 2"`, `"Praha 1"`), a postcode (`"1010"`) or anything else
      there leaves the whole line as the street;
    * the second address line is the apartment only when the first one gave
      none and it has the same shape as what may follow a comma (a bare number
      or an apartment word and a number, and not the billing postcode);
      free text such as `"c/o John Smith"` is left out;
    * a line that does not fit stays whole as the street, with no house. A
      house or apartment whose digits are those of the billing postcode
      (`"8001 Zürich"` with the postcode `8001`) is the postcode, so the line
      stays whole too.

  The city of the order the shopper named themselves (the "Deliver to" field,
  or a city they picked for a method: `PhoenixKitEcommerce.cart_shipping_city/1`)
  takes the place of the billing city: `with_city/2`. The street, house and
  postcode of the billing address are still offered when it is the same city,
  and dropped when it is another one. `city_source` says where the city came
  from (`:billing` or `:shopper`): only a billing city is announced as such.

  It stays a guess. Any line that is a word and then a number (`"PO Box 123"`,
  `"Postfach 1234"`, `"Route 66"`, `"Suite 200"`) gives that number as the
  house, a range (`"Hauptstraße 5-7"`) reads as house and apartment, and `"12
  bis rue de la Paix"` keeps "bis" in the street. The shopper sees and edits
  the result before anything is saved.
  """

  alias PhoenixKit.Utils.Slug
  alias PhoenixKitBilling.BillingProfile

  # The caps of the picker: its search box (`@query_length`) and its form
  # fields (`@field_length`).
  @city_length 64
  @field_length 255

  # A house or apartment number: up to four digits and at most one letter. A
  # longer run of digits is a postcode, not a house.
  @number "\\d{1,4}[[:alpha:]]?"
  # The house number, then optionally the apartment after a dash.
  @trailing ~r/^(?<street>[^\d]*[^\d\s])\s+(?<house>#{@number})(?:\s*-\s*(?<apartment>#{@number}))?$/u
  @leading ~r/^(?<house>#{@number})\s+(?<street>[^\d]*[^\d\s])$/u
  # What may follow the comma of "Tartu mnt 12, krt 4" (and what the second
  # address line may hold): a bare number of up to three digits, or an apartment
  # word and a number of up to four digits ("Suite 1200"). A city or district
  # with a number ("Dublin 2", "Praha 1"), a postcode or "NW1" is not one. "m"
  # (Polish "m. 3") is left out on purpose: "M4" is a Manchester postcode
  # district.
  @apartment_words ~w(apt apartment appartement app appt appart apto flat unit suite krt korter kv dz but butas whg wohnung top lgh int bte ap lok mieszkanie bus)
  @apartment_shape ~r/^(?:(?:#{Enum.join(@apartment_words, "|")})\.?\s*#?\d{1,4}[[:alpha:]]?|#?\d{1,3}[[:alpha:]]?)$/iu

  defstruct [:city, :postcode, :street, :house, :apartment, city_source: :billing]

  @type t :: %__MODULE__{
          city: String.t() | nil,
          city_source: :billing | :shopper,
          postcode: String.t() | nil,
          street: String.t() | nil,
          house: String.t() | nil,
          apartment: String.t() | nil
        }

  @doc """
  The suggestion of the checkout's billing form data (string keys), or `nil`.
  """
  @spec from_billing_data(term()) :: t() | nil
  def from_billing_data(%{} = data) do
    build(
      Map.get(data, "city"),
      Map.get(data, "postal_code"),
      Map.get(data, "address_line1"),
      Map.get(data, "address_line2")
    )
  end

  def from_billing_data(_other), do: nil

  @doc """
  The suggestion of a saved billing profile, or `nil`.
  """
  @spec from_profile(term()) :: t() | nil
  def from_profile(%BillingProfile{} = profile) do
    build(profile.city, profile.postal_code, profile.address_line1, profile.address_line2)
  end

  def from_profile(_other), do: nil

  @doc """
  The suggestion with the city the shopper named (`nil`: the suggestion as it
  is). The billing address stays beside it when the billing city is the same
  city; otherwise the suggestion is that city alone.
  """
  @spec with_city(t() | nil, String.t() | nil) :: t() | nil
  def with_city(suggestion, nil), do: suggestion

  def with_city(%__MODULE__{city: billing_city} = suggestion, city) when is_binary(city) do
    if same_city?(billing_city, city),
      do: %{suggestion | city: city, city_source: :shopper},
      else: %__MODULE__{city: city, city_source: :shopper}
  end

  def with_city(nil, city) when is_binary(city),
    do: %__MODULE__{city: city, city_source: :shopper}

  @doc """
  Whether two names are one city: equal without regard to case, surrounding
  blanks and diacritics (`"Riga"` and `"Rīga"`). A name with nothing in it, of
  symbols only, or that is not valid text equals no other; a name the
  transliteration cannot read (another script) is compared as it is.
  """
  @spec same_city?(term(), term()) :: boolean()
  def same_city?(first, second) when is_binary(first) and is_binary(second) do
    if String.valid?(first) and String.valid?(second),
      do: same_trimmed_city?(String.trim(first), String.trim(second)),
      else: false
  end

  def same_city?(_first, _second), do: false

  @doc """
  Whether `name` (a city a provider found) is the city the shopper named as
  `city`: the same city (`same_city?/2`), or the words of `city` followed by
  more words. Words are separated by whitespace, so a hyphenated name is one
  word, and each is compared on its transliterated slug ("Parnu" names
  "Pärnu linn"). Never the other way round and never part of a word: "Pärnu
  linn" does not name "Pärnu", "Narva-Jõesuu" does not name "Narva", and
  "Tallinna linn" does not name "Tallinn". A name with a word that has no
  letter or digit (a dash or slash standing alone, as in "Narva - Jõesuu")
  names only the same city.
  """
  @spec names_city?(term(), term()) :: boolean()
  def names_city?(name, city) when is_binary(name) and is_binary(city) do
    same_city?(name, city) or
      (String.valid?(name) and String.valid?(city) and leading_words?(words(name), words(city)))
  end

  def names_city?(_name, _city), do: false

  defp words(text), do: text |> String.split(~r/\s+/u, trim: true) |> Enum.map(&slug/1)

  defp leading_words?(name_words, city_words) do
    city_words != [] and Enum.all?(city_words, &(&1 != "")) and
      Enum.all?(name_words, &(&1 != "")) and
      length(city_words) < length(name_words) and
      Enum.take(name_words, length(city_words)) == city_words
  end

  defp same_trimmed_city?(first, second) do
    cond do
      first == "" or second == "" -> false
      String.downcase(first) == String.downcase(second) -> Regex.match?(~r/[\p{L}\p{N}]/u, first)
      true -> same_slug?(slug(first), slug(second))
    end
  end

  defp slug(name), do: Slug.slugify(name, transliterate: true)

  defp same_slug?("", _second), do: false
  defp same_slug?(first, second), do: first == second

  defp build(city, postcode, line1, line2) do
    city = clean(city, @city_length)
    line1 = clean(line1, @field_length)
    postcode = clean(postcode, @field_length)

    if is_nil(city) and is_nil(line1) do
      nil
    else
      {street, house, apartment} = split(line1, clean(line2, @field_length), postcode)

      %__MODULE__{
        city: city,
        postcode: postcode,
        street: street,
        house: house,
        apartment: apartment
      }
    end
  end

  # A trimmed, capped text; blank, or anything but a string, is absent. Trimmed
  # before the cap too, so leading blanks do not eat into it.
  defp clean(value, length) when is_binary(value) do
    with true <- String.valid?(value),
         text when text != "" <-
           value |> String.trim() |> String.slice(0, length) |> String.trim() do
      text
    else
      _blank_or_invalid -> nil
    end
  end

  defp clean(_value, _length), do: nil

  defp split(nil, _line2, _postcode), do: {nil, nil, nil}

  defp split(line, line2, postcode) do
    {street, house, apartment} = split_line(line)
    line2 = if apartment_shape?(line2) and not postcode?(line2, postcode), do: line2

    if postcode?(house, postcode) or postcode?(apartment, postcode),
      do: {line, nil, line2},
      else: {street, house, apartment || line2}
  end

  defp apartment_shape?(text) when is_binary(text), do: Regex.match?(@apartment_shape, text)
  defp apartment_shape?(_text), do: false

  # A number that is the billing postcode (by its digits: "LV-1010" is 1010,
  # "1012 AB" is 1012) is the postcode, not a house or an apartment.
  defp postcode?(number, postcode) when is_binary(number) and is_binary(postcode) do
    case {digits(number), digits(postcode)} do
      {"", _postcode_digits} -> false
      {same, same} -> true
      _other -> false
    end
  end

  defp postcode?(_number, _postcode), do: false

  defp digits(text), do: String.replace(text, ~r/\D/u, "")

  defp split_line(line) do
    case String.split(line, ",", parts: 2) do
      [head, tail] -> split_before_comma(line, String.trim(head), String.trim(tail))
      [_whole] -> split_house(line)
    end
  end

  # "Tartu mnt 12, krt 4": the address, then the apartment. Anything else
  # after a comma (a city, a floor, a second street) is not guessed at.
  defp split_before_comma(line, head, tail) do
    with {street, house, nil} when is_binary(house) <- split_house(head),
         true <- apartment_shape?(tail) do
      {street, house, tail}
    else
      _no_split -> {line, nil, nil}
    end
  end

  defp split_house(text) do
    case Regex.named_captures(@trailing, text) || Regex.named_captures(@leading, text) do
      %{"street" => street, "house" => house} = captures ->
        {street, house, blank_to_nil(Map.get(captures, "apartment"))}

      nil ->
        {text, nil, nil}
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
