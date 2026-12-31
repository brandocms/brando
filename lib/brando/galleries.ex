defmodule Brando.Galleries do
  @moduledoc """
  Context for Galleries.
  Handles gallery objects (images and videos).
  """
  use BrandoAdmin, :context
  use Brando.Query

  import Ecto.Query

  alias Brando.Authorization.Boundary
  alias Brando.Content.Usage
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Users.User
  alias Ecto.Changeset

  @type id :: binary | integer
  @type changeset :: changeset
  @type params :: map
  @type user :: User.t()

  query :single, Gallery, do: fn query -> from(t in query) end

  matches Gallery do
    fn
      {:id, id}, query ->
        from t in query, where: t.id == ^id
    end
  end

  query :list, Gallery, do: fn query -> from(t in query) end

  filters Gallery do
    fn
      {:unused, value}, query when value in [true, "true"] ->
        from(t in query, where: t.id not in ^Brando.Content.Usage.used_ids(:gallery))

      {:unused, _}, query ->
        query

      {:ids, ids}, query when is_list(ids) ->
        from t in query, where: t.id in ^ids

      {:config_target, nil}, query ->
        from(t in query)

      {:config_target, "default"}, query ->
        target_string = "default"
        from t in query, where: t.config_target == ^target_string

      {:config_target, target_string}, query when is_binary(target_string) ->
        from t in query, where: t.config_target == ^target_string

      {:config_target, {type, schema, field}}, query ->
        target_string = "#{type}:#{inspect(schema)}:#{field}"
        from t in query, where: t.config_target == ^target_string
    end
  end

  mutation :update, Gallery do
    fn entry ->
      Brando.Content.Blocks.render_entries_with_gallery_id(entry.id)
      {:ok, entry}
    end
  end

  mutation :delete, Gallery

  @doc """
  Creates a gallery on behalf of `user`, who needs `:create` on galleries.
  """
  @spec create_gallery(params, user) :: {:ok, Gallery.t()} | {:error, changeset | :forbidden}
  def create_gallery(params, user) do
    Boundary.run(user, :create, Gallery, &insert_gallery(params, &1))
  end

  defp insert_gallery(params, user) do
    %Gallery{}
    |> Gallery.changeset(params, user)
    |> GalleryObject.own_names()
    |> Brando.Repo.insert()
  end

  @doc """
  Saves a gallery's objects as a gallery var's editor changes them, on behalf
  of `user`: updates `gallery` (`:update` on galleries), or creates one when
  it is `nil` (`:create`). Entries showing the gallery are rendered again.
  """
  @spec save_gallery(Gallery.t() | nil, params, user) :: {:ok, Gallery.t()} | {:error, changeset | :forbidden}
  def save_gallery(nil, params, user) do
    with {:ok, gallery} <- create_gallery(params, user) do
      Brando.Content.Blocks.render_entries_with_gallery_id(gallery.id)
      {:ok, gallery}
    end
  end

  def save_gallery(%Gallery{} = gallery, params, user) do
    Boundary.run(user, :update, Gallery, fn user ->
      changeset = gallery |> Gallery.changeset(params, user) |> GalleryObject.own_names()

      with :ok <- Boundary.change(user, :update, changeset),
           {:ok, gallery} <- Brando.Repo.update(changeset) do
        Brando.Content.Blocks.render_entries_with_gallery_id(gallery.id)
        {:ok, gallery}
      end
    end)
  end

  @doc """
  Whether anything stored uses the gallery: a block var or ref, or an
  entry's gallery field. `except: {Brando.Content.Var, id}` (or a ref) leaves
  that row out.
  """
  def gallery_in_use?(gallery_id, opts \\ []) do
    except = Keyword.get(opts, :except)

    used_by?(Brando.Content.Var, gallery_id, except) or used_by?(Brando.Content.Ref, gallery_id, except) or
      list_gallery_asset_usage(gallery_id) != %{}
  end

  defp used_by?(schema, gallery_id, {schema, id}) when not is_nil(id),
    do: Brando.Repo.one(from(s in schema, where: s.gallery_id == ^gallery_id and s.id != ^id, select: 1, limit: 1)) == 1

  defp used_by?(schema, gallery_id, _except),
    do: Brando.Repo.one(from(s in schema, where: s.gallery_id == ^gallery_id, select: 1, limit: 1)) == 1

  @doc """
  `owner`, a changeset that clears its gallery `field` or puts another
  gallery there. Ecto deletes the one it had, unless something else shows
  that too (`Brando.Content.Usage.used_elsewhere?/3`): then the field alone
  lets go of it.

  This is decided in the write, with the gallery locked. So an entry that has
  begun to show it since `owner` was made counts, and one that is about to
  waits.
  """
  def keep_shared(%Changeset{data: data, changes: changes} = owner, field) do
    case {Map.get(data, field), changes} do
      {_, %{^field => %Changeset{action: :update}}} -> owner
      {%Gallery{id: id}, %{^field => _}} -> Changeset.prepare_changes(owner, &let_go(&1, field, id))
      _ -> owner
    end
  end

  defp let_go(%Changeset{data: %schema{} = data} = owner, field, id) do
    key = schema.__schema__(:association, field).owner_key
    Brando.Repo.one(from(g in Gallery, where: g.id == ^id, select: g.id, lock: "FOR UPDATE"))

    if Usage.used_elsewhere?(:gallery, id, {schema, key, data.id}) do
      owner = %{owner | data: Map.put(data, field, nil)}

      if match?(%{^field => %Changeset{action: :insert}}, owner.changes),
        do: owner,
        else: owner |> Changeset.delete_change(field) |> Changeset.put_change(key, nil)
    else
      owner
    end
  end

  @gallery_preloads [gallery_objects: [:image, video: [:thumbnail]]]

  @doc """
  Deep-copies a gallery: a new gallery row with new join rows pointing at the
  same images and videos.

  A gallery is owned by the ref that points at it, so a copied block must not
  inherit the original's `gallery_id` — adding or removing media on the copy
  would otherwise mutate the block it was copied from. Only the join rows are
  duplicated; the underlying images and videos stay shared, as they are
  library assets in their own right.

  Returns the new gallery with its objects and their media preloaded, ready to
  put back on a ref for display.
  """
  @spec duplicate_gallery(id | Gallery.t(), user | integer) ::
          {:ok, Gallery.t()} | {:error, changeset} | {:error, {:gallery, :not_found}}
  def duplicate_gallery(gallery_id, user) when is_integer(gallery_id) or is_binary(gallery_id) do
    with {:ok, gallery} <- held_gallery(gallery_id), do: duplicate_gallery(gallery, user)
  end

  def duplicate_gallery(%Gallery{} = gallery, user) do
    objects =
      gallery
      |> Map.get(:gallery_objects)
      |> normalize_gallery_objects()
      |> Enum.with_index()
      |> Enum.map(fn {object, index} ->
        object
        |> GalleryObject.named()
        |> slim_gallery_object()
        |> Map.drop([:id, :gallery_id])
        |> Map.put(:sequence, index)
      end)

    # Part of copying the content that holds the gallery, which is authorized
    # as a whole: no gallery grant of its own.
    with {:ok, %{id: id}} <- insert_gallery(%{config_target: gallery.config_target, gallery_objects: objects}, user),
         do: held_gallery(id)
  end

  @doc """
  A copy of the gallery `id` that is not saved: `gallery` with every row of it
  new, or, when it is not loaded or another gallery, the one stored under `id`.

  For content that saves its gallery with it (a ref's, `cast_assoc/3`): the
  gallery is written with what holds it, or not at all. As it is given, so
  media added and not saved yet is in the copy too. `duplicate_gallery/2`
  writes one at once.
  """
  @spec unsaved_copy(Gallery.t() | term(), id) :: {:ok, Gallery.t()} | {:error, {:gallery, :not_found}}
  def unsaved_copy(%Gallery{id: id, gallery_objects: objects} = gallery, id) when is_list(objects) do
    copies =
      Enum.with_index(objects, fn object, index ->
        new = %{
          GalleryObject.named(object)
          | id: nil,
            gallery_id: nil,
            sequence: index,
            inserted_at: nil,
            updated_at: nil
        }

        Ecto.put_meta(new, state: :built)
      end)

    {:ok, %Gallery{config_target: gallery.config_target, gallery_objects: copies}}
  end

  def unsaved_copy(_gallery, id) do
    with {:ok, gallery} <- held_gallery(id), do: unsaved_copy(gallery, id)
  end

  # As part of the content that holds it, which whoever copies or edits it has
  # been allowed to: to one whose groups may not read galleries, `get_gallery/1`
  # says there is none, and the copy would share the original's.
  defp held_gallery(id) do
    case Brando.Repo.one(from(g in Gallery, where: g.id == ^id and is_nil(g.deleted_at), preload: ^@gallery_preloads)) do
      nil -> {:error, {:gallery, :not_found}}
      gallery -> {:ok, gallery}
    end
  end

  defp normalize_gallery_objects(%Ecto.Association.NotLoaded{}), do: []
  defp normalize_gallery_objects(nil), do: []
  defp normalize_gallery_objects(objects) when is_list(objects), do: objects

  @gallery_object_fields [:id, :uid, :image_id, :video_id, :gallery_id, :sequence, :creator_id, :config]

  @doc """
  Slim a gallery object (struct or map) to the params `put_assoc` needs.

  Existing objects must be passed as plain maps when mixing in new (nil-ID)
  objects on a gallery's `gallery_objects` — `put_assoc` with multiple nil-ID
  structs raises duplicate-PK errors. This field list is canonical: every
  slimming site must use this helper, so per-object `:config` overrides
  survive all mutation paths (add/remove/append/reorder) instead of being
  silently dropped by a hand-rolled `Map.take` that forgot a field.
  """
  def slim_gallery_object(object), do: Map.take(object, @gallery_object_fields)

  @doc """
  Get gallery.
  Raises on failure
  """
  def get_gallery!(id) do
    query =
      from t in Gallery,
        where: t.id == ^id and is_nil(t.deleted_at)

    Brando.Repo.one!(query)
  end

  @doc """
  Delete `ids` from database
  """
  def delete_galleries(ids) when is_list(ids) do
    q = from m in Gallery, where: m.id in ^ids
    Brando.Repo.soft_delete_all(q)
  end

  @doc """
  List entries that use the given gallery, grouped by schema.

  Returns a map of `%{schema => [entry_ids]}` by tracing through refs that
  reference the gallery and finding their root blocks and associated entries.
  """
  def list_gallery_usage(gallery_id) do
    block_ids =
      from(r in Brando.Content.Ref,
        where: r.gallery_id == ^gallery_id and not is_nil(r.block_id),
        select: r.block_id
      )
      |> Brando.Repo.all()

    ref_usage =
      block_ids
      |> Brando.Content.Blocks.list_root_block_ids_by_source()
      |> Brando.Content.Blocks.list_entry_ids_for_root_blocks_by_source()

    asset_usage = list_gallery_asset_usage(gallery_id)

    Map.merge(ref_usage, asset_usage, fn _k, v1, v2 -> Enum.uniq(v1 ++ v2) end)
  end

  @doc """
  Find entries that reference a gallery via blueprint assets (direct FK).

  Parses the `config_target` field (format: `"gallery:Elixir.Module:field"`)
  to identify the parent schema and FK field, then queries that table.
  """
  def list_gallery_asset_usage(gallery_id) do
    with %Gallery{} = gallery <- Brando.Repo.get(Gallery, gallery_id),
         {:ok, schema, field} <- parse_config_target(gallery.config_target) do
      field_atom = String.to_existing_atom("#{field}_id")

      query =
        from e in schema,
          where: field(e, ^field_atom) == ^gallery_id,
          select: e.id

      case Brando.Repo.all(query) do
        [] -> %{}
        entry_ids -> %{schema => entry_ids}
      end
    else
      _ -> %{}
    end
  end

  defp parse_config_target(nil), do: :error
  defp parse_config_target(""), do: :error

  defp parse_config_target(config_target) when is_binary(config_target) do
    case String.split(config_target, ":") do
      ["gallery", schema_binary, field] ->
        case Brando.Blueprint.from_name(schema_binary) do
          nil -> :error
          schema -> {:ok, schema, field}
        end

      _ ->
        :error
    end
  end
end
