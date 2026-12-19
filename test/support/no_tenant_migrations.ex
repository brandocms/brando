defmodule Brando.Test.NoTenantMigrations do
  @moduledoc false
  @behaviour Brando.Environments.Migrator

  @impl true
  def migrate(_site, _environment), do: {:ok, []}
end
