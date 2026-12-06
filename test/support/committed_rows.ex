defmodule Brando.Test.CommittedRows do
  @moduledoc """
  For a test whose processes commit outside the sandbox: `last_ids/0` before
  it starts them, and `delete_since!/1` with what it returned to remove every
  row they added.
  """

  alias Ecto.Adapters.SQL.Sandbox

  @doc "The last id of each table in `public`, by table name."
  def last_ids do
    repo = Brando.Repo.repo()

    Sandbox.unboxed_run(repo, fn ->
      "SELECT table_name FROM information_schema.columns WHERE table_schema = 'public' AND column_name = 'id' AND data_type IN ('bigint', 'integer')"
      |> repo.query!()
      |> Map.fetch!(:rows)
      |> List.flatten()
      |> Map.new(fn table -> {table, hd(hd(repo.query!(~s|SELECT coalesce(max(id), 0) FROM "#{table}"|).rows))} end)
    end)
  end

  @doc """
  Deletes every row added to `public` since `before` (`last_ids/0`), and the
  revisions of the pages added since, foreign keys aside: rows reference each
  other in every direction.
  """
  def delete_since!(before) do
    repo = Brando.Repo.repo()
    Sandbox.unboxed_run(repo, fn -> repo.transaction(fn -> delete_rows!(repo, before) end) end)
  end

  defp delete_rows!(repo, before) do
    repo.query!("SET LOCAL session_replication_role = replica")

    repo.query!("DELETE FROM revisions WHERE entry_type = $1 AND entry_id > $2", [
      to_string(Brando.Pages.Page),
      before["pages"]
    ])

    for {table, id} <- before, do: repo.query!(~s(DELETE FROM "#{table}" WHERE id > $1), [id])
  end
end
