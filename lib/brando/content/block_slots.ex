defmodule Brando.Content.BlockSlots do
  @moduledoc """
  Owned block collections shared by named refs and rich-text footnotes.

  Slots are internal nodes in the ordinary block tree. Ref rows address them;
  they do not own them, so replacing a ref cannot delete its content.
  """
  alias Brando.Content.Block
  alias Brando.Content.BlockSlots.Lifecycle
  alias Brando.HTML.Tree
  alias Ecto.Changeset

  def children(%{children: children}) when is_list(children), do: children
  def children(%Changeset{} = changeset), do: Changeset.get_assoc(changeset, :children, :struct)
  def children(_), do: []

  def named(owner, name) do
    Enum.find(children(owner), &(&1.type == :slot && &1.slot_kind == :region && &1.slot_name == name))
  end

  def footnotes(owner), do: Enum.filter(children(owner), &(&1.type == :slot && &1.slot_kind == :footnote))

  def build(kind, name, module_set, source, user_id, uid \\ Brando.Utils.generate_uid()) do
    %Block{
      uid: uid,
      type: :slot,
      slot_kind: kind,
      slot_name: name,
      slot_module_set: module_set || "all",
      source: source,
      creator_id: user_id,
      children: [],
      refs: [],
      vars: [],
      table_rows: [],
      block_identifiers: []
    }
    |> Changeset.change()
    |> Map.put(:action, :insert)
  end

  @doc "Modules suitable for one level of a collection. Nested collections are intentionally excluded."
  def suitable_module?(%{multi: true}), do: false
  def suitable_module?(%{parent_id: id}) when not is_nil(id), do: false

  def suitable_module?(%{refs: refs}) when is_list(refs) do
    Enum.all?(refs, fn
      %{data: %{type: "blocks"}} -> false
      %{data: %{type: "text", data: %{footnotes: true}}} -> false
      _ -> true
    end)
  end

  def suitable_module?(_), do: false

  def modules(set) when set in [nil, "", "all"] do
    case Brando.Content.list_modules(%{preload: [:refs], order: "asc sequence"}) do
      {:ok, modules} -> prepare_modules(modules)
      _ -> []
    end
  end

  def modules(set) do
    case Brando.Content.get_module_set(%{matches: %{title: set}, preload: [module_set_modules: [module: :refs]]}) do
      {:ok, set} -> set.module_set_modules |> Enum.map(& &1.module) |> prepare_modules()
      _ -> []
    end
  end

  defp prepare_modules(modules) do
    modules
    |> Enum.reject(& &1.deleted_at)
    |> Enum.filter(&suitable_module?/1)
    |> Enum.map(&Map.put(&1, :library_origin, :local))
  end

  def allowed_child?(child, allowed) do
    child.type == :module && children(child) == [] &&
      Enum.any?(allowed, &(&1.id == child.module_id && &1.library_origin == (child.module_origin || :local)))
  end

  def validate(%Changeset{} = changeset, opts \\ []) do
    if changeset.data.type == :slot || Changeset.get_field(changeset, :type) == :slot do
      changeset
      |> keep_slot_identity()
      |> Changeset.validate_required([:slot_kind, :slot_name, :slot_module_set])
      |> validate_slot_children()
    else
      changeset |> validate_owned_slots(opts) |> Lifecycle.validate_remaps()
    end
  end

  defp validate_slot_children(changeset) do
    allowed = modules(Changeset.get_field(changeset, :slot_module_set))
    retained = children(changeset.data)

    if Enum.all?(children(changeset), fn child ->
         allowed_child?(child, allowed) || Enum.any?(retained, &same_module?(&1, child))
       end) do
      changeset
    else
      Changeset.add_error(changeset, :children, "contains a module that is not allowed in this collection")
    end
  end

  # Slot identity is server-owned. A ref being renamed or switched off does
  # not re-home its old notes, and posted hidden fields cannot change policy.
  defp keep_slot_identity(changeset) do
    cond do
      Changeset.get_field(changeset, :slot_remap) not in [nil, ""] ->
        case Lifecycle.remap_claim(changeset) do
          {:ok, claim} ->
            changeset
            |> Changeset.put_change(:type, :slot)
            |> Changeset.put_change(:slot_kind, :region)
            |> Changeset.put_change(:slot_name, claim.name)
            |> Changeset.put_change(:slot_module_set, claim.set)

          :error ->
            Changeset.add_error(changeset, :slot_remap, "is not a valid region remap")
        end

      is_nil(changeset.data.id) ->
        changeset

      true ->
        Enum.reduce([:type, :slot_kind, :slot_name, :slot_module_set], changeset, fn field, cs ->
          Changeset.put_change(cs, field, Map.get(cs.data, field))
        end)
    end
  end

  defp same_module?(a, b),
    do:
      a.uid == b.uid && a.type == :module && b.type == :module &&
        a.module_id == b.module_id && a.module_origin == b.module_origin && children(b) == []

  @doc """
  True when a module ref enables this slot: a footnote slot needs a text ref with
  footnotes on, a region slot needs a blocks ref, and both must match the slot's
  name and module set.
  """
  def allowed_for_refs?(%{slot_kind: kind, slot_name: name, slot_module_set: set}, refs) do
    Enum.any?(refs, fn
      %{name: ^name, data: %{type: "text", data: %{footnotes: true, footnote_module_set: ^set}}} -> kind == :footnote
      %{name: ^name, data: %{type: "blocks", data: %{module_set: ^set}}} -> kind == :region
      _ -> false
    end)
  end

  defp validate_owned_slots(changeset, opts) do
    # Portable import allocates new instance identities for retained collections.
    # This server-only option carries their reviewed retention set; request
    # parameters cannot opt out of module/slot validation.
    retained =
      MapSet.union(MapSet.new(children(changeset.data), & &1.uid), MapSet.new(Keyword.get(opts, :retained_slot_uids, [])))

    new_slots = Enum.filter(children(changeset), &(&1.type == :slot && !MapSet.member?(retained, &1.uid)))

    if new_slots == [] do
      changeset
    else
      module =
        Brando.Content.fetch_module(
          Changeset.get_field(changeset, :module_id),
          Changeset.get_field(changeset, :module_origin) || :local
        )

      refs =
        case module do
          %{refs: refs} when is_list(refs) -> refs
          _ -> []
        end

      if Enum.all?(new_slots, &allowed_for_refs?(&1, refs)) do
        changeset
      else
        Changeset.add_error(changeset, :children, "contains a collection that is not enabled by this module’s refs")
      end
    end
  end

  @doc """
  Validates the block in an entry's join changeset for the blocks `field` of `schema`.

  Entry fields cannot remap regions, a field that only stores footnotes accepts only
  slots, and a new slot must be a footnote collection the schema's form enables for
  that field.
  """
  def validate_entry_slot(changeset, field, schema) do
    block = Changeset.get_assoc(changeset, :block, :struct)

    configured =
      if function_exported?(schema, :__form__, 0),
        do: schema.__form__() |> Brando.Blueprint.Forms.Footnotes.fields(),
        else: %{}

    note_owner? = Enum.any?(configured, fn {_name, config} -> config.blocks == field end)

    if block,
      do: validate_entry_slot_block(changeset, block, field, configured, note_owner?),
      else: changeset
  end

  defp validate_entry_slot_block(changeset, block, field, configured, note_owner?) do
    cond do
      block.slot_remap not in [nil, ""] ->
        Changeset.add_error(changeset, :block, "only module-owned regions can be remapped")

      note_owner? && block.type != :slot ->
        Changeset.add_error(changeset, :block, "this field only stores its configured footnotes")

      block.type == :slot && is_nil(block.id) ->
        if Enum.any?(configured, &footnote_config_allows?(&1, block, field)),
          do: changeset,
          else: Changeset.add_error(changeset, :block, "footnotes are not enabled for this field")

      true ->
        changeset
    end
  end

  defp footnote_config_allows?({name, config}, block, field) do
    config.enabled && config.blocks == field && to_string(name) == block.slot_name &&
      config.module_set == block.slot_module_set && block.slot_kind == :footnote
  end

  def uid_mapping(block) do
    Map.new([block | descendants(block)], &{&1.uid, Brando.Utils.generate_uid()})
  end

  defp descendants(block), do: Enum.flat_map(children(block), &[&1 | descendants(&1)])

  def remap_markers(html, mapping) when is_binary(html) do
    if String.contains?(html, "data-footnote-uid") do
      html
      |> Tree.parse_fragment()
      |> Tree.map(fn
        {tag, attrs, children} -> {tag, Enum.map(attrs, &remap_marker_attr(&1, mapping)), children}
        node -> node
      end)
      |> Tree.to_html()
    else
      html
    end
  end

  def remap_markers(value, _mapping), do: value

  defp remap_marker_attr({"data-footnote-uid", uid}, mapping), do: {"data-footnote-uid", Map.get(mapping, uid, uid)}
  defp remap_marker_attr(other, _mapping), do: other
end
