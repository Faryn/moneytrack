defmodule MoneyTrack.Ledger.Queries do
  @moduledoc "Owner-scoped ledger read models for full sync and focused website views."
  import Ecto.Query
  alias MoneyTrack.Repo
  alias MoneyTrack.Ledger.{Category, YearBudget, BudgetPlan, Expense}

  def snapshot(user), do: load(user, nil, true)
  def budget_snapshot(user, year), do: load(user, year, true)
  def personal_snapshot(user), do: load(user, nil, false)

  def personal_expense(user, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        Repo.one(
          from e in Expense, where: e.id == ^id and e.user_id == ^user.id and is_nil(e.deleted_at)
        )

      :error ->
        nil
    end
  end

  def category_snapshot(user) do
    {:ok, result} = Repo.transaction(fn -> metadata(user) end)
    result
  end

  defp load(user, year, shared?) do
    {:ok, result} =
      Repo.transaction(fn ->
        query =
          from e in Expense,
            where: e.user_id == ^user.id and is_nil(e.deleted_at),
            order_by: [desc: e.expense_date, desc: e.inserted_at]

        query =
          if year,
            do:
              where(
                query,
                [e],
                e.expense_date >= ^Date.new!(year, 1, 1) and
                  e.expense_date <= ^Date.new!(year, 12, 31)
              ),
            else: query

        expenses = Repo.all(query)

        expenses =
          if shared?,
            do: expenses ++ MoneyTrack.Sharing.ReadModel.projected_expenses(user, year),
            else: expenses

        Map.put(metadata(user), :expenses, expenses)
      end)

    result
  end

  defp metadata(user) do
    %{
      categories:
        Repo.all(
          from c in Category,
            where: c.user_id == ^user.id and not c.archived,
            order_by: c.name_key
        ),
      plans: Repo.all(from p in BudgetPlan, where: p.user_id == ^user.id),
      budgets: Repo.all(from b in YearBudget, where: b.user_id == ^user.id)
    }
  end
end
