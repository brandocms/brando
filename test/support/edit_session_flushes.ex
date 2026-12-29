defmodule Brando.Test.EditSessionFlushes do
  @moduledoc """
  Waits for the edit sessions a test's forms have joined to store their
  editors' work, and stops the ones left when the test is done: a session
  outlives its last editor until that is stored, and the test's database is
  gone by then.
  """

  alias Brando.EditSession
  alias Brando.Repo

  @doc "The unsaved work of `owner`, `%{address => value}`, once the session with `ref` has stored what it holds."
  def stored(ref, owner) do
    :ok = ref |> EditSession.whereis() |> EditSession.flush()
    stored_edits(owner)
  end

  @doc "The same without waiting for a session."
  def stored_edits(%{id: owner_id}) do
    import Ecto.Query, only: [from: 2]

    from(e in Brando.Drafts.RecoveryEdit,
      join: d in assoc(e, :draft),
      where: d.owner_id == ^owner_id and d.status == :open and not is_nil(e.value),
      select: {e.address, e.value}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Ends the sessions that `test` or a view of its own has joined."
  def stop(test) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(EditSession.Supervisor), is_pid(pid), joined_by?(pid, test) do
      monitor = Process.monitor(pid)

      receive do
        {:DOWN, ^monitor, _, _, _} -> :ok
      after
        2_000 -> Process.exit(pid, :kill)
      end
    end

    :ok
  end

  defp joined_by?(pid, test) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> test in List.wrap(dictionary[:"$callers"])
      nil -> false
    end
  end
end
