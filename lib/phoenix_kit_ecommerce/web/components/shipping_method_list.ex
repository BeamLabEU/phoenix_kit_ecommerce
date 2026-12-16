defmodule PhoenixKitEcommerce.Web.Components.ShippingMethodList do
  @moduledoc """
  The list of shipping methods of the checkout's shipping step and of the
  cart page, as a comparison (the rules are `Web.ShippingComparison`'s):
  group buttons by what a method delivers to, a sort control, and one radio
  row per method with its delivery time, its price cell
  (`ShippingDisplay.method_price/1`) and the "Cheapest" badge.

  DOM ids, with `<id>` the page's prefix (`"checkout"`, `"cart"`):

    * `<id>-shipping-tabs` - the group buttons (a labelled `role="group"`),
      only with two or more kinds; each `<id>-shipping-tab-<slug>` (`pickup`,
      `courier`, `other`; `aria-pressed`) with its count (`-count`), its
      lowest known price (`-from`) and, on the group holding the selected
      method, a dot (`-selected`, hidden from screen readers, which read
      "(your choice)" after the label)
    * `<id>-shipping-sort` - the sort buttons (`role="group"`), only with two
      or more methods; each `<id>-shipping-sort-<name>` (`aria-pressed`)
    * `<id>-shipping-choice` - while the selected method is in a hidden
      group: its name, its price cell (`<id>-shipping-choice-price`) and a
      button to its group (`<id>-shipping-choice-show`, named after the
      group; it moves the focus to the group's button, as the line goes)
    * `<id>-shipping-method-list` - the list (a labelled `role="group"`);
      its children are each method's block `<id>-shipping-row-<uuid>`
      (`hidden` when its group is not shown), holding the radio row
      `<id>-shipping-method-<uuid>`, delivery time `<id>-shipping-eta-<uuid>`,
      price cell `<id>-shipping-price-<uuid>`, badge
      `<id>-shipping-cheapest-<uuid>`, and under the selected row the `picker`
      slot
    * `<id>-shipping-status` - the one polite live region: "Calculating
      delivery prices..." while an estimate is pending, "Delivery prices
      updated." once they are final and one of them answered (silent when
      every estimate failed or was limited). Not the list itself: showing another
      group would read the whole list out.

  The groups are toggle buttons rather than ARIA tabs: the storefront runs no
  hooks, so there are no arrow keys between them. The radios are native; each
  group has its own `name` (`<radio_name>-<slug>`), so the group shown always
  has a Tab stop even when the checked radio is hidden in another group, and
  the arrow keys move within it. A click sends `select_event` with
  `method_uuid` (the name is never read); a choice the page refuses renders
  every radio anew (`data-choice`, `Web.ShippingComparison.refused_choice/1`)
  so the browser's checked radio follows the selection again. The groups send `"shipping_tab"`
  (`tab`), the sort `"shipping_sort"` (`sort`): the page hands them to
  `Web.ShippingComparison`.
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitEcommerce.Gettext

  import PhoenixKitEcommerce.Web.Helpers, only: [format_price: 2]
  import PhoenixKitWeb.Components.Core.Icon

  alias Phoenix.LiveView.JS
  alias PhoenixKitEcommerce.Web.Components.ShippingDisplay
  alias PhoenixKitEcommerce.Web.ShippingComparison
  alias PhoenixKitWeb.Components.Core.NavTabs

  attr :id, :string, required: true, doc: "prefix of every id: `<id>-shipping-...`"
  attr :comparison, :map, required: true, doc: "the `:shipping_comparison` assign"
  attr :currency, :any, required: true, doc: "currency struct or code of the cart"
  attr :select_event, :string, required: true, doc: "`phx-click` of a radio"
  attr :radio_name, :string, required: true, doc: "prefix of the `name` of each group's radios"

  slot :picker, doc: "rendered under the selected row, given its method"

  @doc "The comparison list. See the moduledoc for its parts and ids."
  def method_list(assigns) do
    assigns = assign(assigns, :view, assigns.comparison.view)

    ~H"""
    <div
      :if={@view.tabs != [] or @view.sortable?}
      id={"#{@id}-shipping-controls"}
      class="mb-4 flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between"
    >
      <div
        :if={@view.tabs != []}
        id={"#{@id}-shipping-tabs"}
        role="group"
        aria-label={gettext("Filter by delivery type")}
        class={NavTabs.tablist_class(:boxed, "min-w-0 max-w-full flex-nowrap overflow-x-auto")}
      >
        <button
          :for={tab <- @view.tabs}
          type="button"
          id={tab_id(@id, tab.kind)}
          aria-pressed={to_string(tab.kind == @view.active)}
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
          <span :if={tab.selected?} class="sr-only">{gettext("(your choice)")}</span>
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
      :if={@view.choice}
      id={"#{@id}-shipping-choice"}
      class="mb-4 flex flex-wrap items-center gap-x-3 gap-y-1 rounded-lg border border-primary/40 bg-primary/5 px-4 py-2 text-sm"
    >
      <.icon name="hero-check-circle" class="w-4 h-4 shrink-0 text-primary" />
      <span class="min-w-0 break-words">
        {gettext("Your choice: %{method}", method: @view.choice.method.name)}
      </span>
      <ShippingDisplay.method_price
        id={"#{@id}-shipping-choice-price"}
        presented={@view.choice.presented}
        estimate={@view.choice.estimate}
        currency={@currency}
      />
      <%!-- The line goes away once the group shows: the focus moves to the
           group's button, which stays. --%>
      <button
        type="button"
        id={"#{@id}-shipping-choice-show"}
        aria-label={gettext("Show the %{group} options", group: tab_label(@view.choice.kind))}
        phx-click={
          JS.push("shipping_tab", value: %{tab: ShippingComparison.tab_slug(@view.choice.kind)})
          |> JS.focus(to: "##{tab_id(@id, @view.choice.kind)}")
        }
        class="btn btn-link btn-sm ml-auto min-h-11 px-0 sm:min-h-0"
      >
        {pgettext("shipping choice: show its group", "Show")}
      </button>
    </div>

    <%!-- A gap, not `space-y`: the rows of the other groups are hidden, and a
         margin would still follow the last row shown. --%>
    <div
      id={"#{@id}-shipping-method-list"}
      role="group"
      aria-label={gettext("Shipping method")}
      class="flex flex-col gap-3"
    >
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
            name={"#{@radio_name}-#{ShippingComparison.tab_slug(row.kind)}"}
            value={row.uuid}
            class="radio radio-primary mt-0.5 shrink-0"
            checked={row.selected?}
            data-choice={@view.refused}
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

    <p id={"#{@id}-shipping-status"} role="status" aria-live="polite" class="sr-only">
      {status_text(@view.status)}
    </p>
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

  defp status_text(:pending), do: gettext("Calculating delivery prices...")
  defp status_text(:ready), do: gettext("Delivery prices updated.")
  defp status_text(nil), do: nil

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
