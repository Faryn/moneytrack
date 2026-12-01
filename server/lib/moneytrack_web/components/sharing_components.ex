defmodule MoneyTrackWeb.SharingComponents do
  @moduledoc "Stateless sharing forms and expense/history cards."
  use MoneyTrackWeb, :html
  import MoneyTrackWeb.SharingPresentation

  attr :repayment_form, :any, required: true

  def repayment_form(assigns) do
    ~H"""
    <.form
      for={@repayment_form}
      id="repayment-form"
      phx-submit="repay"
      class="card border p-4"
    >
      <h2 class="text-xl font-semibold">{gettext("Settle Up")}</h2>
      <p>
        {if int_value(@repayment_form.params["balance"]) < 0,
          do: gettext("You paid the other person"),
          else: gettext("The other person paid you")}. {gettext(
          "Only records a payment made outside Spendie. Budgets stay unchanged."
        )}
      </p>
      <.input
        :for={key <- [:id, :connectionID, :balance, :createdAt]}
        field={@repayment_form[key]}
        type="hidden"
      />
      <.currency_input field={@repayment_form[:amount]} label={gettext("Amount (€)")} required />
      <.input
        field={@repayment_form[:day]}
        type="date"
        phx-hook="LocalExpenseDay"
        data-entry-id={@repayment_form[:id].value}
        data-new="true"
        label={gettext("Date")}
        required
      />
      <.button phx-disable-with={gettext("Recording…")}>{gettext("Record Repayment")}</.button>
      <button type="button" phx-click="cancel" class="btn">{gettext("Cancel")}</button>
    </.form>
    """
  end

  attr :share_form, :any, required: true
  attr :sharing, :map, required: true
  attr :personal_options, :list, required: true

  def share_form(assigns) do
    ~H"""
    <.form for={@share_form} id="share-form" phx-submit="share">
      <.input
        field={@share_form[:id]}
        type="select"
        label={gettext("Expense")}
        prompt={gettext("Choose a personal expense")}
        options={@personal_options}
        required
      />
      <.input
        field={@share_form[:recipientID]}
        type="select"
        label={gettext("Existing connection (optional)")}
        prompt={gettext("Invite by email")}
        options={Enum.map(@sharing.connections, &{&1["otherName"], &1["otherID"]})}
      />
      <.input
        field={@share_form[:recipientEmail]}
        type="email"
        label={gettext("Recipient email")}
      />
      <.input
        field={@share_form[:paidByCreator]}
        type="select"
        label={gettext("Paid by")}
        options={[{gettext("You"), "true"}, {gettext("Other person"), "false"}]}
      />
      <.input
        field={@share_form[:creatorSplit]}
        type="select"
        label={gettext("Your share")}
        options={[{gettext("All"), "all"}, {gettext("Half"), "half"}, {gettext("None"), "none"}]}
      />
      <p class="text-sm">
        {gettext("Your proposed share counts in the original expense month immediately.")}
      </p>
      <.button phx-disable-with={gettext("Sharing…")}>{gettext("Share Expense")}</.button>
    </.form>
    """
  end

  attr :edit_form, :any, required: true
  attr :waiting_for_rates, :boolean, required: true

  def shared_edit_form(assigns) do
    ~H"""
    <.form
      for={@edit_form}
      id="shared-edit-form"
      phx-submit="save"
      phx-change="edit_change"
      class="card border p-4"
    >
      <h2 class="text-xl font-semibold">{gettext("Edit Shared Expense")}</h2>
      <.input :for={key <- [:id, :revision]} field={@edit_form[key]} type="hidden" />
      <.currency_input
        field={@edit_form[:amount]}
        label={gettext("Amount (%{currency})", currency: @edit_form[:currency].value || "EUR")}
        required
      />
      <.input
        field={@edit_form[:currency]}
        type="select"
        label={gettext("Currency")}
        options={["EUR" | MoneyTrack.Currency.currencies()]}
      />
      <.input field={@edit_form[:description]} label={gettext("Description")} maxlength="500" />
      <.input field={@edit_form[:day]} label={gettext("Date")} type="date" required />
      <.input
        field={@edit_form[:paidByCreator]}
        type="select"
        label={gettext("Paid by")}
        options={[{gettext("Original creator"), "true"}, {gettext("Other participant"), "false"}]}
      />
      <.input
        field={@edit_form[:creatorSplit]}
        type="select"
        label={gettext("Original creator's share")}
        options={[{gettext("All"), "all"}, {gettext("Half"), "half"}, {gettext("None"), "none"}]}
      />
      <button type="submit" class="btn btn-primary" disabled={@waiting_for_rates}>
        {if @waiting_for_rates, do: gettext("Saving…"), else: gettext("Save Shared Changes")}
      </button>
      <button type="button" phx-click="cancel" class="btn">{gettext("Cancel")}</button>
    </.form>
    """
  end

  attr :expense, :map, required: true
  attr :personal, :map, required: true
  attr :balances, :map, required: true

  def shared_expense_card(assigns) do
    ~H"""
    <section
      id={"shared-#{@expense["entityID"]}"}
      class="card border p-4 space-y-2"
    >
      <h2>{@expense["payload"]["description"]}</h2>
      <details :if={@expense["payload"]["conversion"]}>
        <summary>{gettext("Original currency details")}</summary>
        <p>
          {MoneyTrack.Currency.original_input(@expense["payload"]["conversion"])} {@expense["payload"][
            "conversion"
          ]["originalCurrency"]} · 1 EUR = {@expense["payload"]["conversion"]["rate"]} · {gettext(
            "ECB"
          )} {@expense[
            "payload"
          ][
            "conversion"
          ]["rateDate"]}
        </p>
      </details>
      <p>
        {gettext("%{amount} total", amount: money(@expense["payload"]["amount"]))} · {displayed_day(
          @expense["payload"]["day"]
        )} · {if @expense["deleted"],
          do: gettext("Deleted"),
          else: sharing_status(@expense["payload"]["status"])}
      </p>
      <button
        :if={!@expense["deleted"]}
        phx-click="edit"
        phx-value-id={@expense["entityID"]}
        class="btn"
      >{gettext("Edit Shared Expense")}</button>
      <button
        :if={!@expense["deleted"]}
        phx-click="delete"
        phx-value-id={@expense["entityID"]}
        phx-value-revision={@expense["revision"]}
        class="btn"
        data-confirm={deletion_message(@expense, @balances)}
      >{gettext("Delete Shared Expense")}</button>
      <.form
        :if={!@expense["deleted"]}
        for={
          to_form(
            %{
              "id" => @expense["entityID"],
              "revision" => to_string(@expense["payload"]["assignmentRevision"]),
              "categoryID" => @expense["payload"]["categoryID"]
            },
            as: :assignment
          )
        }
        id={"assignment-#{@expense["entityID"]}"}
        phx-submit="category"
      >
        <.input type="hidden" name="assignment[id]" value={@expense["entityID"]} />
        <.input
          type="hidden"
          name="assignment[revision]"
          value={@expense["payload"]["assignmentRevision"]}
        />
        <.input
          type="select"
          name="assignment[categoryID]"
          value={@expense["payload"]["categoryID"]}
          label={gettext("Your private category")}
          options={
            Enum.map(
              @personal.categories,
              &{category_label(
                 &1,
                 @personal.plans,
                 @personal.budgets,
                 @expense["payload"]["day"]["year"]
               ), &1.id}
            )
          }
        />
        <.button>{gettext("Save Your Category")}</.button>
      </.form>
      <details>
        <summary>{gettext("Shared History")}</summary>
        <p :for={h <- @expense["payload"]["history"]}>
          {h["actorName"]} · {history_action(h["action"])} · {h["at"]} · {change_text(
            h["changes"],
            @expense["payload"]
          )}
        </p>
      </details>
    </section>
    """
  end
end
