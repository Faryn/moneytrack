defmodule MoneyTrack.ReadModelTest do
  use MoneyTrack.DataCase
  import MoneyTrack.Fixtures
  alias MoneyTrack.{Ledger, Sharing}

  setup do
    owner = user()
    peer = user()
    outsider = user()
    {category, _} = category(owner, "Private owner category")
    [low, high] = Enum.sort([owner.id, peer.id])
    connection = Repo.insert!(%Sharing.Connection{user_low: low, user_high: high})

    %{
      owner: owner,
      peer: peer,
      outsider: outsider,
      category: category["entityID"],
      connection: connection
    }
  end

  test "focused ledgers retain year boundaries and owner privacy", ctx do
    personal = insert_personal(ctx.owner, ctx.category, 2026)
    old_personal = insert_personal(ctx.owner, ctx.category, 2025)
    shared = insert_shared(ctx, 2026)
    old_shared = insert_shared(ctx, 2025)
    {private, _} = category(ctx.outsider, "Outsider secret")
    insert_personal(ctx.outsider, private["entityID"], 2026)

    current = Ledger.budget_snapshot(ctx.owner, 2026)
    assert MapSet.new(Enum.map(current.expenses, & &1.id)) == MapSet.new([personal, shared])
    assert Enum.find(current.expenses, &(&1.id == shared)).personal_share == 251
    assert Enum.map(current.categories, & &1.id) == [ctx.category]
    assert Ledger.personal_expense(ctx.owner, old_personal).id == old_personal
    assert Ledger.personal_expense(ctx.outsider, old_personal) == nil
    assert Ledger.personal_expense(ctx.owner, "invalid-id") == nil

    personal_only = Ledger.personal_snapshot(ctx.owner)

    assert MapSet.new(Enum.map(personal_only.expenses, & &1.id)) ==
             MapSet.new([personal, old_personal])

    assert Enum.any?(Ledger.snapshot(ctx.owner).expenses, &(&1.id == old_shared))
    assert Ledger.budget_snapshot(ctx.outsider, 2025).expenses == []

    {metadata, queries} = queries(fn -> Ledger.category_snapshot(ctx.owner) end)
    refute Map.has_key?(metadata, :expenses)
    refute Enum.any?(queries, &String.contains?(&1, "expenses"))
    refute Jason.encode!(Sharing.snapshot(ctx.peer)) =~ "Private owner category"
    assert Sharing.snapshot(ctx.outsider).expenses == []
  end

  test "connections and shared history reads stay bounded as expenses grow", ctx do
    first = insert_shared(ctx, 2026)
    {initial, initial_queries} = queries(fn -> Sharing.snapshot(ctx.owner) end)
    assert length(initial.expenses) == 1
    assert initial_queries != []
    assert hd(initial.expenses)["entityID"] == first
    assert length(hd(initial.expenses)["payload"]["history"]) > 0

    for _ <- 1..8, do: insert_shared(ctx, 2026)
    {expanded, expanded_queries} = queries(fn -> Sharing.snapshot(ctx.owner) end)
    assert length(expanded.expenses) == 9
    assert length(expanded_queries) == length(initial_queries)
    assert expanded.balances[ctx.connection.id] == 9 * 250
    assert Enum.find(expanded.expenses, &(&1["entityID"] == first)) == hd(initial.expenses)

    {connections, connection_queries} = queries(fn -> Sharing.connections(ctx.owner) end)

    assert connections == [
             %{
               "id" => ctx.connection.id,
               "otherID" => ctx.peer.id,
               "otherName" => ctx.peer.username
             }
           ]

    assert length(connection_queries) == 1
    refute hd(connection_queries) =~ "shared_expenses"
    refute hd(connection_queries) =~ "sharing_history"
  end

  test "a missing shared assignment cannot silently reduce a budget", ctx do
    id = insert_shared(ctx, 2026)

    Repo.delete_all(
      from a in Sharing.Assignment, where: a.expense_id == ^id and a.user_id == ^ctx.owner.id
    )

    assert_raise Ecto.NoResultsError, fn -> Ledger.budget_snapshot(ctx.owner, 2026) end
  end

  defp insert_personal(owner, category, year) do
    payload =
      Map.put(expense(category, 501), "day", %{"year" => year, "month" => 12, "day" => 31})

    {:ok, record} = Ledger.apply_operation(owner, operation("expense", payload))
    record["entityID"]
  end

  defp insert_shared(ctx, year) do
    payload =
      Map.put(expense(ctx.category, 501), "day", %{"year" => year, "month" => 1, "day" => 1})

    {:ok, record} =
      Ledger.create_shared_expense(ctx.owner, operation("expense", payload), ctx.peer.id)

    record["entityID"]
  end

  def collect_query(_event, _measurements, metadata, {pid, ref}) do
    if self() == pid and String.starts_with?(metadata.query, "SELECT"),
      do: send(pid, {ref, metadata.query})
  end

  defp queries(work) do
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:money_track, :repo, :query],
        &__MODULE__.collect_query/4,
        {self(), ref}
      )

    try do
      result = work.()
      {result, drain_queries(ref)}
    after
      :telemetry.detach(ref)
    end
  end

  defp drain_queries(ref) do
    receive do
      {^ref, query} -> [query | drain_queries(ref)]
    after
      0 -> []
    end
  end
end
