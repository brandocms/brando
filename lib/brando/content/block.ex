defmodule Brando.Content.Block do
  @moduledoc """
  Blueprint for the Block schema.
  """

  use Brando.Blueprint,
    application: "Brando",
    domain: "Content",
    schema: "Block",
    singular: "block",
    plural: "blocks",
    gettext_module: Brando.Gettext

  use Gettext, backend: Brando.Gettext

  alias Brando.Content.VarAttrs
  alias Brando.Content.VarGuard

  @type t :: %__MODULE__{}

  @block_attrs [
    :active,
    :collapsed,
    :anchor,
    :description,
    :uid,
    :creator_id,
    :sequence,
    :parent_id,
    :module_id,
    :module_origin,
    :container_id,
    :container_origin,
    :fragment_id,
    :multi,
    :palette_id,
    :palette_origin,
    :type,
    :slot_name,
    :slot_kind,
    :slot_module_set,
    :slot_remap,
    :source,
    :identifier_metas
  ]

  # A var's owner is whichever schema's `cast_assoc(:vars, …)` builds it: a
  # `module_id` from params would make a block's var part of that module's
  # definition.
  @var_attrs VarAttrs.all() -- VarAttrs.owner()

  # ++ Traits
  trait :creator
  trait :revisioned
  trait :sequenced
  trait :timestamped
  # --

  attributes do
    attribute :uid, :string, required: true
    attribute :type, :enum, values: [:module, :container, :module_entry, :fragment, :slot]
    attribute :slot_name, :string
    attribute :slot_kind, :enum, values: [:region, :footnote]
    attribute :slot_module_set, :string
    attribute :slot_remap, :string, virtual: true
    attribute :active, :boolean, default: true
    attribute :collapsed, :boolean, default: false
    attribute :description, :string
    attribute :anchor, :string
    attribute :multi, :boolean, default: false
    attribute :datasource, :boolean, default: false
    attribute :rendered_html, :string
    attribute :rendered_at, :datetime
    attribute :source, Brando.Type.Module
    attribute :identifier_metas, Brando.Type.Json
    # The newest module revision whose instance-data migration was applied to this
    # block. Deliberately absent from `@block_attrs`: it is server-controlled, so
    # an entry editor opened before a module migration cannot save its way to
    # claiming it is current. See `Brando.Content.Blocks.sync_module/2`.
    attribute :module_version, :integer
    # Identifies "the same block" across the language versions of a
    # synchronized translation group (`Brando.Translations`). Server-controlled
    # like `module_version`: a new block takes its own `uid`, and only
    # `Brando.Translations` copies a source's value into a translation.
    attribute :sync_uid, :string

    attribute :module_origin, :enum, values: [:local, :shared], default: :local
    attribute :container_origin, :enum, values: [:local, :shared], default: :local
    attribute :palette_origin, :enum, values: [:local, :shared], default: :local
  end

  relations do
    relation :container, :belongs_to, module: Brando.Content.Container
    relation :fragment, :belongs_to, module: Brando.Pages.Fragment
    relation :module, :belongs_to, module: Brando.Content.Module
    relation :palette, :belongs_to, module: Brando.Content.Palette
    relation :parent, :belongs_to, module: __MODULE__

    # `:id` breaks ties here as for `:block_identifiers` below: rows written
    # without a sequence all have 0, and Postgres would hand them back in
    # whatever physical order they have, which changes as rows are rewritten.
    relation :children, :has_many,
      module: __MODULE__,
      on_replace: :delete_if_exists,
      preload_order: [asc: :sequence, asc: :id],
      foreign_key: :parent_id

    relation :vars, :has_many,
      module: Brando.Content.Var,
      preload_order: [asc: :sequence, asc: :id],
      on_replace: :delete_if_exists,
      cast: true,
      sort_param: :sort_var_ids,
      drop_param: :drop_var_ids

    relation :refs, :has_many,
      module: Brando.Content.Ref,
      preload_order: [asc: :sequence, asc: :id],
      on_replace: :delete_if_exists,
      cast: true

    relation :table_rows, :has_many,
      module: Brando.Content.TableRow,
      preload_order: [asc: :sequence, asc: :id],
      on_replace: :delete_if_exists,
      cast: true

    # `:id` breaks ties. `Brando.Trait.Sequenced` documents 0 as the default
    # sequence for a new entry, so rows sharing one are expected — the trait's
    # own fallback is `desc: :inserted_at`, which this join table has no column
    # for. Without a tiebreaker Postgres returns them in physical order, so a
    # re-save that rewrites the rows silently reorders whatever the block
    # renders from them.
    relation :block_identifiers, :has_many,
      module: Brando.Content.BlockIdentifier,
      preload_order: [asc: :sequence, asc: :id],
      on_replace: :delete_if_exists,
      cast: true

    relation :identifiers, :has_many,
      module: Brando.Content.Identifier,
      through: [:block_identifiers, :identifier]
  end

  absolute_url ""

  translations do
    context :naming do
      translate :singular, t("block")
      translate :plural, t("blocks")
    end
  end

  factory %{}

  def maybe_cast_recursive(changeset, true, user) do
    cast_assoc(changeset, :block, with: &recursive_block_changeset(&1, &2, user))
  end

  def maybe_cast_recursive(changeset, {:transfer, retained_slots}, user) do
    cast_assoc(changeset, :block,
      with: &recursive_block_changeset(&1, &2, user, retained_slot_uids: retained_slots, copy: true)
    )
  end

  def maybe_cast_recursive(changeset, :restore, user) do
    cast_assoc(changeset, :block, with: &recursive_block_changeset(&1, &2, user, restore: true))
  end

  def maybe_cast_recursive(changeset, false, user) do
    cast_assoc(changeset, :block, with: &block_changeset(&1, &2, user))
  end

  # Relations whose rows `drop_vanished_rows/3` checks, and the keys that
  # only name a row.
  @row_relations [:table_rows, :vars, :refs]
  @identity_keys ~w(id uid key sync_uid)

  def block_changeset(block, attrs, user) do
    attrs = drop_vanished_rows(attrs, block, @row_relations)

    block
    |> cast_block(attrs, user, [])
    |> finalize_new_block(block)
  end

  @doc """
  Whether `uid` has the shape of a block uid: what `Brando.Utils.generate_uid/0`
  makes and what is derived from it (a proposal's copies, the session's `-kept`
  and `-kept-2` recovery copies).

  A uid is written into the marker comments of edit-mode pages. Letters, digits,
  `_` and `-` cannot close a comment or open Liquid, and a last character other
  than `-` keeps the marker's own `>` from closing the comment. The length stays
  within what the uid's unique index can hold.
  """
  @spec valid_uid?(term()) :: boolean()
  def valid_uid?(uid) when is_binary(uid), do: Regex.match?(uid_format(), uid)
  def valid_uid?(_uid), do: false

  # `uid_sql_pattern/0` is this shape for Postgres: change them together.
  defp uid_format, do: ~r/\A[A-Za-z0-9_-]{0,254}[A-Za-z0-9_]\z/

  @doc """
  `valid_uid?/1` as a Postgres regular expression, for `uid ~ pattern`. Postgres's
  `$` only matches at the end of the string, as `\\z` does.
  """
  @spec uid_sql_pattern() :: String.t()
  def uid_sql_pattern, do: "^[A-Za-z0-9_-]{0,254}[A-Za-z0-9_]$"

  # The block's own fields and rows, its module, refs and vars held to what
  # `user` may change (`Brando.Content.RefGuard`, `Brando.Content.VarGuard`)
  defp cast_block(block, attrs, user, opts) do
    # the block editor's changes to the selection metadata, put over the
    # stored map (`Brando.Content.IdentifierMetas`)
    attrs = Brando.Content.IdentifierMetas.cast_param(attrs, stored_identifier_metas(block))

    changeset =
      block
      |> cast(attrs, @block_attrs)
      |> Brando.Content.RefGuard.hold_module(user)
      |> validate_required(:uid)
      |> validate_format(:uid, uid_format())
      |> unique_constraint(:uid)

    definitions = VarGuard.definitions(changeset, opts)

    changeset
    |> cast_table_rows(user, definitions)
    |> cast_block_identifiers(user)
    |> cast_assoc(:vars,
      with: &block_var_changeset(&1, &2, &3, user, definitions.vars),
      sort_param: :sort_var_ids,
      drop_param: :drop_var_ids
    )
    |> VarGuard.drop_refused(:vars)
    |> VarGuard.follow_module()
    |> cast_assoc(:refs, with: &ref_changeset(&1, &2, user))
    |> Brando.Content.RefGuard.guard(user)
  end

  defp stored_identifier_metas(%Ecto.Changeset{} = changeset), do: Ecto.Changeset.get_field(changeset, :identifier_metas)
  defp stored_identifier_metas(%{identifier_metas: metas}), do: metas
  defp stored_identifier_metas(_block), do: nil

  # New (nil-id) blocks: strip :replace refs/vars changesets (they cause
  # update issues on insert) and FORCE action :insert — without it, a cast
  # over a built base struct keeps Ecto's computed :update action, and the
  # repo raises NoPrimaryKeyValueError trying to update a pk-less row.
  defp finalize_new_block(changeset, block) do
    block_id =
      case block do
        %Ecto.Changeset{data: data} -> data.id
        %{id: id} -> id
        _ -> nil
      end

    if is_nil(block_id) do
      changeset
      |> Ecto.Changeset.update_change(:refs, fn ref_changesets ->
        Enum.reject(ref_changesets, &(&1.action == :replace))
      end)
      |> Ecto.Changeset.update_change(:vars, fn var_changesets ->
        Enum.reject(var_changesets, &(&1.action == :replace))
      end)
      |> put_new_sync_uid()
      |> Map.put(:action, :insert)
    else
      changeset
    end
  end

  defp put_new_sync_uid(changeset) do
    case Ecto.Changeset.get_field(changeset, :sync_uid) do
      nil -> put_change(changeset, :sync_uid, Ecto.Changeset.get_field(changeset, :uid))
      _ -> changeset
    end
  end

  def recursive_block_changeset(block, attrs, user, opts \\ []) do
    attrs = drop_vanished_rows(attrs, block, @row_relations)

    block
    |> cast_block(attrs, user, opts)
    |> cast_assoc(:children, with: &recursive_block_changeset(&1, &2, user, opts))
    |> Brando.Content.BlockSlots.validate(opts)
    |> finalize_new_block(block)
  end

  defp cast_block_identifiers(changeset, user) do
    case Map.get(changeset.params, "block_identifiers") do
      "" ->
        put_assoc(changeset, :block_identifiers, [])

      _ ->
        cast_assoc(changeset, :block_identifiers,
          with: &block_identifier_changeset(&1, &2, &3, user),
          drop_param: :drop_block_identifier_ids,
          sort_param: :sort_block_identifier_ids
        )
    end
  end

  defp cast_table_rows(changeset, user, definitions) do
    changeset
    |> cast_assoc(:table_rows,
      with: &table_row_changeset(&1, &2, &3, user, definitions.rows),
      drop_param: :drop_table_row_ids,
      sort_param: :sort_table_row_ids
    )
    |> own_row_sync_uids()
  end

  # A sync uid names one of the block's rows: a new row does not take one
  # that a row the block keeps, or a new row before it, has. (The changes are
  # edited in place: `put_change/3` would cast the relation again.)
  defp own_row_sync_uids(%{changes: %{table_rows: rows}} = changeset) do
    kept = for row <- rows, row.action not in [:insert, :replace], do: row_sync_uid(row)

    {rows, _taken} =
      Enum.map_reduce(rows, MapSet.new(kept), fn
        %{action: :insert} = row, taken ->
          uid = row_sync_uid(row)

          if MapSet.member?(taken, uid),
            do: {Ecto.Changeset.force_change(row, :sync_uid, Brando.Utils.generate_uid()), taken},
            else: {row, MapSet.put(taken, uid)}

        row, taken ->
          {row, taken}
      end)

    put_in(changeset.changes.table_rows, rows)
  end

  defp own_row_sync_uids(changeset), do: changeset

  def table_row_changeset(table_row, attrs, position, user, definitions \\ VarGuard.no_definitions()) do
    attrs = drop_vanished_rows(attrs, table_row, [:vars])

    table_row
    |> cast(attrs, [:block_id])
    |> put_table_row_sync_uid()
    |> cast_assoc(:vars,
      with: &block_var_changeset(&1, &2, &3, user, definitions),
      sort_param: :sort_var_ids,
      drop_param: :drop_var_ids
    )
    |> VarGuard.drop_refused(:vars)
    |> change(sequence: position)
  end

  # A new row is the one its params name, through every cast from the one
  # that adds it to the save. A saved row's sync uid is its own, once it is
  # stored with one.
  defp put_table_row_sync_uid(%{params: params} = changeset) do
    cond do
      row_sync_uid(changeset) -> changeset
      valid_uid?(params["sync_uid"]) -> put_change(changeset, :sync_uid, params["sync_uid"])
      true -> put_change(changeset, :sync_uid, Brando.Utils.generate_uid())
    end
  end

  defp row_sync_uid(row), do: Ecto.Changeset.get_field(row, :sync_uid)

  def block_identifier_changeset(block_identifier, attrs, position, _user) do
    block_identifier
    |> cast(attrs, [:block_id, :identifier_id])
    |> change(sequence: position)
  end

  @doc """
  The var fields `var_changeset/3,4` casts.

  Exposed because a var whose editing UI is not rendered has to round-trip
  these through the DOM to survive `cast_assoc/3` — see `Render.carried_var/1`.
  Driving that off this list keeps the two from drifting apart.
  """
  def var_attrs, do: @var_attrs

  @doc """
  The subset of `var_attrs/0` that `Render.carried_var/1` round-trips through
  hidden inputs for an **unsaved** var.

  Every attribute rendered there is one a user can hand-edit before submitting,
  so ownership and parentage are excluded: `creator_id` is forced server-side by
  `var_changeset/4`, and the owner FKs (`block_id`, `page_id`, `module_id`,
  `global_set_id`, `table_template_id`) are set by whichever schema's
  `cast_assoc(:vars, …)` is building the var. Carrying them from the DOM adds no
  information and lets a payload point a var at another entry's block.

  `palette_id` and `identifier_id` stay: for a palette or identifier var those
  *are* the value.
  """
  def carried_var_attrs, do: VarAttrs.carried()

  def var_changeset(var, attrs, position, user) when is_integer(position) do
    var |> cast_var(attrs, user, nil) |> change(sequence: position)
  end

  def var_changeset(var, attrs, user), do: cast_var(var, attrs, user, nil)

  # A var of a block or table row, held to `definitions` (`VarGuard.hold/3`)
  defp block_var_changeset(var, attrs, position, user, definitions) do
    case cast_var(var, attrs, user, definitions) do
      %{action: :ignore} = refused -> refused
      changeset -> change(changeset, sequence: position)
    end
  end

  # What a var's type and options may be comes first (`VarGuard.hold/3`), so
  # the value is checked for the type it ends up with.
  defp cast_var(var, attrs, user, definitions) do
    case VarGuard.hold(var, attrs, definitions) do
      :refused ->
        %{change(var) | action: :ignore}

      {var, held} ->
        var
        |> cast(attrs, @var_attrs -- held)
        |> VarGuard.forget_params(held)
        |> put_var_creator(user)
        |> cast_var_options(held)
        |> validate_media_fks()
        |> validate_var_value(definitions)
        |> Brando.Content.Var.SanitizeRichText.sanitize()
        |> drop_url_link_entry()
    end
  end

  # A URL link holds no entry: switching a link to URL lets go of the one it
  # pointed to, so switching back shows none chosen.
  defp drop_url_link_entry(changeset) do
    field = &Ecto.Changeset.get_field(changeset, &1)

    if field.(:type) == :link and field.(:link_type) == :url and not is_nil(field.(:identifier_id)),
      do: put_change(changeset, :identifier_id, nil),
      else: changeset
  end

  # A restored revision's values were stored once, and print as text whatever
  # they are; one that no longer fits must not stop the restore.
  defp validate_var_value(changeset, %{restore?: true}), do: changeset

  defp validate_var_value(changeset, definitions) do
    changeset
    |> VarGuard.clear_copied_value(definitions)
    |> Brando.Content.Var.ValidateValue.validate()
    |> Brando.Color.validate_blueprint(Brando.Content.Var)
  end

  defp cast_var_options(changeset, held) do
    if :options in held, do: changeset, else: cast_embed(changeset, :options)
  end

  # `Brando.Trait.Creator` sets this on the blueprint-generated changeset, but
  # these hand-written casts never run the trait pipeline — so otherwise
  # `creator_id` would come from the client, via the hidden inputs
  # `carried_var/1` emits for an unsaved var's whole cast surface. Deriving it
  # server-side closes creator spoofing on every path at once (carried vars,
  # block recovery, ordinary validate) rather than one DOM surface at a time.
  #
  # A client-sent `creator_id` is always discarded. It is only *set* for a var
  # that does not have one yet, so an existing var keeps its original creator
  # rather than flipping to whoever edited the block last.
  defp put_var_creator(changeset, user) do
    changeset = delete_change(changeset, :creator_id)

    case {changeset.data.creator_id, user_id(user)} do
      {nil, user_id} when not is_nil(user_id) -> put_change(changeset, :creator_id, user_id)
      _ -> changeset
    end
  end

  # A row param that only names a saved row (its id, perhaps with its uid,
  # key or sync uid) carries no change: the edit session names the rows of
  # a list it did not change so. When the block no longer has a row with
  # that id (a write removed it after the diff was made), `cast_assoc/3`
  # would insert it as a new, blank row; leave it out. Rows left out of the
  # params are deleted only when the block has them, so this deletes
  # nothing. A param without an id names a row not saved yet and is left
  # alone.
  defp drop_vanished_rows(attrs, owner, relations) when is_map(attrs) do
    data = with %Ecto.Changeset{data: data} <- owner, do: data

    Enum.reduce(relations, attrs, fn relation, attrs ->
      ids = loaded_ids(data, relation)

      attrs
      |> reject_vanished_at(relation, ids)
      |> reject_vanished_at(to_string(relation), ids)
    end)
  end

  defp drop_vanished_rows(attrs, _owner, _relations), do: attrs

  defp reject_vanished_at(attrs, key, ids) do
    case attrs do
      %{^key => rows} ->
        kept = reject_vanished(rows, ids)
        attrs |> Map.put(key, kept) |> drop_sorted(key, dropped_indexes(rows, kept))

      _ ->
        attrs
    end
  end

  # Form params name rows by index and order them by a sort param, which
  # turns an index it names without a row into a new, empty one.
  @sort_params %{
    "table_rows" => "sort_table_row_ids",
    "vars" => "sort_var_ids",
    "gallery_objects" => "sort_gallery_object_ids"
  }

  defp dropped_indexes(%{} = rows, %{} = kept) when not is_struct(rows), do: Map.keys(rows) -- Map.keys(kept)
  defp dropped_indexes(_rows, _kept), do: []

  defp drop_sorted(attrs, _key, []), do: attrs

  defp drop_sorted(attrs, key, indexes) do
    sort = @sort_params[to_string(key)]
    indexes = Enum.map(indexes, &to_string/1)

    Enum.reduce([sort, sort && String.to_existing_atom(sort)], attrs, fn
      nil, attrs -> attrs
      sort, %{} = attrs when is_map_key(attrs, sort) -> Map.update!(attrs, sort, &reject_indexes(&1, indexes))
      _sort, attrs -> attrs
    end)
  end

  defp reject_indexes(order, indexes) when is_list(order), do: Enum.reject(order, &(to_string(&1) in indexes))
  defp reject_indexes(order, _indexes), do: order

  defp drop_vanished_gallery_objects(attrs, ref) when is_map(attrs) do
    data = with %Ecto.Changeset{data: data} <- ref, do: data

    gallery =
      case data do
        %{gallery: %{} = gallery} when not is_struct(gallery, Ecto.Association.NotLoaded) -> gallery
        _ -> nil
      end

    Enum.reduce(["gallery", :gallery], attrs, fn key, attrs ->
      case attrs do
        %{^key => %{} = params} when not is_struct(params) ->
          Map.put(attrs, key, drop_vanished_rows(params, gallery || %{}, [:gallery_objects]))

        _ ->
          attrs
      end
    end)
  end

  defp drop_vanished_gallery_objects(attrs, _ref), do: attrs

  defp loaded_ids(data, relation) do
    case data do
      %{^relation => rows} when is_list(rows) -> MapSet.new(rows, &to_string(&1.id))
      _ -> MapSet.new()
    end
  end

  defp reject_vanished(rows, ids) when is_list(rows), do: Enum.reject(rows, &vanished?(&1, ids))

  defp reject_vanished(%{} = rows, ids) when not is_struct(rows),
    do: rows |> Enum.reject(fn {_index, row} -> vanished?(row, ids) end) |> Map.new()

  defp reject_vanished(rows, _ids), do: rows

  defp vanished?(%{} = row, ids) when not is_struct(row) do
    keys = Enum.map(Map.keys(row), &to_string/1)
    id = Map.get(row, "id", Map.get(row, :id))

    id not in [nil, ""] and keys -- @identity_keys == [] and not MapSet.member?(ids, to_string(id))
  end

  defp vanished?(_row, _ids), do: false

  defp user_id(%{id: id}), do: id
  defp user_id(id) when is_integer(id), do: id
  defp user_id(_), do: nil

  # These FKs are castable from params — a var's whole cast surface round-trips
  # through hidden inputs while its editing UI is unrendered (`carried_var/1`),
  # and refs carry theirs so a picker selection survives. Without a declared
  # constraint, a stale or hand-edited id raises `Ecto.ConstraintError` out of
  # the repo instead of returning an invalid changeset — which in the editor
  # means the LiveView dies and takes every unsaved change with it.
  @media_fks [:image_id, :video_id, :file_id, :gallery_id, :form_id]

  defp validate_media_fks(changeset) do
    Enum.reduce(@media_fks, changeset, fn fk, acc ->
      if fk in acc.data.__struct__.__schema__(:fields) do
        foreign_key_constraint(acc, fk)
      else
        acc
      end
    end)
  end

  def ref_changeset(ref, attrs, user) do
    attrs =
      attrs
      |> drop_vanished_gallery_objects(ref)
      |> Brando.Villain.Blocks.GalleryObjectOverride.follow_order()
      |> Brando.Villain.Blocks.GalleryObjectOverride.settle()

    ref
    |> cast(attrs, [
      :name,
      :description,
      :uid,
      :sequence,
      :active,
      :collapsed,
      # All four media FKs, matching what the picker/drawer commits through
      # `update_ref_data`. `:gallery_id` was missing, so a gallery picked on a
      # ref was dropped by the cast — the same omission as the var list above.
      :image_id,
      :video_id,
      :file_id,
      :gallery_id
    ])
    |> unique_constraint(:uid)
    |> validate_media_fks()
    |> PolymorphicEmbed.cast_polymorphic_embed(:data)
    |> Brando.MarkdownSources.validate_placement(user)
    |> cast_assoc(:gallery, with: &(&1 |> Brando.Galleries.Gallery.changeset(&2, user) |> own_picture_names()))
    |> own_gallery()
  end

  # A name is of one picture of the gallery (`GalleryObject.name/1`). A new one with
  # the name of another, as a site's own code can give it, has none until it is saved,
  # and one that is saved goes by its ID.
  defp own_picture_names(%{changes: %{gallery_objects: objects}} = changeset) do
    by_id = for %{data: %{id: id, uid: nil}} = object when id != nil <- objects, kept?(object), do: "g#{id}"

    {objects, _taken} =
      Enum.map_reduce(objects, MapSet.new(by_id), fn object, taken ->
        uid = Ecto.Changeset.get_field(object, :uid)

        cond do
          uid == nil or not kept?(object) ->
            {object, taken}

          MapSet.member?(taken, uid) and uid != "g#{object.data.id}" ->
            {Ecto.Changeset.force_change(object, :uid, nil), taken}

          true ->
            {object, MapSet.put(taken, uid)}
        end
      end)

    put_in(changeset.changes.gallery_objects, objects)
  end

  defp own_picture_names(changeset), do: changeset

  defp kept?(row), do: row.action not in [:replace, :delete]

  # The form of a ref in a moved block still posts the id of its saved gallery
  # once the gallery was changed, which makes it one of the ref's own. A recovery
  # copy has both, and Ecto refuses to write them together.
  defp own_gallery(%{changes: %{gallery: %{data: %{id: nil}}, gallery_id: _}} = changeset),
    do: Ecto.Changeset.delete_change(changeset, :gallery_id)

  # Its gallery was emptied: the id it still has is that of the one it had
  defp own_gallery(%{data: %{id: nil}, params: %{"gallery" => nil}} = changeset),
    do: Ecto.Changeset.delete_change(changeset, :gallery_id)

  defp own_gallery(changeset), do: changeset
end
