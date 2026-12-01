defmodule MoneyTrack.Sharing.ReadModel do
  @moduledoc "Owner-scoped sharing queries and batched wire projections. Never mutates records."
  import Ecto.Query
  alias MoneyTrack.{Repo, Ledger, SharedMath}
  alias MoneyTrack.Accounts.{User, VerifiedEmail}
  alias MoneyTrack.Ledger.{Expense, Category, YearBudget}
  alias MoneyTrack.Sharing.{Assignment, Connection, History, Repayment, SharedExpense}

  def connections(user) do
    Repo.all(
      from c in Connection,
        join: peer in User,
        on:
          (c.user_low == ^user.id and peer.id == c.user_high) or
            (c.user_high == ^user.id and peer.id == c.user_low),
        select: %{"id" => c.id, "otherID" => peer.id, "otherName" => peer.username}
    )
  end

  def snapshot(user) do
    Repo.transaction(fn ->
      expenses =
        Repo.all(
          from e in SharedExpense,
            where: e.creator_id == ^user.id or e.recipient_id == ^user.id
        )

      email = Repo.get_by(VerifiedEmail, user_id: user.id)

      invitations =
        if email do
          Repo.all(
            from e in SharedExpense,
              where:
                e.recipient_email == ^email.address and e.status == "pending" and
                  is_nil(e.deleted_at) and e.creator_id != ^user.id
          )
        else
          []
        end

      connections = connections(user)
      ids = Enum.map(connections, & &1["id"])
      repayments = Repo.all(from r in Repayment, where: r.connection_id in ^ids)

      balances =
        Map.new(ids, fn id ->
          spending =
            expenses
            |> Enum.filter(
              &(&1.connection_id == id and &1.status == "accepted" and is_nil(&1.deleted_at))
            )
            |> Enum.map(&amounts(user, &1))

          payments =
            repayments
            |> Enum.filter(&(&1.connection_id == id))
            |> Enum.map(&%{"amount" => &1.amount, "paidByUser" => &1.payer_id == user.id})

          {id, SharedMath.summarize(spending, payments)["balance"]}
        end)

      %{
        expenses: expense_envelopes(user, expenses),
        invitations: invitation_envelopes(invitations),
        connections: connections,
        repayments: repayment_envelopes(user, repayments, connections),
        balances: balances
      }
    end)
    |> then(fn {:ok, snapshot} -> snapshot end)
  end

  def expense_envelopes(_user, []), do: []

  def expense_envelopes(user, expenses) do
    unless Enum.all?(
             expenses,
             &(&1.creator_id == user.id or
                 (&1.status == "accepted" and &1.recipient_id == user.id))
           ),
           do: Repo.rollback(:not_found)

    ids = Enum.map(expenses, & &1.id)

    assignments =
      Repo.all(from a in Assignment, where: a.user_id == ^user.id and a.expense_id in ^ids)
      |> Map.new(&{&1.expense_id, &1})

    category_ids = assignments |> Map.values() |> Enum.map(& &1.category_id)

    categories =
      Repo.all(from c in Category, where: c.user_id == ^user.id and c.id in ^category_ids)
      |> Map.new(&{&1.id, &1})

    years = Enum.map(expenses, & &1.expense_date.year) |> Enum.uniq()

    budgets =
      Repo.all(
        from b in YearBudget,
          where: b.user_id == ^user.id and b.category_id in ^category_ids and b.year in ^years
      )
      |> Map.new(&{{&1.category_id, &1.year}, &1})

    history =
      Repo.all(
        from h in History,
          where: h.expense_id in ^ids,
          order_by: [asc: h.inserted_at, asc: h.revision]
      )

    users =
      usernames(
        Enum.flat_map(expenses, &[&1.creator_id, &1.recipient_id]) ++
          Enum.map(history, & &1.actor_id)
      )

    history = Enum.group_by(history, & &1.expense_id)
    connection_ids = Enum.map(expenses, & &1.connection_id) |> Enum.reject(&is_nil/1)

    connections =
      Repo.all(
        from c in Connection,
          where: c.id in ^connection_ids and (c.user_low == ^user.id or c.user_high == ^user.id)
      )
      |> Map.new(&{&1.id, &1})

    Enum.map(expenses, fn e ->
      assignment = Map.fetch!(assignments, e.id)
      category = Map.fetch!(categories, assignment.category_id)
      annual = budgets[{category.id, e.expense_date.year}]

      payload =
        Map.merge(common(e), %{
          "id" => e.id,
          "viewerID" => user.id,
          "creatorID" => e.creator_id,
          "recipientID" => e.recipient_id,
          "creatorName" => Map.fetch!(users, e.creator_id),
          "recipientName" => if(e.recipient_id, do: Map.fetch!(users, e.recipient_id)),
          "recipientEmail" => e.recipient_email,
          "status" => e.status,
          "deleted" => e.deleted_at != nil,
          "createdAt" => iso(e.client_created_at),
          "categoryID" => assignment.category_id,
          "assignmentRevision" => assignment.revision,
          "revision" => e.revision,
          "connection" =>
            if(e.connection_id,
              do: connection_value(user, Map.fetch!(connections, e.connection_id), users)
            ),
          "bootstrapRecords" =>
            Enum.map(Enum.reject([category, annual], &is_nil/1), &Ledger.envelope/1),
          "history" =>
            Enum.map(Map.get(history, e.id, []), fn h ->
              %{
                "id" => h.id,
                "actorName" => Map.fetch!(users, h.actor_id),
                "action" => h.action,
                "at" => iso(h.inserted_at),
                "changes" => h.changes
              }
            end)
        })

      record("shared_expense", e.id, e.revision, e.deleted_at != nil, payload)
    end)
  end

  def invitation_envelopes(expenses) do
    users = usernames(Enum.map(expenses, & &1.creator_id))

    Enum.map(expenses, fn e ->
      record(
        "sharing_invitation",
        e.id,
        e.revision,
        e.status != "pending" or e.deleted_at != nil,
        %{
          "id" => e.id,
          "senderName" => Map.fetch!(users, e.creator_id),
          "email" => e.recipient_email,
          "createdAt" => iso(e.client_created_at)
        }
      )
    end)
  end

  def repayment_envelopes(user, repayments, connections) do
    connections = Map.new(connections, &{&1["id"], &1})
    users = usernames(Enum.map(repayments, & &1.actor_id))

    Enum.map(repayments, fn r ->
      record("repayment", r.id, r.revision, false, %{
        "id" => r.id,
        "viewerID" => user.id,
        "connectionID" => r.connection_id,
        "payerID" => r.payer_id,
        "recipientID" => r.recipient_id,
        "amount" => r.amount,
        "day" => day(r.repayment_date),
        "createdAt" => iso(r.client_created_at),
        "actorName" => Map.fetch!(users, r.actor_id),
        "connection" => Map.fetch!(connections, r.connection_id)
      })
    end)
  end

  def projected_expenses(user, year \\ nil) do
    query =
      from e in SharedExpense,
        left_join: a in Assignment,
        on: a.expense_id == e.id and a.user_id == ^user.id,
        where: (e.creator_id == ^user.id or e.recipient_id == ^user.id) and is_nil(e.deleted_at),
        select: {e, a.category_id}

    query =
      if year,
        do:
          where(
            query,
            [e, _],
            e.expense_date >= ^Date.new!(year, 1, 1) and
              e.expense_date <= ^Date.new!(year, 12, 31)
          ),
        else: query

    Repo.all(query)
    |> Enum.map(fn {e, category_id} ->
      # An incomplete private projection must fail rather than understate spending.
      if is_nil(category_id), do: raise(Ecto.NoResultsError, queryable: Assignment)

      %Expense{
        id: e.id,
        user_id: user.id,
        category_id: category_id,
        amount: e.amount,
        personal_share: amounts(user, e)["personalShare"],
        description: e.description,
        expense_date: e.expense_date,
        client_created_at: e.client_created_at,
        inserted_at: e.inserted_at,
        revision: e.revision,
        conversion: e.conversion,
        currency: "EUR"
      }
    end)
  end

  def common(e),
    do: %{
      "conversion" => e.conversion,
      "amount" => e.amount,
      "description" => e.description,
      "day" => day(e.expense_date),
      "paidByCreator" => e.paid_by_creator,
      "creatorSplit" => e.creator_split
    }

  defp usernames(ids),
    do:
      Repo.all(
        from u in User,
          where: u.id in ^Enum.uniq(Enum.reject(ids, &is_nil/1)),
          select: {u.id, u.username}
      )
      |> Map.new()

  defp connection_value(user, c, users) do
    peer = if c.user_low == user.id, do: c.user_high, else: c.user_low
    %{"id" => c.id, "otherID" => peer, "otherName" => Map.fetch!(users, peer)}
  end

  defp amounts(user, e) do
    creator = user.id == e.creator_id

    split =
      if creator,
        do: e.creator_split,
        else: %{"all" => "none", "none" => "all", "half" => "half"}[e.creator_split]

    SharedMath.calculate(e.amount, split, e.paid_by_creator == creator)
  end

  defp record(kind, id, revision, deleted, payload),
    do: %{
      "entity" => kind,
      "entityID" => id,
      "revision" => revision,
      "deleted" => deleted,
      "payload" => payload
    }

  defp day(date), do: %{"year" => date.year, "month" => date.month, "day" => date.day}
  defp iso(date), do: date |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
