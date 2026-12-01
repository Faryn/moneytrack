defmodule MoneyTrack.PushNotifications do
  @moduledoc "Session-scoped device registrations and durable sharing notifications."
  import Ecto.Query
  alias MoneyTrack.Accounts.{Session, User, VerifiedEmail}
  alias MoneyTrack.Repo
  alias MoneyTrack.Sharing.{InvitationReceipt, Repayment, SharedExpense}

  defmodule Registration do
    use Ecto.Schema

    @primary_key {:session_id, :binary_id, autogenerate: false}
    schema "push_registrations" do
      field :device_token, :string, redact: true
      field :preview_key, :binary, redact: true
      field :environment, :string
      field :expires_at, :utc_datetime_usec
    end
  end

  defmodule Job do
    use Ecto.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    schema "push_jobs" do
      field :session_id, :binary_id
      field :kind, :string
      field :target_id, :binary_id
      field :available_at, :utc_datetime_usec
      field :expires_at, :utc_datetime_usec
      field :attempts, :integer, default: 0
    end
  end

  @alert_keys %{
    "invitation" => "push.sharing.invitation",
    "shared_expense" => "push.sharing.expense",
    "repayment" => "push.sharing.repayment"
  }
  @max_attempts 5
  @registration_days 7

  def register(
        %Session{kind: "device"} = session,
        token,
        environment,
        encoded_preview_key \\ nil
      ) do
    cond do
      !enabled?() ->
        {:error, :disabled}

      !valid_registration?(token, environment) ->
        {:error, :invalid_registration}

      !MoneyTrack.APNS.accepts_environment?(environment) ->
        {:error, :disabled}

      true ->
        with {:ok, preview_key} <- decode_preview_key(encoded_preview_key) do
          save_registration(session, token, environment, preview_key)
        end
    end
  end

  defp save_registration(
         %Session{id: session_id, user_id: user_id, inserted_at: inserted_at},
         token,
         environment,
         preview_key
       ) do
    Repo.transaction(fn ->
      now = DateTime.utc_now()

      unless Repo.exists?(
               from s in Session,
                 where: s.id == ^session_id and s.user_id == ^user_id and s.expires_at > ^now
             ),
             do: Repo.rollback(:unauthorized)

      # A late request from an older login must not reclaim the active installation.
      if Repo.exists?(
           from r in Registration,
             join: s in Session,
             on: r.session_id == s.id,
             where:
               r.device_token == ^token and r.environment == ^environment and
                 s.inserted_at > ^inserted_at
         ),
         do: Repo.rollback(:unauthorized)

      Repo.delete_all(
        from r in Registration,
          where:
            r.device_token == ^token and r.environment == ^environment and
              r.session_id != ^session_id
      )

      Repo.insert!(
        %Registration{
          session_id: session_id,
          device_token: token,
          preview_key: preview_key,
          environment: environment,
          expires_at: DateTime.add(now, @registration_days, :day)
        },
        on_conflict: {:replace, [:device_token, :environment, :expires_at, :preview_key]},
        conflict_target: :session_id,
        log: false
      )

      :ok
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def unregister(%Session{id: session_id, kind: "device"}) do
    Repo.delete_all(from r in Registration, where: r.session_id == ^session_id)
    :ok
  end

  # Called inside the same transaction as the recipient's private change-feed entry.
  def enqueue(user_id, kind, target_id) when is_map_key(@alert_keys, kind) do
    if enabled?() do
      now = DateTime.utc_now()

      registrations =
        Repo.all(
          from r in Registration,
            join: s in Session,
            on: r.session_id == s.id,
            where: s.user_id == ^user_id and s.expires_at > ^now and r.expires_at > ^now,
            select: r.session_id
        )

      jobs =
        Enum.map(registrations, fn session_id ->
          %{
            id: Ecto.UUID.generate(),
            session_id: session_id,
            kind: kind,
            target_id: target_id,
            available_at: now,
            expires_at: DateTime.add(now, 1, :day),
            attempts: 0
          }
        end)

      Repo.insert_all(Job, jobs,
        on_conflict: :nothing,
        conflict_target: [:session_id, :kind, :target_id]
      )
    end

    :ok
  end

  # The caller supplies delivery.
  # Sender arguments are environment, token, job ID, expiry and payload.
  # The sender returns :ok, :discard, {:retry, seconds} or {:invalid_token, timestamp_ms}.
  def deliver_pending(sender) when is_function(sender, 5) do
    if enabled?() do
      now = DateTime.utc_now()
      Repo.delete_all(from j in Job, where: j.expires_at <= ^now or j.attempts >= @max_attempts)
      Repo.delete_all(from r in Registration, where: r.expires_at <= ^now)

      Enum.reduce_while(1..10, :ok, fn _, :ok ->
        case claim() do
          nil ->
            {:halt, :ok}

          {job, registration, user_id} ->
            deliver(job, registration, user_id, sender)
            {:cont, :ok}
        end
      end)
    end

    :ok
  end

  defp claim do
    now = DateTime.utc_now()

    {:ok, result} =
      Repo.transaction(fn ->
        case Repo.one(
               from j in Job,
                 join: r in Registration,
                 on: j.session_id == r.session_id,
                 join: s in Session,
                 on: r.session_id == s.id,
                 where:
                   j.available_at <= ^now and j.expires_at > ^now and
                     r.expires_at > ^now and s.expires_at > ^now and j.attempts < @max_attempts,
                 order_by: [asc: j.available_at],
                 limit: 1,
                 select: {j, r, s.user_id}
             ) do
          nil ->
            nil

          {job, registration, user_id} ->
            claimed =
              job
              |> Ecto.Changeset.change(
                attempts: job.attempts + 1,
                available_at: DateTime.add(now, 120, :second)
              )
              |> Repo.update!()

            {claimed, registration, user_id}
        end
      end)

    result
  end

  defp deliver(job, registration, user_id, sender) do
    result =
      if details = visible_details(job, user_id) do
        payload = %{
          "aps" => %{
            "alert" => %{"title" => "Spendie", "loc-key" => Map.fetch!(@alert_keys, job.kind)}
          },
          "type" => job.kind,
          "targetID" => job.target_id
        }

        safe_send(
          sender,
          registration,
          job,
          add_preview(payload, registration.preview_key, job, details)
        )
      else
        :discard
      end

    case result do
      {:invalid_token, timestamp} ->
        retire_registration(registration, timestamp)
        finish(job)

      {:retry, seconds} when job.attempts < @max_attempts ->
        due = DateTime.add(DateTime.utc_now(), seconds, :second)
        job_id = job.id
        Repo.update_all(from(j in Job, where: j.id == ^job_id), set: [available_at: due])

      _ ->
        finish(job)
    end
  end

  defp safe_send(sender, registration, job, payload) do
    sender.(registration.environment, registration.device_token, job.id, job.expires_at, payload)
  rescue
    _ -> {:retry, 120}
  end

  defp retire_registration(registration, timestamp) do
    %Registration{
      session_id: session_id,
      device_token: token,
      environment: environment,
      expires_at: expires_at
    } =
      registration

    registered_at =
      expires_at |> DateTime.add(-@registration_days, :day) |> DateTime.to_unix(:millisecond)

    if !is_integer(timestamp) || timestamp >= registered_at do
      Repo.delete_all(
        from r in Registration,
          where:
            r.session_id == ^session_id and r.device_token == ^token and
              r.environment == ^environment and r.expires_at == ^expires_at
      )
    end
  end

  defp finish(job), do: Repo.delete_all(from j in Job, where: j.id == ^job.id)

  defp visible_details(%Job{kind: "invitation", target_id: id}, user_id) do
    Repo.one(
      from r in InvitationReceipt,
        join: e in SharedExpense,
        on: r.expense_id == e.id,
        join: verified in VerifiedEmail,
        on: verified.user_id == r.user_id and verified.address == e.recipient_email,
        join: creator in User,
        on: creator.id == e.creator_id,
        where:
          e.id == ^id and r.user_id == ^user_id and e.status == "pending" and is_nil(e.deleted_at),
        select: %{actor: creator.username}
    )
  end

  defp visible_details(%Job{kind: "shared_expense", target_id: id}, user_id) do
    Repo.one(
      from e in SharedExpense,
        join: creator in User,
        on: creator.id == e.creator_id,
        where:
          e.id == ^id and e.status == "accepted" and is_nil(e.deleted_at) and
            e.recipient_id == ^user_id,
        select: %{actor: creator.username, amount: e.amount}
    )
  end

  defp visible_details(%Job{kind: "repayment", target_id: id}, user_id) do
    Repo.one(
      from r in Repayment,
        join: actor in User,
        on: actor.id == r.actor_id,
        where:
          r.id == ^id and r.actor_id != ^user_id and
            (r.payer_id == ^user_id or r.recipient_id == ^user_id),
        select: %{actor: actor.username, amount: r.amount}
    )
  end

  defp add_preview(payload, nil, _job, _details), do: payload

  defp add_preview(payload, key, job, details) do
    nonce = :crypto.strong_rand_bytes(12)
    associated_data = "spendie-preview:v1:#{job.kind}:#{job.target_id}"

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        key,
        nonce,
        Jason.encode!(details),
        associated_data,
        16,
        true
      )

    payload
    |> put_in(["aps", "mutable-content"], 1)
    # CryptoKit's combined representation uses nonce, ciphertext, then the authentication tag.
    |> Map.put("preview", Base.encode64(nonce <> ciphertext <> tag))
  end

  defp decode_preview_key(nil), do: {:ok, nil}

  defp decode_preview_key(value) when is_binary(value) and byte_size(value) == 44 do
    case Base.decode64(value) do
      {:ok, <<_::256>> = key} -> {:ok, key}
      _ -> {:error, :invalid_registration}
    end
  end

  defp decode_preview_key(_), do: {:error, :invalid_registration}

  defp valid_registration?(token, environment) do
    environment in ["development", "production"] and is_binary(token) and
      byte_size(token) in 2..512 and rem(byte_size(token), 2) == 0 and
      Regex.match?(~r/\A[0-9a-f]+\z/, token)
  end

  defp enabled?, do: Application.get_env(:moneytrack, :push_registration_enabled, false)
end
