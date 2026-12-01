defmodule MoneyTrackWeb.SharingPresentation do
  @moduledoc "Pure formatting shared by sharing forms and activity views."
  use Gettext, backend: MoneyTrackWeb.Gettext

  def int_value(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> 0
    end
  end

  def int_value(_), do: 0

  def day(d), do: %{"year" => d.year, "month" => d.month, "day" => d.day}

  def iso_day(d),
    do:
      "#{d["year"]}-#{String.pad_leading(to_string(d["month"]), 2, "0")}-#{String.pad_leading(to_string(d["day"]), 2, "0")}"

  def input_amount(n), do: "#{div(n, 100)}.#{String.pad_leading(to_string(rem(n, 100)), 2, "0")}"
  def money(cents), do: MoneyTrackWeb.Language.money(cents)
  def balance_label(0), do: gettext("Settled up")
  def balance_label(n) when n > 0, do: gettext("Owes you %{amount}", amount: money(n))
  def balance_label(n), do: gettext("You owe %{amount}", amount: money(-n))
  def split_label("all"), do: gettext("All")
  def split_label("half"), do: gettext("Half")
  def split_label("none"), do: gettext("None")
  def split_label(value), do: value

  def sharing_status("pending"), do: gettext("Awaiting acceptance")
  def sharing_status("accepted"), do: gettext("Accepted")
  def sharing_status(value), do: value

  def history_action("shared"), do: gettext("Shared")
  def history_action("accepted"), do: gettext("Accepted")
  def history_action("deleted"), do: gettext("Deleted")
  def history_action("edited"), do: gettext("Edited")
  def history_action(value), do: value

  def displayed_day(day) do
    case Date.from_iso8601(iso_day(day)) do
      {:ok, date} -> MoneyTrackWeb.Language.date(date)
      _ -> iso_day(day)
    end
  end

  def color(n) when n > 0, do: "text-green-700 dark:text-green-300"
  def color(n) when n < 0, do: "text-red-700 dark:text-red-300"
  def color(_), do: "text-base-content"

  def deletion_message(e, balances) do
    base =
      gettext(
        "Delete this expense? Its spending and obligation are removed; recorded repayments remain."
      )

    p = e["payload"]

    if c = p["connection"] do
      creator = p["viewerID"] == p["creatorID"]

      split = if creator, do: p["creatorSplit"], else: inverse_split(p["creatorSplit"])

      delta =
        MoneyTrack.SharedMath.calculate(p["amount"], split, p["paidByCreator"] == creator)[
          "balance"
        ]

      base <>
        " " <>
        gettext("After deletion: %{balance}.", balance: balance_label(balances[c["id"]] - delta))
    else
      base <> " " <> gettext("The pending invitation will no longer be available.")
    end
  end

  def inverse_split("all"), do: "none"
  def inverse_split("none"), do: "all"
  def inverse_split("half"), do: "half"

  def change_text(changes, p) do
    changes
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map_join(" · ", fn {key, value} ->
      case key do
        "amount" ->
          gettext("Amount: %{amount}", amount: money(value))

        "conversion" ->
          if value,
            do:
              gettext("Original: %{amount} %{currency} · ECB %{date}",
                amount: MoneyTrack.Currency.original_input(value),
                currency: value["originalCurrency"],
                date: value["rateDate"]
              ),
            else: gettext("Currency: EUR")

        "description" ->
          gettext("Description: %{description}", description: value)

        "day" ->
          gettext("Date: %{date}", date: displayed_day(value))

        "paidByCreator" ->
          gettext("Paid by: %{person}",
            person:
              if(value,
                do: p["creatorName"],
                else: p["recipientName"] || p["recipientEmail"] || gettext("Other person")
              )
          )

        "creatorSplit" ->
          gettext("Share of %{person}: %{split}",
            person: p["creatorName"],
            split: split_label(value)
          )
      end
    end)
  end
end
