defmodule Brando.Content.RenderState do
  @moduledoc """
  The last rejected render and one previous set of HTML per entry, in the
  entry's own environment. Only the background writer rotates the backup.
  Neither retries nor an unchanged render replace it.

  An image publication that will remove local files marks its entries pending
  in the publication transaction. A render reads the marker before loading
  the entry and can clear only that marker. A later publication therefore
  needs another successful render, even when the jobs coalesce or are pruned.
  """

  use Ecto.Schema
  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.Boundary
  alias Brando.Content.Blocks
  alias Brando.Content.RenderQueue
  alias Brando.Repo
  alias Brando.Villain.RenderFailure
  alias Ecto.Changeset

  schema "content_render_states" do
    field :entry_schema, :string
    field :entry_id, :string
    field :previous, :map, redact: true
    field :version, :string
    field :failure, :map
    field :pending, Ecto.UUID
    field :token, Ecto.UUID
    field :updated_at, :utc_datetime_usec
  end

  @key [:entry_schema, :entry_id]
  @page_size 10

  # An explicit form save may intentionally clear a field. A background
  # refresh should never silently erase a previously populated field.
  def check(entry, rendered, opts, empty_sources \\ MapSet.new()) do
    failures =
      for {field, html} <- rendered,
          blank?(html),
          !blank?(Map.get(entry, :"rendered_#{field}")),
          !clearing_field?(Map.get(entry, :"entry_#{field}"), opts, empty_sources) do
        %RenderFailure{kind: :empty, field: field, message: "Previously populated field rendered empty"}
      end

    if failures == [], do: :ok, else: {:error, {:render_failed, failures}}
  end

  # An explicit listing action or maintenance resave can remove stale HTML
  # for an empty block list. A template returning whitespace still fails.
  defp clearing_field?([], opts, _), do: opts[:force] || opts[:allow_removed_blocks]

  # Every active root must account for its own empty output. An empty feed
  # beside an accidentally blank template cannot clear the whole field.
  defp clearing_field?(blocks, _, empty_sources) when is_list(blocks) do
    active = for %{block: %{active: true, id: id}} <- blocks, do: id
    active != [] and Enum.all?(active, &MapSet.member?(empty_sources, &1))
  end

  defp clearing_field?(_, _, _), do: false

  defp blank?(nil), do: true
  defp blank?(html), do: String.trim(html) == ""

  defp key(schema, id), do: %{entry_schema: to_string(schema), entry_id: to_string(id)}

  defp query(schema, id) do
    from s in __MODULE__, where: s.entry_schema == ^to_string(schema) and s.entry_id == ^to_string(id)
  end

  defp stamp, do: %{token: Ecto.UUID.generate(), updated_at: DateTime.utc_now()}

  defp write(schema, id, attrs) do
    row = key(schema, id) |> Map.merge(stamp()) |> Map.merge(attrs)
    fields = Map.keys(row) -- @key
    Repo.insert_all(__MODULE__, [row], conflict_target: @key, on_conflict: {:replace, fields})
  end

  def reject(schema, id, [failure | _]) do
    # Never persist exception text, template input or the rejected HTML.
    detail = %{
      "kind" => to_string(failure.kind),
      "field" => to_string(failure.field),
      "module_id" => failure.module_id,
      "block_id" => failure.block_id,
      "line" => failure.line
    }

    write(schema, id, %{failure: detail})
  end

  def rendered?(schema, changeset),
    do: Enum.all?(schema.__blocks_fields__(), &Map.has_key?(changeset.changes, :"rendered_#{&1.name}_at"))

  @doc "A save or restore that stored every field supersedes the recovery copy, but cannot acknowledge a queued render."
  def saved(%schema{id: id}, changeset) do
    if schema.__blocks_fields__() != [] and rendered?(schema, changeset) do
      Repo.update_all(
        from(s in query(schema, id), where: not is_nil(s.previous) or not is_nil(s.failure)),
        set: [previous: nil, version: nil, failure: nil, token: Ecto.UUID.generate()]
      )
    end
  end

  @doc "An entry removed from its environment leaves no recovery copy."
  def deleted(%schema{id: id}) do
    if schema.__blocks_fields__() != [], do: Repo.delete_all(query(schema, id))
  end

  def require_confirmation(entries) do
    marker = Ecto.UUID.generate()
    now = DateTime.utc_now()

    for {schema, ids} <- Enum.sort(entries), batch <- ids |> Enum.uniq() |> Enum.sort() |> Enum.chunk_every(1_000) do
      rows =
        Enum.map(batch, &Map.merge(key(schema, &1), %{token: Ecto.UUID.generate(), pending: marker, updated_at: now}))

      Repo.insert_all(__MODULE__, rows, conflict_target: @key, on_conflict: {:replace, [:pending]})
    end

    :ok
  end

  def before_load(schema, id) do
    Repo.one(from s in query(schema, id), select: %{pending: s.pending, failed: not is_nil(s.failure)})
  end

  # Called while holding the entry row lock, in the same transaction as the HTML.
  def accepted(before, stored, state) do
    schema = stored.__struct__
    id = stored.id
    save_backup(schema, id, html(before), html(stored), state)

    if state && state.pending do
      Repo.update_all(from(s in query(schema, id), where: s.pending == ^state.pending),
        set: [pending: nil]
      )
    end
  end

  defp save_backup(schema, id, previous, previous, %{failed: true}) do
    Repo.update_all(query(schema, id), set: [failure: nil])
  end

  defp save_backup(_, _, previous, previous, _), do: :ok

  defp save_backup(schema, id, previous, _, state) do
    backup = unless Enum.all?(Map.values(previous), &blank?/1), do: previous

    if backup || state do
      write(schema, id, %{previous: backup, version: version(schema, id), failure: nil})
    end
  end

  defp html(%schema{} = entry) do
    Map.new(schema.__blocks_fields__(), fn %{name: name} -> {to_string(name), Map.fetch!(entry, :"rendered_#{name}")} end)
  end

  # Include the contents as well as xmin. Two changes in the same transaction
  # have the same xmin, and a restored archive has new row versions.
  defp version(schema, id) do
    Repo.one(from e in schema, where: e.id == ^id, select: fragment("xmin::text || md5(to_jsonb(?)::text)", e))
  end

  @doc "No publication is waiting for a render and no render was rejected."
  def clear_for_cleanup?(entries) do
    # Owners saved after publication never needed a confirmation marker.
    # They still go through the live and recovery HTML check.
    Enum.all?(entries, fn {schema, ids} ->
      query =
        from s in __MODULE__,
          where: s.entry_schema == ^to_string(schema) and s.entry_id in ^Enum.map(ids, &to_string/1),
          where: not is_nil(s.pending) or not is_nil(s.failure),
          select: true,
          limit: 1

      is_nil(Repo.one(query))
    end)
  end

  @doc "Check live HTML and recovery copies in bounded batches before local media cleanup."
  def any_html?(entries, fun) do
    Enum.any?(entries, fn {schema, ids} ->
      fields = Enum.map(schema.__blocks_fields__(), &:"rendered_#{&1.name}")

      Enum.any?(Enum.chunk_every(ids, 50), &batch_contains?(schema, &1, fields, fun))
    end)
  end

  defp batch_contains?(schema, batch, fields, fun) do
    live = Repo.all(from e in schema, where: e.id in ^batch, select: map(e, ^fields))

    backups =
      Repo.all(
        from s in __MODULE__,
          where: s.entry_schema == ^to_string(schema) and s.entry_id in ^Enum.map(batch, &to_string/1),
          where: not is_nil(s.previous),
          select: s.previous
      )

    Enum.any?(live ++ backups, fn fields ->
      Enum.any?(fields, fn {_, html} -> is_binary(html) && fun.(html) end)
    end)
  end

  @doc "Only metadata leaves storage for the Utilities list."
  def list(page \\ 0) do
    query =
      from s in __MODULE__,
        where: not is_nil(s.failure) or not is_nil(s.previous),
        order_by: [asc: is_nil(s.failure), desc: s.updated_at, desc: s.id],
        select: %{
          token: s.token,
          schema: s.entry_schema,
          id: s.entry_id,
          failure: s.failure,
          updated_at: s.updated_at,
          backup: not is_nil(s.previous)
        },
        offset: ^(page * @page_size),
        limit: ^(@page_size + 1)

    {rows, rest} = Enum.split(Repo.all(query), @page_size)
    %{rows: rows, page: page, more: rest != []}
  end

  @doc "Retry a rejected render or restore only the last HTML replaced by a background render."
  def act(action, token, user) do
    with true <- Boundary.superuser?(user),
         {:ok, token} <- Ecto.UUID.cast(token),
         %__MODULE__{} = state <- Repo.get_by(__MODULE__, token: token),
         schema when is_atom(schema) and not is_nil(schema) <-
           Enum.find(Brando.Blueprint.list_blueprints(:include_brando), &(to_string(&1) == state.entry_schema)),
         {:ok, id} <- Ecto.Type.cast(schema.__schema__(:type, :id), state.entry_id) do
      apply_action(action, schema, id, state)
    else
      false -> {:error, :forbidden}
      _ -> {:error, :unavailable}
    end
  end

  defp apply_action("retry", schema, id, %{failure: failure}) when is_map(failure) do
    RenderQueue.enqueue(%{schema: schema, entry_id: id}, refresh: :all)
  end

  defp apply_action("restore", schema, id, %{previous: previous} = state) when is_map(previous) do
    Repo.transaction(fn ->
      entry = Repo.one(from e in schema, where: e.id == ^id, lock: "FOR NO KEY UPDATE")
      current = Repo.one(from s in query(schema, id), lock: "FOR UPDATE")

      if !entry || Map.get(entry, :deleted_at) || current != state || version(schema, id) != state.version ||
           Map.keys(html(entry)) != Map.keys(previous),
         do: Repo.rollback(:stale)

      restore(entry, previous)
      :restored
    end)
  end

  defp apply_action(_, _, _, _), do: {:error, :unavailable}

  defp restore(%schema{id: id} = entry, previous) do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    changes =
      Enum.reduce(schema.__blocks_fields__(), Changeset.change(entry), fn %{name: name}, acc ->
        acc
        |> Changeset.put_change(:"rendered_#{name}", Map.fetch!(previous, to_string(name)))
        |> Changeset.force_change(:"rendered_#{name}_at", now)
      end)

    restored = Repo.update!(changes)
    write(schema, id, %{previous: nil, version: nil, pending: Ecto.UUID.generate()})

    Repo.after_commit(fn ->
      Brando.Cache.Query.evict({:ok, restored})
      if schema == Brando.Pages.Fragment, do: Blocks.render_entries_with_fragment_id(id)
    end)
  end
end
