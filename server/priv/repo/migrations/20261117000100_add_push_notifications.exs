defmodule MoneyTrack.Repo.Migrations.AddPushNotifications do
  use Ecto.Migration

  def change do
    create table(:push_registrations, primary_key: false) do
      add :session_id, references(:sessions, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :device_token, :text, null: false
      add :environment, :text, null: false
      add :expires_at, :utc_datetime_usec, null: false
    end

    create unique_index(:push_registrations, [:environment, :device_token])

    create table(:push_jobs, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :session_id,
          references(:push_registrations,
            column: :session_id,
            type: :binary_id,
            on_delete: :delete_all
          ),
          null: false

      add :kind, :text, null: false
      add :target_id, :binary_id, null: false
      add :available_at, :utc_datetime_usec, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :attempts, :integer, null: false, default: 0
    end

    create unique_index(:push_jobs, [:session_id, :kind, :target_id])
    create index(:push_jobs, [:available_at])
  end
end
