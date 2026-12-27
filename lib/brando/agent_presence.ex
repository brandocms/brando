defmodule Brando.AgentPresence do
  @moduledoc """
  Recent work by agents on an entry. A short request cannot own a presence,
  so this process holds one per entry, agent and acting user for three minutes
  since their last call. Phoenix Presence groups the same key across nodes.

  Use a stable, namespaced agent id, independent of the display name. Only
  the names and the source go in the meta, never arguments or results. This
  topic is separate from the people editing, their fields and their tabs.
  """
  use GenServer

  alias Brando.Tenant.Topic

  @lifetime :timer.minutes(3)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  def topic(schema, id), do: Topic.entry("agents", schema, id)

  def touch({schema, id}, agent_id, name, source, user) do
    # Capture the environment here. Neither the server nor an outer
    # transaction's after-commit callback has the request's prefix.
    key = {topic(schema, id), "#{user.id}:#{agent_id}"}
    meta = %{name: name, source: source, actor: user.name}
    Brando.Repo.after_commit(fn -> GenServer.cast(__MODULE__, {:touch, key, meta}) end)
  end

  def list(schema, id) do
    with_tracker(fn -> Brando.presence().list(topic(schema, id)) end)
    |> Enum.sort()
    |> Enum.map(fn {_key, %{metas: [meta | _]}} -> meta end)
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_cast({:touch, {topic, id} = key, meta}, state) do
    {old_timer, old_meta} = Map.get(state, key, {nil, nil})
    if old_timer, do: Process.cancel_timer(old_timer)

    # A shard links to this process. Losing it can drop all our avatars
    # and timers. Each new touch tracks its key again, with no diff when
    # it is already there and the names haven't changed.
    with_tracker(fn ->
      case Brando.presence().track(self(), topic, id, meta) do
        {:error, {:already_tracked, _, _, _}} when old_meta != meta ->
          Brando.presence().update(self(), topic, id, meta)

        _ ->
          :ok
      end
    end)

    timer = :erlang.start_timer(@lifetime, self(), key)
    {:noreply, Map.put(state, key, {timer, meta})}
  end

  @impl true
  def handle_info({:timeout, timer, {topic, id} = key}, state) do
    case state[key] do
      {^timer, _meta} ->
        with_tracker(fn -> Brando.presence().untrack(self(), topic, id) end)
        {:noreply, Map.delete(state, key)}

      # Already queued when the next call cancelled it.
      _ ->
        {:noreply, state}
    end
  end

  # The tracker pool's ETS table or the topic's shard can be down.
  # Presence is best effort, independent of the request and its result.
  defp with_tracker(fun) do
    fun.()
  rescue
    ArgumentError -> %{}
  catch
    :exit, _ -> %{}
  end
end
