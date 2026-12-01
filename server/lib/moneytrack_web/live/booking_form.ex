defmodule MoneyTrackWeb.BookingForm do
  @moduledoc "Draft construction, exact input parsing, and cancellable rate loading for booking forms."
  import Phoenix.Component, only: [assign: 2, to_form: 2]
  import Phoenix.LiveView, only: [start_async: 3, cancel_async: 2]
  alias MoneyTrack.{Currency, Ledger}

  def new_personal do
    to_form(
      %{
        "id" => Ecto.UUID.generate(),
        "operationID" => Ecto.UUID.generate(),
        "revision" => "0",
        "currency" => "EUR",
        "shareWith" => "",
        "kind" => "expense",
        "amount" => "",
        "description" => "",
        "categoryID" => "",
        "day" => Date.to_iso8601(Date.utc_today()),
        "createdAt" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      },
      as: :expense
    )
  end

  def personal(expense) do
    to_form(
      %{
        "id" => expense.id,
        "operationID" => Ecto.UUID.generate(),
        "revision" => to_string(expense.revision),
        "amount" => input_amount(expense.amount, expense.conversion),
        "currency" => currency(expense.conversion),
        "kind" => expense.kind,
        "description" => expense.description,
        "categoryID" => expense.category_id,
        "day" => Date.to_iso8601(expense.expense_date),
        "createdAt" => Ledger.envelope(expense)["payload"]["createdAt"]
      },
      as: :expense
    )
  end

  def shared(expense) do
    p = expense["payload"]
    day = p["day"]

    to_form(
      %{
        "id" => expense["entityID"],
        "revision" => to_string(expense["revision"]),
        "amount" => input_amount(p["amount"], p["conversion"]),
        "currency" => currency(p["conversion"]),
        "description" => p["description"],
        "day" => Date.new!(day["year"], day["month"], day["day"]) |> Date.to_iso8601(),
        "paidByCreator" => to_string(p["paidByCreator"]),
        "creatorSplit" => p["creatorSplit"]
      },
      as: :shared
    )
  end

  def parse(params, previous_conversion, load_rates) do
    with {:ok, date} <- Date.from_iso8601(params["day"] || ""),
         {:ok, amount, conversion} <-
           Currency.from_input(
             params["amount"],
             params["currency"],
             previous_conversion,
             load_rates
           ) do
      {:ok, date, amount, conversion}
    end
  end

  def await_rates(socket, params) do
    socket
    |> assign(waiting_for_rates: true)
    |> start_async(:expense_rates, fn -> {params, Currency.rates()} end)
  end

  def cancel_rates(%{assigns: %{waiting_for_rates: true}} = socket),
    do: socket |> cancel_async(:expense_rates) |> assign(waiting_for_rates: false)

  def cancel_rates(socket), do: socket

  def current_draft?(socket, key, params) do
    socket.assigns.waiting_for_rates &&
      case socket.assigns[key] do
        nil -> false
        form -> form.params == params
      end
  end

  defp currency(nil), do: "EUR"
  defp currency(conversion), do: conversion["originalCurrency"]

  defp input_amount(_amount, conversion) when not is_nil(conversion),
    do: Currency.original_input(conversion)

  defp input_amount(amount, nil),
    do: "#{div(amount, 100)}.#{String.pad_leading(to_string(rem(amount, 100)), 2, "0")}"
end
