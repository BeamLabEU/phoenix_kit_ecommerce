defmodule PhoenixKitEcommerce.Web.Components.ShippingMethodList do
  @moduledoc """
  The list of shipping methods of the checkout's shipping step and of the
  cart page, as a comparison (the rules are `Web.ShippingComparison`'s):
  tabs by what a method delivers to, a sort control, and one radio row per
  method with its delivery time, its price cell
  (`ShippingDisplay.method_price/1`) and the "Cheapest" badge.

  DOM ids, with `<id>` the page's prefix (`"checkout"`, `"cart"`):

    * `<id>-shipping-tabs` - the tab strip (`role="tablist"`), only with two
      or more kinds; each tab `<id>-shipping-tab-<slug>` (`pickup`,
      `courier`, `other`; `role="tab"`, `aria-selected`) with its count
      (`-count`), its lowest known price (`-from`) and, on the tab holding
      the selected method, a dot (`-selected`)
    * `<id>-shipping-sort` - the sort buttons (`role="group"`), only with two
      or more methods; each `<id>-shipping-sort-<name>` (`aria-pressed`)
    * `<id>-shipping-method-list` - the list, the one polite live region
      (and the tab panel when there are tabs); each method's block
      `<id>-shipping-row-<uuid>` (`hidden` when its tab is not shown), its
      radio row `<id>-shipping-method-<uuid>`, delivery time
      `<id>-shipping-eta-<uuid>`, price cell `<id>-shipping-price-<uuid>` and
      badge `<id>-shipping-cheapest-<uuid>`

  The radios are native and share one `name`, so the arrow keys move through
  the rows shown and space selects; a click sends `select_event` with
  `method_uuid`. Tabs send `"shipping_tab"` (`tab`), the sort
  `"shipping_sort"` (`sort`): the page hands them to
  `Web.ShippingComparison`. No JavaScript: the storefront runs no hooks, so
  the tabs are reached with Tab rather than the arrow keys.

  The `picker` slot renders under the selected row, given its method.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitEcommerce.Gettext

  import PhoenixKitEcommerce.Web.Helpers, only: [format_price: 2]
  import PhoenixKitWeb.Components.Core.Icon

  alias PhoenixKitEcommerce.Web.Components.ShippingDisplay
  alias PhoenixKitEcommerce.Web.ShippingComparison
  alias PhoenixKitWeb.Components.Core.NavTabs

  attr :id, :string, required: true, doc: "prefix of every id: `<id>-shipping-...`"
  attr :comparison, :map, required: true, doc: "the `:shipping_comparison` assign"
  attr :currency, :any, required: true, doc: "currency struct or code of the cart"
  attr :select_event, :string, required: true, doc: "`phx-click` of a radio"
  attr :radio_name, :string, required: true, doc: "`name` of the radios"

  slot :picker, doc: "rendered under the selected row, given its method"

  @doc "The comparison list. See the moduledoc for its parts and ids."
  def method_list(assigns) do
    view = assigns.comparison.view
    list_id = "#{assigns.id}-shipping-method-list"

    assigns =
      assigns
      |> assign(:view, view)
      |> assign(:list_id, list_id)
      |> assign(:active_tab_id, view.active && tab_id(assigns.id, view.active))

    ~H"""
    <div
      :if={@view.tabs != [] or @view.sortable?}
      id={"#{@id}-shipping-controls"}
      class="mb-4 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between"
    >
      <div
        :if={@view.tabs != []}
        id={"#{@id}-shipping-tabs"}
        role="tablist"
        aria-label={gettext("Delivery type")}
        class={NavTabs.tablist_class(:boxed, "min-w-0 max-w-full flex-nowrap overflow-x-auto")}
      >
        <button
          :for={tab <- @view.tabs}
          type="button"
          role="tab"
          id={tab_id(@id, tab.kind)}
          aria-selected={to_string(tab.kind == @view.active)}
          aria-controls={@list_id}
          phx-click="shipping_tab"
          phx-value-tab={tab.slug}
          class={
            NavTabs.tab_class(tab.kind == @view.active, [
              "min-h-11 shrink-0 flex-nowrap whitespace-nowrap sm:min-h-0",
              "[&.phx-click-loading]:animate-pulse"
            ])
          }
        >
          <span
            :if={tab.selected?}
            id={"#{tab_id(@id, tab.kind)}-selected"}
            class="status status-primary"
            aria-hidden="true"
          >
          </span>
          <span>{tab_label(tab.kind)}</span>
          <span
            id={"#{tab_id(@id, tab.kind)}-count"}
            class={["badge badge-sm", tab.kind == @view.active && "badge-primary"]}
            aria-hidden="true"
          >
            {tab.count}
          </span>
          <span class="sr-only">
            {ngettext("%{count} delivery option", "%{count} delivery options", tab.count)}
          </span>
          <span
            :if={tab.from}
            id={"#{tab_id(@id, tab.kind)}-from"}
            class="text-xs font-normal text-base-content/60"
          >
            {from_text(tab.from, @currency)}
          </span>
          <span :if={tab.selected?} class="sr-only">{gettext("(your choice)")}</span>
        </button>
      </div>

      <div
        :if={@view.sortable?}
        id={"#{@id}-shipping-sort"}
        role="group"
        aria-label={gettext("Sort by")}
        class="flex min-w-0 max-w-full items-center gap-2 self-end sm:ml-auto sm:shrink-0 sm:self-auto"
      >
        <span class="hidden text-sm text-base-content/60 sm:inline" aria-hidden="true">
          {gettext("Sort by")}
        </span>
        <div class="join max-w-full overflow-x-auto">
          <button
            :for={sort <- @view.sorts}
            type="button"
            id={"#{@id}-shipping-sort-#{ShippingComparison.sort_name(sort)}"}
            aria-pressed={to_string(sort == @view.sort)}
            phx-click="shipping_sort"
            phx-value-sort={ShippingComparison.sort_name(sort)}
            class={[
              "join-item btn btn-sm min-h-11 shrink-0 sm:min-h-0",
              if(sort == @view.sort, do: "btn-primary", else: "btn-ghost border-base-300")
            ]}
          >
            {sort_label(sort)}
          </button>
        </div>
      </div>
    </div>

    <div
      id={@list_id}
      role={@view.tabs != [] && "tabpanel"}
      aria-labelledby={@active_tab_id}
      aria-live="polite"
    >
      <%!-- A gap, not `space-y`: the rows of the other tabs are hidden, and a
           margin would still follow the last row shown. --%>
      <div role="radiogroup" aria-label={gettext("Shipping method")} class="flex flex-col gap-3">
        <div
          :for={row <- @view.rows}
          id={"#{@id}-shipping-row-#{row.uuid}"}
          class="space-y-2"
          hidden={row.hidden?}
        >
          <label
            id={"#{@id}-shipping-method-#{row.uuid}"}
            class={[
              "flex items-start gap-3 p-4 border rounded-lg cursor-pointer transition-colors sm:gap-4",
              "has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-primary",
              if(row.selected?,
                do: "border-primary bg-primary/5",
                else: "border-base-300 hover:border-primary/50"
              )
            ]}
          >
            <input
              type="radio"
              name={@radio_name}
              value={row.uuid}
              class="radio radio-primary mt-0.5 shrink-0"
              checked={row.selected?}
              phx-click={@select_event}
              phx-value-method_uuid={row.uuid}
            />
            <div class="min-w-0 flex-1">
              <div class="font-medium break-words">{row.method.name}</div>
              <div :if={row.method.description} class="text-sm text-base-content/60 break-words">
                {row.method.description}
              </div>
              <.eta_line id={"#{@id}-shipping-eta-#{row.uuid}"} eta={row.eta} />
            </div>
            <div class="flex max-w-[50%] shrink-0 flex-col items-end gap-1">
              <%!-- `method.price` is a BASE amount; the cart is in its own
                   currency, so it is presented through the cart's frozen rate. --%>
              <ShippingDisplay.method_price
                id={"#{@id}-shipping-price-#{row.uuid}"}
                class="text-right"
                presented={row.presented}
                estimate={row.estimate}
                currency={@currency}
              />
              <span
                :if={row.cheapest?}
                id={"#{@id}-shipping-cheapest-#{row.uuid}"}
                class="badge badge-sm badge-primary badge-soft whitespace-nowrap"
              >
                {gettext("Cheapest")}
              </span>
            </div>
          </label>

          <%= if row.selected? do %>
            {render_slot(@picker, row.method)}
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :eta, :any, required: true

  defp eta_line(assigns) do
    assigns = assign(assigns, :text, ShippingDisplay.eta_text(assigns.eta))

    ~H"""
    <p :if={@text} id={@id} class="mt-1 flex items-center gap-1.5 text-sm text-base-content/70">
      <.icon name="hero-clock" class="w-4 h-4 shrink-0" />
      <span>{@text}</span>
    </p>
    """
  end

  defp tab_id(id, kind), do: "#{id}-shipping-tab-#{ShippingComparison.tab_slug(kind)}"

  defp tab_label(:pickup_point), do: gettext("Pickup point")
  defp tab_label(:address), do: gettext("Courier")
  defp tab_label(:none), do: gettext("Other")

  defp sort_label(:recommended), do: gettext("Recommended")
  defp sort_label(:cheapest), do: gettext("Lowest price")
  defp sort_label(:fastest), do: gettext("Fastest")

  defp from_text(:free, _currency), do: gettext("FREE")

  defp from_text(amount, currency),
    do: gettext("from %{price}", price: format_price(amount, currency))
end
