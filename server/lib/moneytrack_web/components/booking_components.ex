defmodule MoneyTrackWeb.BookingComponents do
  @moduledoc "Stateless booking and category-budget forms; the LiveView owns drafts and events."
  use MoneyTrackWeb, :html

  attr :expense_form, :any, required: true
  attr :ledger, :map, required: true
  attr :month, :any, required: true
  attr :sharing_connections, :list, required: true
  attr :waiting_for_rates, :boolean, required: true

  def booking_form(assigns) do
    ~H"""
    <.form
      for={@expense_form}
      id="expense-form"
      phx-change="expense_change"
      phx-submit="save_expense"
      class="space-y-3"
    >
      <.input
        :for={field <- [:id, :operationID, :revision, :createdAt]}
        field={@expense_form[field]}
        type="hidden"
      />
      <.input
        field={@expense_form[:kind]}
        type="select"
        label={gettext("Type")}
        options={[{gettext("Expense"), "expense"}, {gettext("Income"), "income"}]}
      />
      <.currency_input
        field={@expense_form[:amount]}
        label={gettext("Amount (%{currency})", currency: @expense_form[:currency].value || "EUR")}
        required
      />
      <.input
        field={@expense_form[:currency]}
        type="select"
        label={gettext("Currency")}
        options={["EUR" | MoneyTrack.Currency.currencies()]}
      />
      <p class="text-sm text-base-content/70">
        {gettext(
          "Foreign amounts are converted to euros using the latest available ECB reference rate when saved. Original amount and rate remain in details."
        )}
      </p>
      <.input
        :if={
          @expense_form[:revision].value == "0" && @expense_form[:kind].value != "income" &&
            @sharing_connections != []
        }
        field={@expense_form[:shareWith]}
        type="select"
        label={gettext("Share with")}
        prompt={gettext("Personal")}
        options={Enum.map(@sharing_connections, &{&1["otherName"], &1["otherID"]})}
      />
      <.input field={@expense_form[:description]} label={gettext("Description")} maxlength="500" />
      <.input
        field={@expense_form[:categoryID]}
        type="select"
        label={gettext("Category")}
        prompt={gettext("Choose a category")}
        options={expense_category_options(@ledger, @expense_form[:day].value, @month.year)}
        required
      />
      <.input
        field={@expense_form[:day]}
        type="date"
        phx-hook="LocalExpenseDay"
        data-entry-id={@expense_form[:id].value}
        data-new={@expense_form[:revision].value == "0"}
        label={gettext("Date")}
        required
      />
      <button
        type="submit"
        class="btn btn-primary"
        phx-disable-with={gettext("Saving…")}
        disabled={@waiting_for_rates}
      >
        {cond do
          @waiting_for_rates -> gettext("Saving…")
          @expense_form[:kind].value == "income" -> gettext("Save Income")
          true -> gettext("Save Expense")
        end}
      </button>
      <button type="button" class="btn btn-ghost" phx-click="cancel_expense">{gettext("New Booking")}</button>
    </.form>
    """
  end

  attr :budget_form, :any, required: true
  attr :ledger, :map, required: true

  def category_budget_form(assigns) do
    ~H"""
    <.form
      for={@budget_form}
      id="budget-form"
      phx-change="budget_change"
      phx-submit="save_budget"
      class="space-y-3"
    >
      <.input field={@budget_form[:id]} type="hidden" />
      <.input field={@budget_form[:newCategoryID]} type="hidden" />
      <.input field={@budget_form[:operationID]} type="hidden" />
      <.input field={@budget_form[:revision]} type="hidden" />
      <.input
        field={@budget_form[:categoryID]}
        type="select"
        label={gettext("Category")}
        prompt={gettext("New category")}
        options={Enum.map(@ledger.categories, &{&1.name, &1.id})}
      />
      <.input field={@budget_form[:name]} label={gettext("New category name")} />
      <.input
        field={@budget_form[:year]}
        type="number"
        label={gettext("Year")}
        min="1900"
        max="9999"
        required
      />
      <.currency_input
        field={@budget_form[:amount]}
        label={gettext("Yearly amount (€)")}
        required
      />
      <button
        type="submit"
        class="btn btn-primary"
        phx-disable-with={gettext("Saving…")}
        data-confirm={
          gettext("Save this budget and recalculate all twelve months of the selected year?")
        }
      >{gettext("Save Yearly Budget")}</button>
      <button type="button" class="btn btn-ghost" phx-click="new_budget">{gettext("New Category")}</button>
    </.form>
    """
  end

  defp expense_category_options(ledger, day, fallback_year) do
    year =
      case Date.from_iso8601(day || "") do
        {:ok, date} -> date.year
        _ -> fallback_year
      end

    Enum.map(ledger.categories, &{category_label(&1, ledger.plans, ledger.budgets, year), &1.id})
  end
end
