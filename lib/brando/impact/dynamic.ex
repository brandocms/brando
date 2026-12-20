defmodule Brando.Impact.Dynamic do
  @moduledoc """
  Compare two entry snapshots without activating a revision or opening a
  live-preview session. Both sides render with today's frontend.
  """
  alias Brando.Authorization.Boundary
  alias Brando.Content.Transfer.EntryCodec
  alias Brando.Drafts.Params
  alias Brando.Impact.{Page, Photos, Resources, Visual}
  alias Brando.{LivePreview, Repo, Revisions}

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

  def versions(request, from, to, user) do
    %{entry: %schema{id: id} = entry, blueprint: form} = request

    with true <- request.scope != :unavailable and request.scope == Resources.scope(),
         {:ok, saved} <- saved(schema, id, user),
         {:ok, before} <- version(from, saved, entry, user, form, request),
         {:ok, proposed} <- version(to, saved, entry, user, form, request) do
      {:ok, %{before: before, proposed: proposed, baseline: fingerprint(saved)}}
    else
      _ -> :error
    end
  end

  defp saved(_, nil, _), do: {:ok, nil}
  defp saved(schema, id, user), do: load(schema, id, user)

  defp version("saved", saved, _, _, _, _), do: {:ok, saved}

  defp version("working", _, %Brando.Sites.GlobalSet{} = set, user, _, %{values_only: true}) do
    with :ok <- Boundary.authorize(user, :update_values, set), do: {:ok, set}
  end

  defp version("working", _, entry, user, _, _) do
    action = if entry.id, do: :update, else: :create
    with :ok <- Boundary.authorize(user, action, entry), do: {:ok, entry}
  end

  defp version(number, %schema{id: id} = saved, _, user, form, %{revisioned?: true}) when is_binary(number) do
    with {n, ""} when n >= 0 <- Integer.parse(number),
         {:ok, {_, {^n, snapshot}}} <- Revisions.get_revision(schema, id, n) do
      {snapshot, _} = Brando.Color.clear_invalid(snapshot)
      params = Revisions.restore_params(snapshot, saved, user, form)
      entry = saved |> schema.changeset(params, user) |> Brando.Utils.apply_changes_recursively() |> reload_references()
      # As in the editor's working copy, block trees belong to the revision.
      entry =
        Enum.reduce(form.blocks, entry, fn %{name: name}, acc ->
          field = :"entry_#{name}"
          Map.put(acc, field, Map.get(snapshot, field, []))
        end)

      with :ok <- Boundary.authorize(user, :read, entry), do: {:ok, entry}
    end
  end

  defp version(_, _, _, _, _, _), do: :error

  # Casting a revision changes foreign keys but leaves the saved entry's
  # loaded associations in place. Only reset references with a different
  # key, so preloading keeps the revision's edits to owned rows.
  defp reload_references(%schema{} = entry) do
    {entry, stale} = reset_references(entry)
    if stale == [], do: entry, else: Repo.preload(entry, preloads(schema) ++ stale)
  end

  # Give Ecto the nested paths together so it can fetch each reference
  # across all rows of the subform in one query.
  defp reset_references(rows) when is_list(rows) do
    {rows, fields} = rows |> Enum.map(&reset_references/1) |> Enum.unzip()
    {rows, fields |> List.flatten() |> Enum.uniq()}
  end

  defp reset_references(%schema{} = entry) do
    stale =
      for name <- schema.__schema__(:associations),
          %Ecto.Association.BelongsTo{owner_key: key, related_key: related} <- [schema.__schema__(:association, name)],
          held <- [Map.get(entry, name)],
          Ecto.assoc_loaded?(held),
          Map.get(held || %{}, related) != Map.get(entry, key),
          do: name

    entry = Ecto.reset_fields(entry, stale)
    owned = for {name, _, _} <- EntryCodec.owned(schema), Brando.Utils.loaded_assoc?(entry, name), do: name

    Enum.reduce(owned, {entry, stale}, fn name, {entry, fields} ->
      case reset_references(Map.fetch!(entry, name)) do
        {_, []} -> {entry, fields}
        {rows, nested} -> {Map.put(entry, name, rows), [{name, nested} | fields]}
      end
    end)
  end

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
