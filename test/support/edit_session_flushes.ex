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

  @doc "The open drafts of `owner`, once the sessions of the test have stored what they hold."
  def drafts(%{id: owner_id}, test \\ self()) do
    import Ecto.Query, only: [from: 2]

    :ok = flush_all(test)

    from(d in Brando.Drafts.RecoveryDraft,
      where: d.owner_id == ^owner_id and d.status == :open,
      preload: :edits
    )
    |> Repo.all()
    |> Enum.map(fn draft -> %{draft | edits: Enum.reject(draft.edits, &is_nil(&1.value))} end)
  end

  @doc "What is in a draft, `%{address => value}`."
  def edits(draft), do: Map.new(draft.edits, &{&1.address, &1.value})

  @doc "Waits until every session of the test's has stored what it holds."
  def flush_all(test \\ self()) do
    # One that ends meanwhile has stored it first, and what is refused is stored nowhere
    for pid <- sessions(test), EditSession.flush(pid) == :error, do: true = not Process.alive?(pid) or refused?(pid)
    :ok
  end

  defp refused?(pid), do: MapSet.size(:sys.get_state(pid).recovery.refused) > 0

  defp sessions(test) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(EditSession.Supervisor),
        is_pid(pid),
        joined_by?(pid, test),
        do: pid
  end

  @doc "Ends the sessions that `test` or a view of its own has joined."
  def stop(test) do
    for pid <- sessions(test), do: await_end(pid, Process.monitor(pid), 100)
    :ok
  end

  defp await_end(pid, _monitor, 0), do: Process.exit(pid, :kill)

  defp await_end(pid, monitor, tries) do
    receive do
      {:DOWN, ^monitor, _, _, _} -> :ok
    after
      20 ->
        # It has stored their work, and waits for its last editor to come back
        with %{stop_timer: {token, _}} <- state(pid), do: send(pid, {:stop_if_idle, token})
        await_end(pid, monitor, tries - 1)
    end
  end

  defp state(pid) do
    :sys.get_state(pid, 20)
  catch
    :exit, _ -> nil
  end

  defp joined_by?(pid, test) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> test in List.wrap(dictionary[:"$callers"])
      nil -> false
    end
  end
end
