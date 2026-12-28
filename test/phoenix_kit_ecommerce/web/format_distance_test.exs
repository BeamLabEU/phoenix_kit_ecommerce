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

  test "is translated" do
    for locale <- ~w(de et fr ru uk) do
      Gettext.with_locale(PhoenixKitEcommerce.Gettext, locale, fn ->
        refute Helpers.format_distance(400) == "less than 1 km"
        assert Helpers.format_distance(6_700) =~ "7"
      end)
    end
  end
end
