defmodule PhoenixKitEcommerce.Shipping.DestinationSuggestionTest do
  @moduledoc """
  The billing address, read as a place to deliver to: from the data a shopper
  typed into the checkout form and from a saved billing profile.
  """

  use ExUnit.Case, async: true

  alias PhoenixKitBilling.BillingProfile
  alias PhoenixKitEcommerce.Shipping.DestinationSuggestion

  defp from_line(line1, line2 \\ nil) do
    DestinationSuggestion.from_billing_data(%{
      "city" => "Tallinn",
      "address_line1" => line1,
      "address_line2" => line2
    })
  end

  describe "from_billing_data/1" do
    test "reads the city, the postcode and the address of the form" do
      assert %DestinationSuggestion{
               city: "Tallinn",
               postcode: "10145",
               street: "Paldiski mnt",
               house: "167",
               apartment: "6"
             } =
               DestinationSuggestion.from_billing_data(%{
                 "city" => "Tallinn",
                 "postal_code" => "10145",
                 "address_line1" => "Paldiski mnt 167-6",
                 "country" => "EE"
               })
    end

    test "trims every text" do
      assert %DestinationSuggestion{city: "Tallinn", postcode: "10145", street: "Pärnu mnt"} =
               DestinationSuggestion.from_billing_data(%{
                 "city" => "  Tallinn ",
                 "postal_code" => " 10145  ",
                 "address_line1" => "  Pärnu mnt  "
               })
    end

    test "blank texts are absent" do
      assert %DestinationSuggestion{city: nil, postcode: nil, street: "Pärnu mnt", house: nil} =
               DestinationSuggestion.from_billing_data(%{
                 "city" => "   ",
                 "postal_code" => "",
                 "address_line1" => "Pärnu mnt",
                 "address_line2" => " "
               })
    end

    test "a city alone is enough, an address line alone too" do
      assert %DestinationSuggestion{city: "Tallinn", street: nil} =
               DestinationSuggestion.from_billing_data(%{"city" => "Tallinn"})

      assert %DestinationSuggestion{city: nil, street: "Pärnu mnt"} =
               DestinationSuggestion.from_billing_data(%{"address_line1" => "Pärnu mnt"})
    end

    test "no city and no address line is no suggestion, whatever else is there" do
      assert DestinationSuggestion.from_billing_data(%{
               "city" => " ",
               "address_line1" => "",
               "address_line2" => "Flat 4",
               "postal_code" => "10145",
               "country" => "EE"
             }) == nil
    end

    test "nothing, or something that is not billing data, is no suggestion" do
      assert DestinationSuggestion.from_billing_data(nil) == nil
      assert DestinationSuggestion.from_billing_data(%{}) == nil
      assert DestinationSuggestion.from_billing_data("Tallinn") == nil
      assert DestinationSuggestion.from_billing_data(%{"city" => 5, "address_line1" => []}) == nil
    end

    test "the city is capped like the search box, the other texts like the form fields" do
      suggestion =
        DestinationSuggestion.from_billing_data(%{
          "city" => String.duplicate("c", 100),
          "postal_code" => String.duplicate("9", 300),
          "address_line1" => String.duplicate("s", 300),
          "address_line2" => String.duplicate("1", 300)
        })

      assert String.length(suggestion.city) == 64
      assert String.length(suggestion.postcode) == 255
      assert String.length(suggestion.street) == 255
      assert suggestion.house == nil
      assert suggestion.apartment == nil
    end

    test "leading blanks do not count against the cap" do
      city = String.duplicate("c", 64)

      assert %DestinationSuggestion{city: ^city} =
               DestinationSuggestion.from_billing_data(%{
                 "city" => String.duplicate(" ", 10) <> city <> "dd"
               })
    end

    test "a text that is not valid UTF-8 counts as absent, and raises nothing" do
      bad = "Tall" <> <<0xFF>>

      assert %DestinationSuggestion{city: nil, postcode: nil, street: "Pärnu mnt", house: nil} =
               DestinationSuggestion.from_billing_data(%{
                 "city" => bad,
                 "postal_code" => bad,
                 "address_line1" => "Pärnu mnt",
                 "address_line2" => bad
               })

      assert DestinationSuggestion.from_billing_data(%{"city" => bad, "address_line1" => bad}) ==
               nil

      assert DestinationSuggestion.from_profile(%BillingProfile{city: bad, address_line1: bad}) ==
               nil

      assert %DestinationSuggestion{city: "Tallinn", street: nil} =
               DestinationSuggestion.from_profile(%BillingProfile{
                 city: "Tallinn",
                 address_line1: <<0xFF, 0xFE>>
               })
    end

    test "a text is trimmed again after it is cut" do
      suggestion =
        DestinationSuggestion.from_billing_data(%{"city" => String.duplicate("c", 63) <> " d"})

      assert suggestion.city == String.duplicate("c", 63)
    end
  end

  describe "from_profile/1" do
    test "reads the saved billing profile" do
      assert %DestinationSuggestion{
               city: "Tartu",
               postcode: "50090",
               street: "Riia",
               house: "12",
               apartment: "3"
             } =
               DestinationSuggestion.from_profile(%BillingProfile{
                 address_line1: "Riia 12-3",
                 city: "Tartu",
                 postal_code: "50090",
                 country: "EE"
               })
    end

    test "a profile with no address is no suggestion" do
      assert DestinationSuggestion.from_profile(%BillingProfile{
               city: nil,
               address_line1: nil,
               postal_code: "50090"
             }) == nil

      assert DestinationSuggestion.from_profile(%BillingProfile{city: "", address_line1: " "}) ==
               nil
    end

    test "no profile is no suggestion" do
      assert DestinationSuggestion.from_profile(nil) == nil
    end

    test "the second address line is the apartment, as in the form" do
      assert %DestinationSuggestion{street: "Riia", house: "12", apartment: "Flat 3"} =
               DestinationSuggestion.from_profile(%BillingProfile{
                 address_line1: "Riia 12",
                 address_line2: "Flat 3",
                 city: "Tartu"
               })
    end
  end

  describe "the address line, split into street, house and apartment" do
    test "a trailing house number with an apartment" do
      assert %{street: "Paldiski mnt", house: "167", apartment: "6"} =
               from_line("Paldiski mnt 167-6")

      assert %{street: "Paldiski mnt", house: "167", apartment: "6"} =
               from_line("Paldiski mnt 167 - 6")
    end

    test "a trailing house number with a letter" do
      assert %{street: "Hauptstraße", house: "5a", apartment: nil} = from_line("Hauptstraße 5a")

      assert %{street: "Rue de Rivoli", house: "12", apartment: nil} =
               from_line("Rue de Rivoli 12")
    end

    test "a leading house number" do
      assert %{street: "Main St", house: "123", apartment: nil} = from_line("123 Main St")

      assert %{street: "Baker Street", house: "221B", apartment: nil} =
               from_line("221B Baker Street")
    end

    test "only a street name: the whole line is the street, never an invented house" do
      assert %{street: "Pärnu maantee", house: nil, apartment: nil} = from_line("Pärnu maantee")
    end

    test "a line that cannot be split stays whole" do
      assert %{street: "Brīvības iela 100 k-2 - 12", house: nil, apartment: nil} =
               from_line("Brīvības iela 100 k-2 - 12")

      assert %{street: "Aleja 3 Maja 12", house: nil} = from_line("Aleja 3 Maja 12")
    end

    test "a comma: the part before it is the address, the part after it an apartment" do
      assert %{street: "Tartu mnt", house: "12", apartment: "krt 4"} =
               from_line("Tartu mnt 12, krt 4")

      assert %{street: "Tartu mnt", house: "12", apartment: "4"} = from_line("Tartu mnt 12, 4")
    end

    test "a comma followed by something that is not an apartment leaves the line whole" do
      assert %{street: "Main St 5, Springfield", house: nil, apartment: nil} =
               from_line("Main St 5, Springfield")
    end

    test "the second line is the apartment only when the first one gave none" do
      assert %{street: "Paldiski mnt", house: "167", apartment: "6"} =
               from_line("Paldiski mnt 167-6", "Flat 2")

      assert %{street: "Paldiski mnt", house: "167", apartment: "Flat 2"} =
               from_line("Paldiski mnt 167", "Flat 2")

      assert %{street: "Pärnu maantee", house: nil, apartment: "krt 4"} =
               from_line("Pärnu maantee", "krt 4")

      assert %{apartment: "12"} = from_line("Pärnu maantee 5", "12")
    end

    test "the second line is no apartment unless it has the shape of one" do
      for line2 <- ["c/o John Smith, back door", "Building B, 3rd floor", "Floor 2", "1010"] do
        assert %{street: "Paldiski mnt", house: "167", apartment: nil} =
                 from_line("Paldiski mnt 167", line2)
      end
    end

    test "the second line that is the billing postcode is no apartment" do
      assert %{street: "Paldiski mnt", house: "167", apartment: nil} =
               DestinationSuggestion.from_billing_data(%{
                 "city" => "Tallinn",
                 "address_line1" => "Paldiski mnt 167",
                 "address_line2" => "145",
                 "postal_code" => "145"
               })

      assert %{street: "Pärnu 12", house: nil, apartment: nil} =
               DestinationSuggestion.from_billing_data(%{
                 "address_line1" => "Pärnu 12",
                 "address_line2" => "12",
                 "postal_code" => "12"
               })
    end

    test "a second line with no first one is no suggestion, and no apartment of a city alone" do
      assert DestinationSuggestion.from_billing_data(%{"address_line2" => "Floor 2"}) == nil

      assert %DestinationSuggestion{city: "Tallinn", apartment: nil} =
               DestinationSuggestion.from_billing_data(%{
                 "city" => "Tallinn",
                 "address_line2" => "Floor 2"
               })
    end
  end

  describe "lines that must not give a wrong house or apartment" do
    @whole [
      # a postcode first or last is no house
      "10111 Tallinn",
      "10115 Berlin",
      "75001 Paris",
      "Kuusiku küla Rapla vald 79401",
      # a postcode or a district after the comma is no apartment
      "Tartu mnt 12, 10145",
      "Hauptstraße 5, 10117",
      "Rävala pst 8, 10143",
      "Rue Victor Hugo 12, 75016",
      "Baker Street 12, NW1",
      "1 Infinite Loop, Cupertino 95014",
      "Invalidenstr. 5, 10115 Berlin",
      # digits in the street: not guessed at
      "12 5th Avenue",
      "5th Avenue 12",
      "Aleja 3 Maja 12",
      "Straße des 17. Juni 112",
      "Rue du 8 Mai 1945 3",
      "Calle 5 de Mayo, 12",
      "Brīvības iela 100 k-2 - 12",
      "Kalnciema iela 10 k-1",
      "Pärnu mnt 15 korter 4",
      # a house that is not a number and a letter
      "Pirita tee 20 A",
      "Mustamäe tee 4/2",
      "Via Roma 12/3",
      "Mannerheimintie 12 B 5",
      # a city or district with a number after the comma is no apartment
      "Main St 5, Dublin 2",
      "Vodičkova 12, Praha 1",
      "Rue Victor Hugo 12, Paris 16",
      "Main St 5, London 5",
      "Hauptstraße 5, 1010",
      "Hauptstraße 5, 1234",
      # something else after the comma
      "Flat 2, 14 High Street",
      "Unit 7, 22 Baker Street",
      "Calle Mayor 5, 2º B"
    ]

    for line <- @whole do
      test "#{line} stays whole, with no house" do
        line = unquote(line)
        assert %{street: ^line, house: nil, apartment: nil} = from_line(line)
      end
    end

    @split [
      {"Narva mnt 5", "Narva mnt", "5", nil},
      {"Tamme talu 5", "Tamme talu", "5", nil},
      {"Sõpruse pst 12-45", "Sõpruse pst", "12", "45"},
      {"Gedimino pr. 12", "Gedimino pr.", "12", nil},
      {"Žalgirio g. 120-45", "Žalgirio g.", "120", "45"},
      {"Lenkų g. 5A-12", "Lenkų g.", "5A", "12"},
      {"Laisvės al. 3, 44", "Laisvės al.", "3", "44"},
      {"Bahnhofstr. 12a", "Bahnhofstr.", "12a", nil},
      {"12 rue de Rivoli", "rue de Rivoli", "12", nil},
      {"10 Downing Street, Flat 2", "Downing Street", "10", "Flat 2"},
      {"Tartu mnt 12, apt. 4B", "Tartu mnt", "12", "apt. 4B"},
      {"Tartu mnt 12, #7", "Tartu mnt", "12", "#7"},
      {"Tartu mnt 12, 120", "Tartu mnt", "12", "120"},
      {"Main St 5, FLAT 2", "Main St", "5", "FLAT 2"}
    ]

    @apartment_words ~w(apt apartment appartement app appt appart apto flat unit suite krt korter kv dz but butas whg wohnung top lgh int bte ap lok mieszkanie bus)

    for word <- @apartment_words do
      test "#{word} and a number after the comma is an apartment" do
        assert %{street: "Main St", house: "5", apartment: apartment} =
                 from_line("Main St 5, #{unquote(word)} 12")

        assert apartment == "#{unquote(word)} 12"

        assert %{house: "5", apartment: apartment} = from_line("Main St 5, #{unquote(word)}. 12")
        assert apartment == "#{unquote(word)}. 12"
      end
    end

    test "a word may be followed by up to four digits, a bare number by three at most" do
      assert %{street: "Main St", house: "5", apartment: "Suite 1200"} =
               from_line("Main St 5, Suite 1200")

      assert %{street: "Main St", house: "5", apartment: "Apt 1204"} =
               from_line("Main St 5, Apt 1204")

      assert %{street: "Kungsgatan", house: "3", apartment: "lgh 1201"} =
               from_line("Kungsgatan 3, lgh 1201")

      assert %{street: "Main St 5, 1234", house: nil} = from_line("Main St 5, 1234")
      assert %{street: "Main St 5, Apt 10115", house: nil} = from_line("Main St 5, Apt 10115")
      assert %{street: "Baker Street 12, M4", house: nil} = from_line("Baker Street 12, M4")
    end

    test "the postcode wins over a word and a number" do
      assert %{street: "Main St 5, Apt 1010", house: nil, apartment: nil} =
               DestinationSuggestion.from_billing_data(%{
                 "address_line1" => "Main St 5, Apt 1010",
                 "postal_code" => "1010"
               })

      assert %{house: "5", apartment: nil} =
               DestinationSuggestion.from_billing_data(%{
                 "address_line1" => "Main St 5",
                 "address_line2" => "Suite 1200",
                 "postal_code" => "1200"
               })

      assert %{house: "5", apartment: "Suite 1200"} =
               DestinationSuggestion.from_billing_data(%{
                 "address_line1" => "Main St 5",
                 "address_line2" => "Suite 1200",
                 "postal_code" => "10115"
               })
    end

    test "a number of four digits, or a word that is no apartment word, is no apartment" do
      for tail <- ["1234", "Dublin 2", "Cupertino 95014", "NW1", "Road 12", "Floor 2"] do
        line = "Main St 5, #{tail}"
        assert %{street: ^line, house: nil, apartment: nil} = from_line(line)
      end
    end

    for {line, street, house, apartment} <- @split do
      test "#{line} is split" do
        assert %{street: unquote(street), house: unquote(house), apartment: unquote(apartment)} =
                 from_line(unquote(line))
      end
    end
  end

  describe "same_city?/2" do
    test "ignores case, surrounding blanks and diacritics" do
      for {a, b} <- [
            {"Tallinn", "tallinn"},
            {" Tallinn ", "Tallinn"},
            {"Riga", "Rīga"},
            {"Parnu", "Pärnu"},
            {"Siauliai", "Šiauliai"},
            {"Köln", "Koln"}
          ] do
        assert DestinationSuggestion.same_city?(a, b), "#{a} and #{b} are one city"
        assert DestinationSuggestion.same_city?(b, a)
      end
    end

    test "other names are other cities" do
      refute DestinationSuggestion.same_city?("Tartu", "Tallinn")
      refute DestinationSuggestion.same_city?("Tartu", "Tartu mnt")
      refute DestinationSuggestion.same_city?("Pärnu", "Pärnu-Jaagupi")
    end

    test "a name with nothing in it, or of nothing but symbols, equals no other" do
      refute DestinationSuggestion.same_city?("", "")
      refute DestinationSuggestion.same_city?("   ", " ")
      refute DestinationSuggestion.same_city?("!!!", "???")
      refute DestinationSuggestion.same_city?("!!!", "!!!")
      refute DestinationSuggestion.same_city?("---", "Tallinn")
      refute DestinationSuggestion.same_city?(nil, "Tallinn")
    end

    test "a name that is not valid text equals nothing, and raises nothing" do
      refute DestinationSuggestion.same_city?(<<0xFF, 0xFE>>, "Tallinn")
      refute DestinationSuggestion.same_city?("Tallinn", <<0xFF, 0xFE>>)
      refute DestinationSuggestion.same_city?(<<0xFF, 0xFE>>, <<0xFF, 0xFE>>)
      refute DestinationSuggestion.same_city?("Rīga" <> <<0xFF>>, "Riga")
    end

    test "a name no transliteration reaches still equals itself" do
      assert DestinationSuggestion.same_city?("北京", "北京")
      refute DestinationSuggestion.same_city?("北京", "上海")
    end
  end

  describe "names_city?/2" do
    test "a city followed by more words names it" do
      assert DestinationSuggestion.names_city?("Pärnu linn", "Pärnu")
      assert DestinationSuggestion.names_city?("Pärnu linn", "parnu")
      assert DestinationSuggestion.names_city?("Narva-Jõesuu linn", "Narva-Jõesuu")
      assert DestinationSuggestion.names_city?("Нарва місто", "Нарва")
    end

    test "a separator standing alone between words is no word of the name" do
      for name <- [
            "Narva - Jõesuu",
            "Narva – Jõesuu",
            "Narva — Jõesuu",
            "Narva / Jõesuu",
            "Narva | Jõesuu",
            "Нарва - Йыесуу"
          ] do
        city = if name =~ "Нарва", do: "Нарва", else: "Narva"
        refute DestinationSuggestion.names_city?(name, city), "#{name} named #{city}"
      end
    end

    test "punctuation attached to a word, and words after the city, still name it" do
      for {name, city} <- [
            {"Tallinn, Harju maakond", "Tallinn"},
            {"Rīga (centrs)", "Rīga"},
            {"Tartu linn", "Tartu"},
            {"Kohtla-Järve 2", "Kohtla-Järve"},
            {"Vilnius 1.", "Vilnius"}
          ] do
        assert DestinationSuggestion.names_city?(name, city), "#{name} did not name #{city}"
      end
    end

    test "a separator standing alone after more words names no city either" do
      refute DestinationSuggestion.names_city?("Narva linn /", "Narva")
      refute DestinationSuggestion.names_city?("Narva - linn", "Narva")
    end
  end

  describe "a number that is the billing postcode is no house or apartment" do
    @postcoded [
      {"8001 Zürich", "8001"},
      {"1050 Brussels", "1050"},
      {"1012 AB Amsterdam", "1012 AB"},
      {"Bahnhofstrasse 10, 8001", "8001"},
      {"Rue de la Loi 16, 1000", "1000"},
      {"Strandgade 5, 1401", "1401"},
      {"Brīvības iela 5, 1010", "LV-1010"}
    ]

    for {line, postcode} <- @postcoded do
      test "#{line} with postcode #{postcode} stays whole, from the form" do
        line = unquote(line)

        assert %{street: ^line, house: nil, apartment: nil} =
                 DestinationSuggestion.from_billing_data(%{
                   "city" => "Zürich",
                   "address_line1" => line,
                   "postal_code" => unquote(postcode)
                 })
      end

      test "#{line} with postcode #{postcode} stays whole, from a saved profile" do
        line = unquote(line)

        assert %{street: ^line, house: nil, apartment: nil} =
                 DestinationSuggestion.from_profile(%BillingProfile{
                   city: "Zürich",
                   address_line1: line,
                   postal_code: unquote(postcode)
                 })
      end
    end

    test "a house that is not the postcode is kept, and so is the same line without a postcode" do
      assert %{street: "Bahnhofstrasse", house: "10", apartment: nil} =
               DestinationSuggestion.from_billing_data(%{
                 "city" => "Zürich",
                 "address_line1" => "Bahnhofstrasse 10",
                 "postal_code" => "8001"
               })

      assert %{street: "Bahnhofstrasse", house: "8001", apartment: nil} =
               DestinationSuggestion.from_billing_data(%{
                 "city" => "Zürich",
                 "address_line1" => "Bahnhofstrasse 8001"
               })
    end
  end
end
