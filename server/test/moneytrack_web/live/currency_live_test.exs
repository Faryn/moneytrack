defmodule MoneyTrackWeb.CurrencyLiveTest do
  use MoneyTrackWeb.ConnCase
  import Phoenix.LiveViewTest
  import MoneyTrack.Fixtures

  test "website converts a foreign amount and keeps its rate when editing text", %{conn: conn} do
    key = {MoneyTrack.Currency, :rates}

    :persistent_term.put(key, %{
      date: "2026-11-03",
      rates: %{"JPY" => "150"},
      fetched: System.monotonic_time(:second)
    })

    on_exit(fn -> :persistent_term.erase(key) end)
    user = user()
    {category, _} = category(user)
    {:ok, token, _} = MoneyTrack.Accounts.create_session(user, "browser", "Test browser")
    {:ok, view, _} = live(init_test_session(conn, %{session_token: token}), "/?month=2026-11")

    view
    |> form("#expense-form",
      expense: %{
        amount: "1000",
        currency: "JPY",
        description: "Sushi",
        categoryID: category["entityID"],
        day: "2026-11-04"
      }
    )
    |> render_submit()

    [expense] = MoneyTrack.Ledger.snapshot(user).expenses
    assert expense.amount == 667
    assert expense.conversion["originalAmount"] == 1000
    assert expense.conversion["rate"] == "150"
    assert has_element?(view, "#expense-#{expense.id} details", "1000 JPY")
    view |> element("#expense-#{expense.id} button", "Edit") |> render_click()

    :persistent_term.put(key, %{
      date: "2026-11-04",
      rates: %{"JPY" => "200"},
      fetched: System.monotonic_time(:second)
    })

    render_patch(view, "/?month=2027-01")
    view |> form("#expense-form", expense: %{description: "Lunch"}) |> render_submit()
    [edited] = MoneyTrack.Ledger.snapshot(user).expenses
    assert edited.amount == 667
    assert edited.conversion == expense.conversion
    render_patch(view, "/?month=2026-11")
    view |> element("#expense-#{expense.id} button", "Edit") |> render_click()
    view |> form("#expense-form", expense: %{amount: "2000"}) |> render_submit()
    [changed] = MoneyTrack.Ledger.snapshot(user).expenses
    assert changed.amount == 1000
    assert changed.conversion["rate"] == "200"
  end

  test "a slow rate lookup leaves the booking form editable and only saves the current draft", %{
    conn: conn
  } do
    options = Req.default_options()
    :persistent_term.erase({MoneyTrack.Currency, :rates})

    on_exit(fn ->
      Req.default_options(options)
      :persistent_term.erase({MoneyTrack.Currency, :rates})
    end)

    caller = self()

    Req.default_options(
      Keyword.put(options, :plug, fn conn ->
        send(caller, {:rate_request, self()})

        receive do
          :send_rates ->
            Plug.Conn.send_resp(
              conn,
              200,
              "<Envelope><Cube time='2026-11-04'><Cube currency='JPY' rate='150'/></Cube></Envelope>"
            )
        after
          5_000 -> Plug.Conn.send_resp(conn, 503, "")
        end
      end)
    )

    user = user()
    {category, _} = category(user)
    {:ok, token, _} = MoneyTrack.Accounts.create_session(user, "browser", "Test browser")
    {:ok, view, _} = live(init_test_session(conn, %{session_token: token}), "/?month=2026-11")

    form_fields = %{
      amount: "1000",
      currency: "JPY",
      description: "First version",
      categoryID: category["entityID"],
      day: "2026-11-04"
    }

    view |> form("#expense-form", expense: form_fields) |> render_submit()
    assert_receive {:rate_request, old_request}, 1_000
    assert has_element?(view, "#expense-form button[type=submit][disabled]")

    current_fields = %{form_fields | description: "Edited while waiting"}
    view |> form("#expense-form", expense: current_fields) |> render_change()
    send(old_request, :send_rates)
    refute has_element?(view, "#expense-form button[type=submit][disabled]")
    assert MoneyTrack.Ledger.snapshot(user).expenses == []

    view |> form("#expense-form", expense: current_fields) |> render_submit()
    assert_receive {:rate_request, new_request}, 1_000
    send(new_request, :send_rates)
    render_async(view)

    assert [expense] = MoneyTrack.Ledger.snapshot(user).expenses
    assert expense.amount == 667
    assert expense.description == "Edited while waiting"
  end

  for {language, edit, save, private_category} <- [
        {"en", "Edit Shared Expense", "Save Shared Changes", "Your private category"},
        {"de", "Geteilte Ausgabe bearbeiten", "Gemeinsame Änderungen speichern",
         "Deine private Kategorie"}
      ] do
    @tag language: language, edit: edit, save: save, private_category: private_category
    test "shared forms preserve language and reject cancelled rate responses (#{language})",
         ctx do
      options = Req.default_options()
      :persistent_term.erase({MoneyTrack.Currency, :rates})

      on_exit(fn ->
        Req.default_options(options)
        :persistent_term.erase({MoneyTrack.Currency, :rates})
      end)

      caller = self()

      Req.default_options(
        Keyword.put(options, :plug, fn conn ->
          send(caller, {:rate_request, self()})

          receive do
            :send_rates ->
              Plug.Conn.send_resp(
                conn,
                200,
                "<Envelope><Cube time='2026-11-04'><Cube currency='JPY' rate='150'/></Cube></Envelope>"
              )
          after
            5_000 -> Plug.Conn.send_resp(conn, 503, "")
          end
        end)
      )

      owner = user()
      peer = user()
      [low, high] = Enum.sort([owner.id, peer.id])
      MoneyTrack.Repo.insert!(%MoneyTrack.Sharing.Connection{user_low: low, user_high: high})
      {category, _} = category(owner)

      {:ok, expense} =
        MoneyTrack.Ledger.create_shared_expense(
          owner,
          operation("expense", expense(category["entityID"])),
          peer.id
        )

      {:ok, token, _} = MoneyTrack.Accounts.create_session(owner, "browser", "Test browser")

      conn =
        ctx.conn
        |> put_req_header("accept-language", ctx.language)
        |> init_test_session(%{session_token: token})

      {:ok, view, _} = live(conn, "/shared")
      assert render(view) =~ ctx.private_category
      view |> element("#shared-#{expense["entityID"]} button", ctx.edit) |> render_click()
      assert has_element?(view, "#shared-edit-form button[type=submit]", ctx.save)

      fields = %{
        amount: "1000",
        currency: "JPY",
        description: "Cancelled draft",
        day: "2026-11-04"
      }

      view |> form("#shared-edit-form", shared: fields) |> render_submit()
      assert_receive {:rate_request, request}, 1_000
      assert has_element?(view, "#shared-edit-form button[type=submit][disabled]")
      view |> element("#shared-edit-form button[phx-click=cancel]") |> render_click()
      send(request, :send_rates)
      render_async(view)
      refute has_element?(view, "#shared-edit-form")
      assert hd(MoneyTrack.Ledger.snapshot(owner).expenses).amount == 7800

      view |> element("#shared-#{expense["entityID"]} button", ctx.edit) |> render_click()

      view
      |> form("#shared-edit-form", shared: %{fields | description: "Current draft"})
      |> render_submit()

      assert_receive {:rate_request, request}, 1_000
      send(request, :send_rates)
      render_async(view)
      assert [saved] = MoneyTrack.Ledger.snapshot(owner).expenses
      assert saved.amount == 667
      assert saved.personal_share == 334
      assert saved.description == "Current draft"
      assert render(view) =~ ctx.private_category
    end
  end
end
