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
      preloads =
        if schema == Brando.Navigation.Menu, do: schema.preloads_for(), else: Brando.Blueprint.preloads_for(schema)

      {:ok, Repo.preload(entry, preloads)}
    else
      _ -> :error
    end
  end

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
      entry = saved |> schema.changeset(params, user) |> Brando.Utils.apply_changes_recursively()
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
