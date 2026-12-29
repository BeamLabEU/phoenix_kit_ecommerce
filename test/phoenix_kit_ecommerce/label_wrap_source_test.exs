defmodule PhoenixKitEcommerce.LabelWrapSourceTest do
  @moduledoc """
  daisyUI's `.label` is `white-space: nowrap`: a long explanation inside one
  stays on a single line, runs out of its card and widens the page. Each row
  names a text that lives in a label; several of them show only deep in the
  import wizard or in a particular state of the shop, so this reads the
  templates rather than rendering them.
  """
  use ExUnit.Case, async: true

  @lib Path.expand("../../lib/phoenix_kit_ecommerce", __DIR__)

  # {file, text inside the label, labels holding it, what else the markup needs}
  @labels [
    {"web/settings.ex", ~s("Enable shop translations"), 1, ["min-w-0", "flex-col"]},
    {"web/import_configs.ex", ~s("Skip Filter"), 1, ["min-w-0"]},
    {"web/import_configs.ex", "Comma-separated. Product must match at least one keyword.", 1, []},
    {"web/import_configs.ex", "Comma-separated. Products matching these are excluded.", 1, []},
    {"web/import_configs.ex", "Comma-separated phrases. Exact phrase match causes", 1, []},
    {"web/import_configs.ex", "Used when no category rule matches", 1, []},
    {"web/import_configs.ex", ~s("Download Images"), 1, ["min-w-0"]},
    {"web/options_settings.ex", "Lowercase with underscores, auto-generated from label", 1, []},
    {"web/options_settings.ex", "Enable to add price modifiers for each option", 1, []},
    {"web/options_settings.ex", "Price Modifiers (Default Values)", 1, []},
    {"web/options_settings.ex", "Allow Override Per-Product", 1, ["min-w-0"]},
    {"web/imports.ex", "Text fields will be imported to this language", 1, []},
    {"web/imports.ex", "Download images to Storage", 1, ["min-w-0", "flex-col"]},
    {"web/imports.ex", ~s("Remove auto-created categories), 1, ["min-w-0", "flex-col"]},
    {"web/imports.ex", "Skip empty categories (remove categories with no", 1, ["min-w-0"]},
    {"web/category_form.ex", "Unlisted: products appear in search/catalog", 1, []},
    {"web/category_form.ex", "Featured Product (image fallback)", 1, []},
    {"web/category_form.ex", "Used as category image when no Storage image", 1, []},
    {"web/product_form.ex", "Shown after the price", 1, []},
    {"web/product_form.ex", ~s({@opt["label"]}), 1, []},
    {"web/product_form.ex", "{opt_val}</span>", 1, []},
    {"web/product_detail.ex", "Delete associated media files (orphaned only)", 1, ["min-w-0"]},
    {"web/products.ex", "Delete associated media files (orphaned only)", 2, ["min-w-0"]},
    {"catalogue/shop_sections.ex", "Featured item (image fallback)", 2, []},
    {"web/shipping_method_form.ex", "{@hint}", 1, []},
    {"web/components/shipping_provider_card.ex", "{@field.label}</span>", 1, []}
  ]

  # Fields whose label core draws: it wraps with `wrap_label`.
  @fields [
    {"catalogue/shop_sections.ex", "select", "Price approximation when Shopify prices"},
    {"web/components/shipping_provider_card.ex", "select", "label={@field.label}"},
    {"web/components/shipping_provider_card.ex", "textarea", "label={required_label(@field)}"},
    {"web/components/shipping_provider_card.ex", "input", "label={required_label(@field)}"}
  ]

  # Every `label`, `div` or `p` carrying daisyUI's `label` class, with its body.
  defp label_elements(source) do
    # `<>` joins strings inside a tag's attributes; it does not end the tag.
    ~r/<(label|div|p)\b(?:<>|[^<>])*?class="label(?: [^"]*)?"(?:<>|[^<>])*>/s
    |> Regex.scan(source, return: :index)
    |> Enum.map(fn [{start, length}, {name_start, name_length}] ->
      tag = binary_part(source, start, length)
      name = binary_part(source, name_start, name_length)
      rest = binary_part(source, start + length, byte_size(source) - start - length)
      [body | _] = String.split(rest, "</#{name}>", parts: 2)
      {tag, body}
    end)
  end

  for {file, text, count, also} <- @labels do
    test "#{file}: the label of #{text} wraps" do
      source = File.read!(Path.join(@lib, unquote(file)))

      found =
        source
        |> label_elements()
        |> Enum.filter(fn {_tag, body} -> String.contains?(body, unquote(text)) end)

      assert length(found) == unquote(count)

      for {tag, body} <- found do
        assert tag =~ ~r/class="[^"]*\bwhitespace-normal\b/, tag

        for class <- unquote(also), do: assert(body =~ class, "#{class} is missing in #{body}")
      end
    end
  end

  for {file, component, label} <- @fields do
    test "#{file}: the <.#{component}> with #{label} wraps its label" do
      source = File.read!(Path.join(@lib, unquote(file)))

      found =
        ~r/<\.#{unquote(component)}\s.*?\/>/s
        |> Regex.scan(source)
        |> Enum.map(&hd/1)
        |> Enum.filter(&String.contains?(&1, unquote(label)))

      assert [field] = found
      assert field =~ ~r/\swrap_label\s/
    end
  end
end
