defmodule PhoenixKitEcommerce.Web.FormatDistanceTest do
  use ExUnit.Case, async: true

  alias PhoenixKitEcommerce.Web.Helpers

  test "under a kilometre is said in words, not rounded to zero" do
    assert Helpers.format_distance(0) == "less than 1 km"
    assert Helpers.format_distance(999) == "less than 1 km"
  end

  test "from a kilometre it is a rounded, approximate number" do
    assert Helpers.format_distance(1_000) == "~1 km"
    assert Helpers.format_distance(1_499) == "~1 km"
    assert Helpers.format_distance(1_500) == "~2 km"
    assert Helpers.format_distance(6_700) == "~7 km"
    assert Helpers.format_distance(214_300) == "~214 km"
  end

  # An adapter's mistake must not take the page down.
  test "no distance, and one that is none, say nothing" do
    for value <- [nil, -1, "700", :far] do
      assert Helpers.format_distance(value) == nil
    end

    assert Helpers.format_distance(1_600.4) == "~2 km"
  end

  # Half the way round the globe: nothing on it is farther in a straight line.
  test "a number no distance on Earth can be says nothing, however large" do
    assert Helpers.format_distance(20_100_000) == "~20100 km"

    for value <- [20_100_001, 1.0e300, Integer.pow(10, 400)] do
      assert Helpers.format_distance(value) == nil
    end
  end

  test "is translated" do
    for locale <- ~w(de et fr ru uk) do
      Gettext.with_locale(PhoenixKitEcommerce.Gettext, locale, fn ->
        refute Helpers.format_distance(400) == "less than 1 km"
        refute Helpers.format_distance(6_700) == "~7 km"
        assert Helpers.format_distance(6_700) =~ "7"
      end)
    end
  end
end
