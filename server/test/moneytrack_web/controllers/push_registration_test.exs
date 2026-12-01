defmodule MoneyTrackWeb.PushRegistrationTest do
  use MoneyTrackWeb.ConnCase
  import Ecto.Query
  import MoneyTrack.Fixtures
  alias MoneyTrack.{Accounts, APNS, Ledger, PushNotifications, Repo}
  alias MoneyTrack.Accounts.VerifiedEmail
  alias MoneyTrack.PushNotifications.{Job, Registration}
  alias MoneyTrack.Sharing.{Connection, Repayment}

  setup do
    previous = Application.get_env(:moneytrack, :push_registration_enabled)
    Application.put_env(:moneytrack, :push_registration_enabled, true)
    on_exit(fn -> Application.put_env(:moneytrack, :push_registration_enabled, previous) end)
  end

  test "validates device registration and removes it with the session", %{conn: conn} do
    owner = user()
    {:ok, token, session} = Accounts.create_session(owner, "device", "phone")
    {:ok, browser, _} = Accounts.create_session(owner, "browser", "browser")
    path = "/api/v1/account/push-registration"

    assert put(conn, path, registration("aa11")).status == 401
    assert authorize(conn, browser) |> put(path, registration("aa11")) |> response(401)
    assert authorize(conn, token) |> put(path, registration("raw token")) |> response(422)

    assert authorize(conn, token)
           |> put(path, Map.put(registration("aa11"), :previewKey, "invalid"))
           |> response(422)

    assert authorize(conn, token) |> put(path, registration("aa11")) |> response(204) == ""
    assert authorize(conn, token) |> put(path, registration("bb22")) |> response(204) == ""
    assert Repo.get!(Registration, session.id).device_token == "bb22"
    assert authorize(conn, token) |> delete("/api/v1/session") |> response(204) == ""
    refute Repo.get(Registration, session.id)
  end

  test "queues only the intended recipient after commit and encrypts event details",
       %{conn: conn} do
    owner = user()
    peer = user()
    bystander = user()
    install(conn, owner, "aa11")
    preview_key = :crypto.strong_rand_bytes(32)
    peer_session = install(conn, peer, "bb22", preview_key)
    install(conn, bystander, "cc33")

    email = "#{peer.username}@example.invalid"

    Repo.insert!(%VerifiedEmail{
      user_id: peer.id,
      address: email,
      verified_at: DateTime.utc_now()
    })

    {category, _} = category(owner)

    {:ok, source} =
      Ledger.apply_operation(owner, operation("expense", expense(category["entityID"])))

    expense_id = source["entityID"]

    invite =
      operation("shared_expense", %{
        "id" => expense_id,
        "command" => "share",
        "recipientEmail" => email,
        "sourceRevision" => 1,
        "paidByCreator" => true,
        "creatorSplit" => "half"
      })

    assert {:ok, _} = Ledger.apply_operation(owner, invite)
    assert {:ok, _} = Ledger.apply_operation(owner, invite)
    assert [%Job{kind: "invitation", session_id: id, target_id: ^expense_id}] = Repo.all(Job)
    assert id == peer_session.id

    assert :ok =
             PushNotifications.deliver_pending(fn environment, token, _id, _expiry, payload ->
               assert {environment, token} == {"production", "bb22"}

               assert Map.delete(payload, "preview") == %{
                        "aps" => %{
                          "mutable-content" => 1,
                          "alert" => %{
                            "title" => "Spendie",
                            "loc-key" => "push.sharing.invitation"
                          }
                        },
                        "type" => "invitation",
                        "targetID" => expense_id
                      }

               assert preview_details(payload, preview_key) == %{"actor" => owner.username}
               send(self(), :sent_invitation)
               :ok
             end)

    assert_received :sent_invitation
    assert Repo.all(Job) == []

    accept = operation("shared_expense", %{"id" => expense_id, "command" => "accept"}, 1)
    assert {:ok, accepted} = Ledger.apply_operation(peer, accept)
    connection_id = accepted["payload"]["connection"]["id"]
    assert Repo.all(Job) == []

    create = operation("expense", expense(category["entityID"]))

    assert {:error, :cancel_test} =
             Repo.transaction(fn ->
               assert {:ok, _} = Ledger.create_shared_expense(owner, create, peer.id)
               Repo.rollback(:cancel_test)
             end)

    assert Repo.all(Job) == []

    assert {:ok, _} = Ledger.create_shared_expense(owner, create, peer.id)
    assert {:ok, _} = Ledger.create_shared_expense(owner, create, peer.id)

    repay =
      operation("repayment", %{
        "id" => Ecto.UUID.generate(),
        "payerID" => peer.id,
        "connectionID" => connection_id,
        "amount" => 1500,
        "balanceAtConfirmation" => 7800,
        "day" => %{"year" => 2026, "month" => 1, "day" => 16},
        "createdAt" => "2026-01-16T12:00:00Z"
      })

    assert {:ok, _} = Ledger.apply_operation(owner, repay)
    assert {:ok, _} = Ledger.apply_operation(owner, repay)
    jobs = Repo.all(from j in Job, order_by: j.kind)

    assert Enum.map(jobs, &{&1.session_id, &1.kind}) == [
             {peer_session.id, "repayment"},
             {peer_session.id, "shared_expense"}
           ]

    assert :ok =
             PushNotifications.deliver_pending(fn _, _, id, _, payload ->
               assert payload["aps"]["mutable-content"] == 1

               assert {payload["type"], preview_details(payload, preview_key)} in [
                        {"repayment", %{"actor" => owner.username, "amount" => 1500}},
                        {"shared_expense", %{"actor" => owner.username, "amount" => 7800}}
                      ]

               send(self(), {:retried, id})
               {:retry, 120}
             end)

    assert Repo.aggregate(Job, :count) == 2

    for job <- jobs do
      id = job.id
      assert_received {:retried, ^id}
    end

    Repo.update_all(Job, set: [available_at: DateTime.utc_now()])
    PushNotifications.deliver_pending(fn _, _, _, _, _ -> {:invalid_token, nil} end)
    assert Repo.all(Job) == []
    refute Repo.get(Registration, peer_session.id)
  end

  test "transfers a device registration at sign-in and removes pending jobs on opt-out", %{
    conn: conn
  } do
    {:ok, first_token, first} = Accounts.create_session(user(), "device", "test")
    path = "/api/v1/account/push-registration"
    assert authorize(conn, first_token) |> put(path, registration("aa11")) |> response(204) == ""
    PushNotifications.enqueue(first.user_id, "repayment", Ecto.UUID.generate())
    assert Repo.aggregate(Job, :count) == 1
    second_user = user()
    {:ok, token, session} = Accounts.create_session(second_user, "device", "test")
    assert authorize(conn, token) |> put(path, registration("aa11")) |> response(204) == ""
    assert authorize(conn, first_token) |> put(path, registration("aa11")) |> response(401)
    refute Repo.get(Registration, first.id)
    assert Repo.all(Job) == []

    PushNotifications.enqueue(second_user.id, "repayment", Ecto.UUID.generate())
    assert Repo.aggregate(Job, :count) == 1
    assert authorize(conn, token) |> delete(path) |> response(204) == ""
    assert Repo.all(Job) == []
    refute Repo.get(Registration, session.id)
  end

  test "sends a signed APNs alert and defers Apple server failures without losing the job", %{
    conn: conn
  } do
    user = user()
    install(conn, user, "bc44")
    payer = user()
    [low, high] = Enum.sort([user.id, payer.id])
    connection = Repo.insert!(%Connection{user_low: low, user_high: high})

    repayment =
      Repo.insert!(%Repayment{
        connection_id: connection.id,
        payer_id: payer.id,
        recipient_id: user.id,
        actor_id: payer.id,
        amount: 501,
        repayment_date: ~D[2026-01-15],
        client_created_at: ~U[2026-01-15 12:00:00Z]
      })

    PushNotifications.enqueue(user.id, "repayment", repayment.id)
    job = Repo.one!(Job)
    expiry = job.expires_at |> DateTime.to_unix() |> Integer.to_string()
    key = JOSE.JWK.generate_key({:ec, "P-256"})
    public_key = JOSE.JWK.to_public(key)

    config = [
      key_id: "EXAMPLE123",
      team_id: "TEAM000123",
      topic: "app.example.spendie",
      environment: "production"
    ]

    options = Req.default_options()
    on_exit(fn -> Req.default_options(options) end)
    parent = self()

    Req.default_options(
      Keyword.put(options, :plug, fn conn ->
        [header] = get_req_header(conn, "authorization")
        <<"bearer ", provider_token::binary>> = header
        assert {true, jwt, _} = JOSE.JWT.verify_strict(public_key, ["ES256"], provider_token)
        assert jwt.fields["iss"] == "TEAM000123"
        assert is_integer(jwt.fields["iat"])
        assert conn.method == "POST"
        assert conn.host == "api.push.apple.com"
        assert conn.request_path == "/3/device/bc44"
        assert get_req_header(conn, "apns-topic") == ["app.example.spendie"]
        assert get_req_header(conn, "apns-id") == [job.id]
        assert get_req_header(conn, "apns-collapse-id") == [job.id]
        assert get_req_header(conn, "apns-expiration") == [expiry]
        assert get_req_header(conn, "apns-push-type") == ["alert"]
        assert {:ok, body, _} = read_body(conn)

        assert Jason.decode!(body) == %{
                 "aps" => %{
                   "alert" => %{"title" => "Spendie", "loc-key" => "push.sharing.repayment"}
                 },
                 "type" => "repayment",
                 "targetID" => repayment.id
               }

        send(parent, :received_apns_request)
        send_resp(conn, 503, "")
      end)
    )

    assert {:noreply, %{authorization: authorization}} =
             APNS.handle_info(:poll, %{key: key, config: config, authorization: nil})

    assert_received :received_apns_request

    assert APNS.authorization(authorization, key, config, authorization.issued_at + 60) ==
             authorization

    assert APNS.authorization(authorization, key, config, authorization.issued_at + 3000) !=
             authorization

    scheduled = Repo.get!(Job, job.id)
    assert scheduled.attempts == 1
    assert DateTime.diff(scheduled.available_at, DateTime.utc_now(), :second) >= 895
  end

  defp install(conn, user, device_token, preview_key \\ nil) do
    {:ok, token, session} = Accounts.create_session(user, "device", "test")
    params = registration(device_token)

    params =
      if preview_key, do: Map.put(params, :previewKey, Base.encode64(preview_key)), else: params

    assert authorize(conn, token)
           |> put("/api/v1/account/push-registration", params)
           |> response(204) == ""

    session
  end

  defp preview_details(payload, key) do
    <<nonce::binary-size(12), combined::binary>> = Base.decode64!(payload["preview"])
    size = byte_size(combined) - 16
    <<ciphertext::binary-size(^size), tag::binary-size(16)>> = combined
    refute Map.has_key?(payload, "actor")
    refute Map.has_key?(payload, "amount")
    assert Map.keys(payload["aps"]["alert"]) |> Enum.sort() == ["loc-key", "title"]
    associated_data = "spendie-preview:v1:#{payload["type"]}:#{payload["targetID"]}"

    :crypto.crypto_one_time_aead(
      :aes_256_gcm,
      key,
      nonce,
      ciphertext,
      associated_data,
      tag,
      false
    )
    |> Jason.decode!()
  end

  defp authorize(conn, token), do: put_req_header(conn, "authorization", "Bearer " <> token)

  defp registration(token), do: %{deviceToken: token, environment: "production"}
end
