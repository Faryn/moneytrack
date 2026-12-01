defmodule MoneyTrack.Repo.Migrations.AddPushPreviewKey do
  use Ecto.Migration

  def change do
    alter table(:push_registrations) do
      add :preview_key, :binary
    end
  end
end
