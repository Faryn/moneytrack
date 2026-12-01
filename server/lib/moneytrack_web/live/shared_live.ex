defmodule MoneyTrackWeb.SharedLive do
  use MoneyTrackWeb, :live_view
  alias MoneyTrackWeb.BookingForm
  import MoneyTrackWeb.SharingComponents
  import MoneyTrackWeb.SharingPresentation
  alias MoneyTrack.{Ledger, Sharing}
  @impl true
  def mount(_, _, socket) do
    if connected?(socket),
      do: Phoenix.PubSub.subscribe(MoneyTrack.PubSub, "ledger:#{socket.assigns.current_user.id}")

    {:ok,
     socket
     |> assign(
       person: nil,
       error: nil,
       conflict: nil,
       editing: nil,
       edit_form: nil,
       waiting_for_rates: false,
       share_form:
         to_form(
           %{
             "id" => "",
             "recipientEmail" => "",
             "recipientID" => "",
             "creatorSplit" => "half",
             "paidByCreator" => "true"
           },
           as: :share
         ),
       repayment_form: nil
     )
     |> reload()}
  end

  @impl true
  def handle_params(params, _, socket) do
    socket = assign(socket, person: params["person"])

    socket =
      if id = params["expense"] do
        if e = Enum.find(socket.assigns.sharing.expenses, &(&1["entityID"] == id)) do
          start_edit(socket, e)
        else
          case Enum.find(socket.assigns.personal.expenses, &(&1.id == id && &1.kind != "income")) do
            nil ->
              socket

            e ->
              assign(socket,
                share_form:
                  to_form(Map.put(socket.assigns.share_form.params, "id", e.id), as: :share)
              )
          end
        end
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_info(:ledger_changed, socket), do: {:noreply, reload(socket)}

  @impl true
  def handle_async(:expense_rates, {:ok, {params, rates}}, socket) do
    if BookingForm.current_draft?(socket, :edit_form, params) do
      save_edit(assign(socket, waiting_for_rates: false), params, fn -> rates end)
    else
      {:noreply, socket}
    end
  end

  def handle_async(:expense_rates, {:exit, {:shutdown, :cancel}}, socket), do: {:noreply, socket}

  def handle_async(:expense_rates, {:exit, _reason}, socket) do
    {:noreply, socket |> assign(waiting_for_rates: false) |> rate_error()}
  end

  @impl true
  def handle_event("share", %{"share" => p}, socket) do
    source = Enum.find(socket.assigns.personal.expenses, &(&1.id == p["id"]))
    socket = assign(socket, share_form: to_form(p, as: :share))

    if source do
      payload = %{
        "id" => source.id,
        "command" => "share",
        "sourceRevision" => source.revision,
        "creatorSplit" => p["creatorSplit"],
        "paidByCreator" => p["paidByCreator"] == "true"
      }

      payload =
        if p["recipientID"] in [nil, ""],
          do: Map.put(payload, "recipientEmail", p["recipientEmail"]),
          else: Map.put(payload, "recipientID", p["recipientID"])

      {:noreply, save(socket, op("shared_expense", payload, 0))}
    else
      {:noreply, assign(socket, error: gettext("Choose a personal expense to share."))}
    end
  end

  def handle_event("accept", %{"id" => id, "revision" => revision}, socket),
    do:
      {:noreply,
       save(
         socket,
         op("shared_expense", %{"id" => id, "command" => "accept"}, int_value(revision))
       )}

  def handle_event("edit", %{"id" => id}, socket) do
    e = Enum.find(socket.assigns.sharing.expenses, &(&1["entityID"] == id))
    {:noreply, if(e, do: start_edit(socket, e), else: socket)}
  end

  def handle_event("edit_change", %{"shared" => p}, socket) do
    socket =
      if socket.assigns.edit_form && p == socket.assigns.edit_form.params,
        do: socket,
        else: BookingForm.cancel_rates(socket)

    {:noreply, assign(socket, edit_form: to_form(p, as: :shared))}
  end

  def handle_event("save", %{"shared" => _}, %{assigns: %{waiting_for_rates: true}} = socket),
    do: {:noreply, socket}

  def handle_event("save", %{"shared" => p}, socket) do
    socket = assign(socket, edit_form: to_form(p, as: :shared))
    save_edit(socket, p, &MoneyTrack.Currency.cached_rates/0)
  end

  def handle_event("category", %{"assignment" => p}, socket) do
    {:noreply,
     save(
       socket,
       op("shared_assignment", Map.take(p, ~w(id categoryID)), int_value(p["revision"]))
     )}
  end

  def handle_event("delete", %{"id" => id, "revision" => revision}, socket),
    do:
      {:noreply, save(socket, op("shared_expense", %{"id" => id}, int_value(revision), "delete"))}

  def handle_event("settle", %{"id" => id}, socket) do
    if Enum.any?(socket.assigns.sharing.connections, &(&1["id"] == id)) do
      balance = Sharing.balance(socket.assigns.current_user, id)

      form = %{
        "id" => Ecto.UUID.generate(),
        "connectionID" => id,
        "balance" => to_string(balance),
        "amount" => input_amount(abs(balance)),
        "day" => Date.to_iso8601(Date.utc_today()),
        "createdAt" => DateTime.to_iso8601(DateTime.utc_now())
      }

      {:noreply, assign(socket, repayment_form: to_form(form, as: :repayment), error: nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("repay", %{"repayment" => p}, socket) do
    socket = assign(socket, repayment_form: to_form(p, as: :repayment))

    with {:ok, amount} <- MoneyTrack.Currency.parse(p["amount"]),
         {:ok, date} <- Date.from_iso8601(p["day"] || ""),
         {balance, ""} <- Integer.parse(p["balance"] || ""),
         connection when not is_nil(connection) <-
           Enum.find(socket.assigns.sharing.connections, &(&1["id"] == p["connectionID"])) do
      payload = %{
        "id" => p["id"],
        "connectionID" => connection["id"],
        "payerID" =>
          if(balance < 0, do: socket.assigns.current_user.id, else: connection["otherID"]),
        "balanceAtConfirmation" => balance,
        "amount" => amount,
        "day" => day(date),
        "createdAt" => p["createdAt"]
      }

      {:noreply, save(socket, op("repayment", payload, 0))}
    else
      _ -> {:noreply, assign(socket, error: gettext("Enter a valid repayment amount and date."))}
    end
  end

  def handle_event("cancel", _, socket),
    do:
      {:noreply,
       assign(BookingForm.cancel_rates(socket),
         editing: nil,
         edit_form: nil,
         repayment_form: nil,
         conflict: nil,
         error: nil
       )}

  def handle_event("use_server", _, socket) do
    {:noreply,
     socket
     |> assign(conflict: nil, error: nil)
     |> reload()
     |> then(fn s ->
       if s.assigns.editing,
         do:
           start_edit(
             s,
             Enum.find(s.assigns.sharing.expenses, &(&1["entityID"] == s.assigns.editing))
           ),
         else: s
     end)}
  end

  def handle_event("keep_local", _, socket) do
    case socket.assigns.conflict do
      %{operation: operation, current: %{"deleted" => false} = current} ->
        operation =
          operation
          |> Map.put("operationID", Ecto.UUID.generate())
          |> Map.put("expectedRevision", current["revision"])

        {:noreply, save(socket, operation)}

      _ ->
        {:noreply, socket}
    end
  end

  defp save_edit(socket, p, load_rates) do
    current = Enum.find(socket.assigns.sharing.expenses, &(&1["entityID"] == p["id"]))
    old_conversion = if current, do: current["payload"]["conversion"]

    with {:ok, date, amount, conversion} <- BookingForm.parse(p, old_conversion, load_rates) do
      payload = %{
        "id" => p["id"],
        "amount" => amount,
        "conversion" => conversion,
        "description" => p["description"],
        "day" => day(date),
        "paidByCreator" => p["paidByCreator"] == "true",
        "creatorSplit" => p["creatorSplit"]
      }

      {:noreply, save(socket, op("shared_expense", payload, int_value(p["revision"])))}
    else
      :fetch_rates ->
        {:noreply, BookingForm.await_rates(socket, p)}

      {:error, "Exchange rates are unavailable for this currency."} ->
        {:noreply, rate_error(socket)}

      _ ->
        {:noreply, assign(socket, error: gettext("Enter a valid amount and date."))}
    end
  end

  defp rate_error(socket),
    do: assign(socket, error: gettext("Exchange rates are unavailable for this currency."))

  defp save(socket, operation) do
    case Ledger.apply_operation(socket.assigns.current_user, operation) do
      {:ok, _} ->
        socket
        |> BookingForm.cancel_rates()
        |> assign(error: nil, conflict: nil, editing: nil, edit_form: nil, repayment_form: nil)
        |> reload()

      {:error, {:conflict, current}} ->
        socket
        |> assign(
          conflict: %{operation: operation, current: current},
          error: gettext("This shared item changed. Review before replacing it.")
        )
        |> reload()

      {:error, {:validation, message}} ->
        socket |> assign(error: MoneyTrackWeb.Language.message(message)) |> reload()

      _ ->
        socket
        |> assign(error: gettext("This item is unavailable or its fields need review."))
        |> reload()
    end
  end

  defp reload(socket),
    do:
      assign(socket,
        sharing: Sharing.snapshot(socket.assigns.current_user),
        personal: Ledger.personal_snapshot(socket.assigns.current_user)
      )

  defp start_edit(socket, nil),
    do: assign(BookingForm.cancel_rates(socket), editing: nil, edit_form: nil)

  defp start_edit(socket, e) do
    assign(BookingForm.cancel_rates(socket),
      editing: e["entityID"],
      edit_form: BookingForm.shared(e)
    )
  end

  defp op(kind, p, revision, action \\ "upsert"),
    do: %{
      "operationID" => Ecto.UUID.generate(),
      "entity" => kind,
      "entityID" => p["id"],
      "payload" => p,
      "expectedRevision" => revision,
      "action" => action
    }

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        balances: assigns.sharing.balances,
        personal_options:
          Enum.reject(assigns.personal.expenses, fn e ->
            e.kind == "income" || Enum.any?(assigns.sharing.expenses, &(&1["entityID"] == e.id))
          end)
          |> Enum.map(
            &{if(&1.description == "", do: money(&1.amount), else: &1.description), &1.id}
          )
      )

    ~H"""
    <Layouts.app flash={@flash} current_scope={%{user: @current_user}}>
      <.link navigate={~p"/"} class="link">{gettext("Budget")}</.link>
      <h1 class="text-2xl font-semibold">{gettext("Shared")}</h1>
      <p :if={@error} id="sharing-error" role="alert" class="text-error">{@error}</p>
      <section :if={@conflict} id="sharing-conflict" class="card border border-warning p-4">
        <p>
          {gettext("Server version")}: {if @conflict.current["deleted"],
            do: gettext("Deleted"),
            else:
              change_text(
                Map.take(
                  @conflict.current["payload"],
                  ~w(amount description creatorSplit paidByCreator)
                ),
                @conflict.current["payload"]
              )}
        </p>
        <button phx-click="use_server" class="btn">{gettext("Use Server Version")}</button>
        <button :if={!@conflict.current["deleted"]} phx-click="keep_local" class="btn">{gettext(
          "Keep My Changes"
        )}</button>
      </section>
      <section :if={@sharing.invitations != []} class="space-y-3">
        <h2 class="text-xl font-semibold">{gettext("Invitations")}</h2>
        <div
          :for={e <- @sharing.invitations}
          id={"invitation-#{e["entityID"]}"}
          class="card border p-4"
        >
          <p>
            {gettext("%{person} invited you. Accept once for current and future shared expenses.",
              person: e["payload"]["senderName"]
            )}
          </p>
          <button
            phx-click="accept"
            phx-value-id={e["entityID"]}
            phx-value-revision={e["revision"]}
            class="btn"
            phx-disable-with={gettext("Accepting…")}
          >{gettext("Accept Invitation")}</button>
        </div>
      </section>
      <section class="space-y-3">
        <h2 class="text-xl font-semibold">{gettext("People")}</h2>
        <div
          :for={c <- @sharing.connections}
          id={"person-#{c["id"]}"}
          class="card border p-4 space-y-2"
        >
          <.link patch={~p"/shared?#{%{person: c["id"]}}"}>{c["otherName"]}</.link>
          <p class={color(@balances[c["id"]])}>{balance_label(@balances[c["id"]])}</p>
          <button
            phx-click="settle"
            phx-value-id={c["id"]}
            disabled={@balances[c["id"]] == 0}
            class="btn"
          >{gettext("Settle Up")}</button>
        </div>
      </section>
      <.repayment_form :if={@repayment_form} repayment_form={@repayment_form} />
      <section class="card border p-4">
        <h2 class="text-xl font-semibold">{gettext("Share a Saved Expense")}</h2>
        <.share_form share_form={@share_form} sharing={@sharing} personal_options={@personal_options} />
      </section>
      <.shared_edit_form
        :if={@edit_form}
        edit_form={@edit_form}
        waiting_for_rates={@waiting_for_rates}
      />
      <.shared_expense_card
        :for={e <- @sharing.expenses}
        :if={is_nil(@person) || e["payload"]["connection"]["id"] == @person}
        expense={e}
        personal={@personal}
        balances={@balances}
      />
      <section :if={@sharing.repayments != []} class="space-y-3">
        <h2 class="text-xl font-semibold">{gettext("Repayments")}</h2>
        <p
          :for={r <- @sharing.repayments}
          :if={is_nil(@person) || r["payload"]["connectionID"] == @person}
        >
          {if r["payload"]["payerID"] == @current_user.id,
            do: gettext("You paid %{person}", person: r["payload"]["connection"]["otherName"]),
            else: gettext("%{person} paid you", person: r["payload"]["connection"]["otherName"])} {money(
            r["payload"]["amount"]
          )} · {displayed_day(r["payload"]["day"])} · {gettext("Recorded by %{person}",
            person: r["payload"]["actorName"]
          )}
        </p>
      </section>
    </Layouts.app>
    """
  end
end
