defmodule Brando.Impact.Dynamic do
  @moduledoc """
  Compare two entry snapshots without activating a revision or opening a
  live-preview session. Both sides render with today's frontend.
  """
  alias Brando.Authorization.Boundary
  alias Brando.Content.Transfer.EntryCodec
  alias Brando.Drafts.Params
  alias Brando.EntryDocument
  alias Brando.Impact.{Page, Photos, Resources, Visual}
  alias Brando.{LivePreview, Repo, Revisions}
  alias Ecto.Changeset

  def load(schema, id, user) do
    with :ok <- Boundary.authorize_record(user, :read, schema, id),
         %{} = entry <- Repo.get(schema, id),
         nil <- Map.get(entry, :deleted_at) do
      {:ok, Repo.preload(entry, preloads(schema))}
    else
      _ -> :error
    end
  end

  defp preloads(Brando.Navigation.Menu), do: Brando.Navigation.Menu.preloads_for()
  defp preloads(schema), do: Brando.Blueprint.preloads_for(schema)

  def working(changeset, assocs) do
    changeset |> Brando.Utils.apply_changes_recursively() |> Map.merge(assocs)
  end

  @doc """
  The two versions `request` compares, or `{:error, reason}` when one cannot be read
  (`Brando.EntryDocument.decode/3`).

  A revision is as restoring it would leave the entry, with the records it refers
  to as they are now. What it does not say of a field or a list is as on the other
  side, so the comparison leaves it out. A value its field no longer takes, which
  a restore is refused for, is as it was stored.
  """
  def versions(request, from, to, user) do
    %{entry: %schema{id: id}} = request

    with true <- request.scope != :unavailable and request.scope == Resources.scope(),
         {:ok, saved} <- saved(schema, id, user),
         {:ok, from} <- version(from, saved, request, user),
         {:ok, to} <- version(to, saved, request, user),
         [before, proposed] = entries([from, to], saved, request.blueprint, user),
         :ok <- readable(from, before, user),
         :ok <- readable(to, proposed, user) do
      {:ok, %{before: before, proposed: proposed, baseline: fingerprint(saved)}}
    else
      {:error, {:revision, reason}} -> {:error, reason}
      _ -> :error
    end
  end

  defp saved(_, nil, _), do: {:ok, nil}
  defp saved(schema, id, user), do: load(schema, id, user)

  defp version("saved", saved, _, _), do: {:ok, saved}

  defp version("working", _, %{entry: %Brando.Sites.GlobalSet{} = set, values_only: true}, user) do
    with :ok <- Boundary.authorize(user, :update_values, set), do: {:ok, set}
  end

  defp version("working", _, %{entry: entry}, user) do
    action = if entry.id, do: :update, else: :create
    with :ok <- Boundary.authorize(user, action, entry), do: {:ok, entry}
  end

  defp version(number, %schema{id: id}, %{revisioned?: true}, _) when is_binary(number) do
    with {n, ""} when n >= 0 <- Integer.parse(number),
         {:ok, {_, document}} <- Revisions.get_document(schema, id, n),
         do: {:ok, {:revision, document}}
  end

  defp version(_, _, _, _), do: :error

  defp readable({:revision, _}, entry, user), do: Boundary.authorize(user, :read, entry)
  defp readable(_, _, _), do: :ok

  defp entries(versions, saved, form, user) do
    comparable = EntryDocument.comparable(for {:revision, document} <- versions, do: document)
    current = Enum.find(versions, saved, &is_struct/1)

    {entries, []} =
      Enum.map_reduce(versions, comparable, fn
        {:revision, _}, [document | rest] -> {restored(document, saved, current, form, user), rest}
        entry, rest -> {entry, rest}
      end)

    entries
  end

  defp restored(document, %schema{} = saved, current, form, user) do
    {document, _} = Brando.Color.clear_invalid(document)
    params = Revisions.restore_params(document, saved, user, form)
    entry = saved |> schema.changeset(params, user) |> with_refused() |> Brando.Utils.apply_changes_recursively()

    # As in the editor's working copy, block trees belong to the revision
    blocks = for %{name: name} <- form.blocks, field = :"entry_#{name}", EntryDocument.held?(document, field), do: field

    unsaid =
      Enum.reject(schema.__schema__(:fields) ++ EntryDocument.relations(schema), &EntryDocument.held?(document, &1))

    entry
    |> Map.merge(document |> EntryDocument.fill(current) |> Map.take(blocks))
    |> Map.merge(Map.take(current, unsaid))
    |> EntryDocument.with_references()
  end

  # A value its field no longer takes keeps the revision from being restored. It
  # is shown as it was stored: without it the review would show no change.
  defp with_refused(%Changeset{types: types} = changeset) do
    refused =
      for {field, _} <- changeset.errors,
          not match?({tag, _} when tag in [:assoc, :embed], types[field]),
          {:ok, value} <- [Map.fetch(changeset.params || %{}, to_string(field))],
          into: %{},
          do: {field, value}

    changes = Map.new(changeset.changes, fn {name, value} -> {name, with_refused(value)} end)
    %{changeset | changes: Map.merge(changes, refused)}
  end

  defp with_refused([%Changeset{} | _] = rows), do: Enum.map(rows, &with_refused/1)
  defp with_refused(value), do: value

  def fingerprint(nil), do: nil

  def fingerprint(entry) do
    Brando.Drafts.checksum(%{
      identity: Map.take(entry, [:id, :updated_at, :version, :lock_version]),
      content: include_subforms(Params.snapshot(entry), entry)
    })
  end

  # Once the changeset has been applied, a draft snapshot omits single
  # associations such as a menu item's link. Keep the rows the entry owns
  # on both sides of review, leaving references to other entries as IDs.
  def include_subforms(params, %schema{} = entry, inputs \\ :all) do
    for {name, _, _} <- EntryCodec.owned(schema),
        Brando.Utils.loaded_assoc?(entry, name),
        key = to_string(name),
        value = Map.fetch!(entry, name),
        Map.has_key?(params, key) or (is_struct(value) and (inputs == :all or key in inputs)),
        into: params do
      {key, include_rows(params[key], value)}
    end
  end

  defp include_rows(params, rows) when is_list(rows), do: Enum.zip_with(params, rows, &include_subforms/2)
  defp include_rows(params, row), do: include_subforms(params || Params.snapshot(row), row)

  def compare(pair, target, user, origin) do
    photos = Photos.new(origin, user)
    {before, photos} = frame(pair.before, target, photos)
    {proposed, _} = frame(pair.proposed, target, photos)
    %{before: before, proposed: proposed}
  end

  def frame(entry, target, photos, records \\ [])
  def frame(nil, _, photos, _), do: {nil, photos}

  def frame(%schema{id: id} = entry, target, photos, records) do
    index = Resources.index(Resources.scope(), [{schema, id} | records])
    html = render(entry, target)
    path = if id, do: Repo.get_by(Brando.Content.Identifier, schema: schema, entry_id: id)
    url = (path && path.url) || "/"
    {frame, photos} = Visual.preview(html, url, index, photos)
    {Map.put(frame, :layers, Page.analyze(html).layers), photos}
  end

  def render(%schema{} = entry, target) do
    LivePreview.render(schema, entry, nil, include_meta: true, target: target, cache_assigns: false)
  end
end
