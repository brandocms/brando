defmodule Brando.Translations.Sync do
  @moduledoc """
  Computes a synchronized translation's pending version. Pure: the inputs are
  loaded entries, nothing is read or written.

  Both entries are first flattened into `{path, class, value}` rows:

    * `:text` — language-specific text (titles, block text, captions, alt text)
    * `:shared` — media selections and source-controlled values: the listed
      fields, subform fields and module variables
    * `:local` — other values; copied once, then owned by each language
    * `:structure` — membership and order of blocks, refs, vars and rows

  The payload is built from the target: matched items keep their ids and
  language-specific values, take shared values from the source, and follow the
  source's order and nesting. Items only in the source are copied in; items
  only in the target are dropped. Work is then read off the flattened rows:

    * a text path the target lacks → `:translate` (skipped when empty); with
      `translate_all: true`, every text path of the payload (a new
      translation's copy)
    * a text path in `:untranslated` → `:translate`, against the source text
      the payload takes (skipped when empty)
    * a text path whose source digest moved from the baseline → `:review`,
      unless the save was a minor correction
    * a shared path the target holds a different value for → `:shared_update`,
      or `:relinked` when the source value is the one last synchronized and
      only its links were mapped onto this language's versions

  ## Matching

  | Item | Key |
  | --- | --- |
  | Block, at any depth | `sync_uid`, else `uid` |
  | Ref | block + ref `name` (and data type) |
  | Var | block + var `key` (and type) |
  | Table row | block + row `sync_uid` |
  | Subform row | row `uid`; `Brando.Content.Var` rows by `key` |
  | Attribute / asset | field name |

  Subform collections whose rows have neither are left untouched, with a
  `skipped_relation` note. A gallery belongs to its ref, so a translation keeps
  its own gallery; its media and their order follow the source. A gallery ref
  the source adds comes with an unsaved copy of the source's gallery, which the
  translation's save inserts.
  """

  alias Brando.AI.Translation
  alias Brando.Blueprint.Assets
  alias Brando.Blueprint.Attributes
  alias Brando.Blueprint.Relations
  alias Brando.Content.Var
  alias Brando.Content.Var.FollowLinkDefault
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Query.Mutations
  alias Brando.RichText.IdentifierLinks
  alias Brando.Villain.Blocks.GalleryBlock
  alias Brando.Villain.Blocks.GalleryObjectOverride
  alias Brando.Villain.Blocks.HtmlBlock
  alias Brando.Villain.Blocks.PictureBlock
  alias Brando.Villain.Blocks.VideoBlock

  @excluded_fields ~w(id language status publish_at unpublish_at inserted_at updated_at deleted_at
                      creator_id updated_by_id edited_at content_modified_at sequence)a
  @text_inputs [:text, :textarea, :rich_text]
  # A form var follows its source too; the form is shown in each page's language.
  @media_fks [:image_id, :video_id, :file_id, :gallery_id, :form_id]
  @media_assocs [:image, :video, :file, :gallery, :form]
  # What a source-controlled module variable takes from the source.
  @var_values [:value, :value_boolean, :link_text, :link_type, :link_target_blank]

  @block_structure_fields ~w(type module_id module_origin container_id container_origin palette_id
                             palette_origin fragment_id slot_name slot_kind slot_module_set multi
                             datasource source active module_version)a

  @type row :: {String.t(), :text | :shared | :local | :structure, term()}

  @doc """
  Computes the pending version of `target` against `source`.

  `baseline` maps paths to the source digests this target was last synchronized
  with. Options: `:schema` (required), `:config` (defaults to the schema's
  `__translatable_config__/0`), `:minor`, `:translate_all`, `:baseline_texts`
  and `:identifiers`.

  `:baseline_texts` maps text paths to the source's texts of that sync
  (`baseline_texts_for/4`): a `:review` item takes its path's text as
  `source_previous`, the text before the change that raised it.

  `:translate_all` marks every text that is not empty `:translate`, as if it
  were new: the first version of a new translation, whose text is still the
  copy of the source's.

  `:untranslated` holds the text paths still to translate whose text in the
  target is a copy of the source's: the payload takes the source's text as it
  is now, and the path is `:translate` against it, not `:review`.

  `:module_uids` maps `{module_origin, module_id}` to the module's `uid`, for
  `{:module, uid, vars}` selectors in `source_controlled_fields`; a block
  whose module is not in it has no source-controlled variables.

  `:identifiers` maps each source identifier id (`identifier_ids/2`) to the
  identifier of the same content in the target's language, or to nil when that
  translation does not exist yet. Links to content follow the source, mapped
  through this; an unmapped link keeps the source-language entry and raises an
  `:awaiting_translation` item until the translation exists. Without the
  option, links are copied as they are.

  `:text_links` maps the identifier ids the target's texts link to
  (`text_link_ids/3`) for the links in rich text: to `{id, url}` of the same
  content in the target's language, to nil when that version does not exist
  yet, or not at all when the link stays as it is. A text that is the
  translation's own (one the target holds that is not in `:untranslated`, and
  none with `:translate_all`) has its links repointed
  (`Brando.RichText.IdentifierLinks.repoint/2`), with a `:relinked` item per
  entry it now links to (`<text path>/identifiers/<id>`); a link with no
  version yet stays, with an `:awaiting_translation` item
  (`<text path>/identifier/<id>`). A copy of the source's text is left as it
  is: changing it would make it look translated.

  `:fragments` maps the fragments the source's blocks embed (`fragment_ids/2`)
  to their versions in the target's language: a fragment block follows the
  source, embedding that version, or the source's fragment when it has none.

  Returns `payload` (the merged target), `work_items`
  (`%{path, kind, source_digest, source_previous, minor}`), `notes`, the
  `baseline` and `baseline_texts` to store, the payload's `paths`,
  the `fingerprint` of the payload and the `base_fingerprint` of the target.
  `changed?` is false when applying the payload would change nothing and no
  work was found.
  """
  def compute_pending(source, target, baseline, opts) do
    schema = Keyword.fetch!(opts, :schema)
    config = Keyword.get_lazy(opts, :config, fn -> schema.__translatable_config__() end)
    minor? = Keyword.get(opts, :minor, false)
    spec = spec(schema, config, Keyword.get(opts, :module_uids, %{}))

    {payload, notes} = merge(source, target, spec)
    {payload, awaiting} = resolve_identifiers(payload, spec, Keyword.get(opts, :identifiers))
    {payload, awaiting} = resolve_tree(payload, target, spec, Keyword.get(opts, :entries), awaiting)
    payload = resolve_fragments(payload, spec, Keyword.get(opts, :fragments))
    untranslated = Keyword.get(opts, :untranslated, MapSet.new())
    payload = reseed(payload, source, spec, untranslated)

    source_rows = flatten(source, spec)
    target_rows = flatten(target, spec)

    own_texts =
      if Keyword.get(opts, :translate_all, false),
        do: MapSet.new(),
        else: for({path, :text, _} <- target_rows, not MapSet.member?(untranslated, path), into: MapSet.new(), do: path)

    {payload, link_items} = repoint_text_links(payload, spec, own_texts, Keyword.get(opts, :text_links))
    payload_rows = flatten(payload, spec)

    work =
      work_items(source_rows, target_rows, payload_rows, baseline || %{},
        baseline_texts: Keyword.get(opts, :baseline_texts) || %{},
        minor?: minor?,
        translate_all?: Keyword.get(opts, :translate_all, false),
        untranslated: untranslated
      )

    work_items = work ++ awaiting ++ link_items
    fingerprint = fingerprint(payload_rows)
    base_fingerprint = fingerprint(target_rows)

    %{
      payload: payload,
      work_items: work_items,
      notes: notes,
      baseline: baseline(source_rows),
      baseline_texts: baseline_texts(source_rows),
      paths: MapSet.new(payload_rows, &elem(&1, 0)),
      source_fingerprint: fingerprint(source_rows),
      fingerprint: fingerprint,
      base_fingerprint: base_fingerprint,
      changed?: fingerprint != base_fingerprint or work_items != []
    }
  end

  @doc """
  The fingerprint `compute_pending/4` records as a target's `base_fingerprint`:
  a pending version whose base no longer matches was computed against content
  the target has since replaced.
  """
  def base_fingerprint(entry, schema, module_uids \\ %{}) do
    fingerprint(flatten(entry, spec(schema, schema.__translatable_config__(), module_uids)))
  end

  @doc """
  The keys of an entry a pending version decides: what is compared, with the
  source and with the translation the version was computed for
  (`base_fingerprint/3`). The rest is the translation's own as it is saved,
  since a change to it makes no pending version stale: its status and dates,
  its place in a listing, who wrote it, and a relation or an asset the source
  does not control.
  """
  def pending_keys(schema) do
    spec = spec(schema, schema.__translatable_config__(), %{})
    relations = spec.belongs_to ++ spec.tree

    Enum.map(spec.fields, &elem(&1, 0)) ++
      relations ++
      Enum.map(relations, &:"#{&1}_id") ++
      spec.blocks_fields ++ for(%{key: key, name: name} <- spec.subforms, not is_nil(key), do: name)
  end

  @doc "The baseline digests for `entry` as a source: one per text and shared path."
  def baseline_for(entry, schema, config \\ nil, module_uids \\ %{}) do
    config = config || schema.__translatable_config__()
    entry |> flatten(spec(schema, config, module_uids)) |> baseline()
  end

  @doc """
  The texts `compute_pending/4` keeps beside the baseline for `entry` as a
  source: its text paths' texts, for a review's `source_previous`.
  """
  def baseline_texts_for(entry, schema, config \\ nil, module_uids \\ %{}) do
    config = config || schema.__translatable_config__()
    entry |> flatten(spec(schema, config, module_uids)) |> baseline_texts()
  end

  @doc "Flattens an entry into `{path, class, value}` rows, in document order."
  def flatten_entry(entry, schema, config \\ nil, module_uids \\ %{}) do
    flatten(entry, spec(schema, config || schema.__translatable_config__(), module_uids))
  end

  # Not compared when a translation is saved: the editor does not carry them
  # for new blocks, and neither changes what the block is.
  @unowned_block_fields [:module_version, :source]

  @doc """
  The rows of `entry` a synchronized translation may not change: structure
  (block and row membership, order, nesting, modules) and shared values
  (media, links, source-controlled fields). Two versions of a translation
  whose owned rows are equal differ only in text and language-specific values.
  """
  def owned_rows(entry, schema, config \\ nil, module_uids \\ %{}) do
    entry
    |> flatten_entry(schema, config, module_uids)
    |> Enum.flat_map(fn
      {path, :structure, %{} = structure} -> [{path, :structure, Map.drop(structure, @unowned_block_fields)}]
      {_path, class, _value} = row when class in [:structure, :shared] -> [row]
      _ -> []
    end)
  end

  @doc "The `{module_origin, module_id}` of every block in `entries`, at any depth."
  def module_refs(entries, schema) do
    fields =
      if Code.ensure_loaded?(schema) and function_exported?(schema, :__blocks_fields__, 0),
        do: Enum.map(schema.__blocks_fields__(), &:"entry_#{&1.name}"),
        else: []

    entries
    |> Enum.flat_map(fn entry -> Enum.flat_map(fields, &(entry |> Map.get(&1) |> loaded())) end)
    |> Enum.flat_map(&block_module_refs(&1.block))
    |> Enum.uniq()
  end

  defp block_module_refs(block) do
    own = if block.module_id, do: [{block.module_origin || :local, block.module_id}], else: []
    own ++ Enum.flat_map(loaded(block.children), &block_module_refs/1)
  end

  @doc "The ids of every identifier `entry` links to, from blocks and var relations."
  def identifier_ids(entry, schema, config \\ nil) do
    spec = spec(schema, config || schema.__translatable_config__(), %{})

    block_ids =
      Enum.flat_map(spec.blocks_fields, fn field ->
        entry |> Map.get(field) |> loaded() |> Enum.flat_map(&block_identifier_ids(&1.block))
      end)

    var_ids = spec |> var_relations() |> Enum.flat_map(&(entry |> Map.get(&1) |> loaded())) |> var_identifier_ids()
    Enum.uniq(block_ids ++ var_ids)
  end

  defp block_identifier_ids(block) do
    Enum.map(loaded(block.block_identifiers), & &1.identifier_id) ++
      var_identifier_ids(loaded(block.vars) ++ Enum.flat_map(loaded(block.table_rows), &loaded(&1.vars))) ++
      Enum.flat_map(loaded(block.children), &block_identifier_ids/1)
  end

  defp var_identifier_ids(vars), do: for(var <- vars, id = linked_identifier_id(var), do: id)

  # The entry a link points to as the page renders it (`Var.link_target/1`):
  # none for a URL link, whatever identifier its row still holds.
  defp linked_identifier_id(var) do
    case Var.link_target(var) do
      {:identifier, id} -> id
      _ -> nil
    end
  end

  defp var_relations(spec), do: for(%{key: :key, name: name} <- spec.subforms, do: name)

  @doc "The ids of every identifier the links in `entry`'s texts point to (`Brando.RichText.IdentifierLinks`)."
  def text_link_ids(entry, schema, module_uids \\ %{}) do
    entry
    |> flatten(spec(schema, schema.__translatable_config__(), module_uids))
    |> Enum.flat_map(fn
      {_path, :text, value} -> IdentifierLinks.ids(value)
      _row -> []
    end)
    |> Enum.uniq()
  end

  @doc "A gallery ref's text for one of its pictures, by the path of its work item below the block."
  def gallery_text(ref, path) do
    case List.keyfind(flatten_ref(ref, "block"), Enum.join(["block" | path], "/"), 0) do
      {_path, :text, text} -> {:ok, text}
      _ -> :error
    end
  end

  @doc "A short, stable digest of any term."
  def digest(term) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(term, [:deterministic]))
    |> binary_part(0, 12)
    |> Base.url_encode64(padding: false)
  end

  # --- Spec -------------------------------------------------------------------

  defp spec(schema, config, module_uids) do
    attributes = Enum.map(Attributes.__attributes__(schema), & &1.name)
    text_fields = Translation.translatable_text_fields(schema)
    source_controlled = config.source_controlled_fields

    # Assets follow the source unless the schema gives them to each language
    assets =
      for %{type: type, name: name} <- Assets.__assets__(schema),
          type in [:image, :file, :video, :gallery],
          name not in Map.get(config, :language_controlled_fields, []),
          do: name

    relations = Relations.__relations__(schema)

    tree = tree_relations(schema, config)

    shared_relations =
      for %{type: :belongs_to, name: name} <- relations, name in source_controlled, name not in tree, do: name

    fields = Enum.flat_map(attributes -- @excluded_fields, &field_class(&1, source_controlled, text_fields))

    blocks_fields =
      if Code.ensure_loaded?(schema) and function_exported?(schema, :__blocks_fields__, 0),
        do: Enum.map(schema.__blocks_fields__(), &:"entry_#{&1.name}"),
        else: []

    controlled_subforms = Map.get(config, :source_controlled_subform_fields, %{})
    controlled_vars = Map.get(config, :source_controlled_module_vars, %{})

    %{
      schema: schema,
      fields: fields,
      belongs_to: Enum.uniq(assets ++ shared_relations),
      tree: tree,
      blocks_fields: blocks_fields,
      subforms: Enum.map(subforms(schema, relations), &Map.put(&1, :shared, Map.get(controlled_subforms, &1.name, []))),
      controlled_vars: &Map.get(controlled_vars, module_uids[{&1.module_origin || :local, &1.module_id}], [])
    }
  end

  defp field_class(name, source_controlled, text_fields) do
    cond do
      String.starts_with?(to_string(name), "rendered_") -> []
      name in source_controlled -> [{name, :shared}]
      name in text_fields -> [{name, :text}]
      true -> [{name, :local}]
    end
  end

  defp subforms(schema, relations) do
    subform_text = subform_text_fields(schema)

    for %{type: type, name: name, opts: opts} <- relations,
        type in [:has_many, :embeds_many],
        type == :embeds_many or Map.get(opts, :cast) == true,
        is_atom(opts[:module]) and opts[:module] != :blocks do
      module = opts[:module]

      key =
        cond do
          module == Var -> :key
          :uid in module.__schema__(:fields) -> :uid
          true -> nil
        end

      related_key =
        case schema.__schema__(:association, name) do
          %{related_key: related_key} -> related_key
          _ -> nil
        end

      %{name: name, module: module, key: key, related_key: related_key, text: Map.get(subform_text, name, [])}
    end
  end

  defp subform_text_fields(schema) do
    case schema.__form__() do
      %{tabs: tabs} ->
        for tab <- tabs,
            fieldset <- tab.fields,
            %Brando.Blueprint.Forms.Subform{name: name, sub_fields: sub_fields} <- fieldset.fields,
            into: %{} do
          {name,
           for(%Brando.Blueprint.Forms.Input{type: type, name: field} <- sub_fields, type in @text_inputs, do: field)}
        end

      _ ->
        %{}
    end
  end

  # --- Flatten ----------------------------------------------------------------

  defp flatten(entry, spec) do
    field_rows =
      Enum.map(spec.fields, fn {name, class} -> {to_string(name), class, Map.get(entry, name)} end)

    asset_rows =
      Enum.map(spec.belongs_to ++ spec.tree, fn name -> {to_string(name), :shared, Map.get(entry, :"#{name}_id")} end)

    block_rows =
      Enum.flat_map(spec.blocks_fields, fn field ->
        entry_blocks = loaded(Map.get(entry, field))
        blocks = Enum.map(entry_blocks, & &1.block)
        identities = identities(blocks)
        prefix = to_string(field)

        [
          {prefix, :structure, Enum.map(blocks, &identities[&1.uid])}
          | Enum.flat_map(blocks, &flatten_block(&1, prefix, identities, spec))
        ]
      end)

    subform_rows = Enum.flat_map(spec.subforms, &flatten_subform(entry, &1))

    field_rows ++ asset_rows ++ block_rows ++ subform_rows
  end

  # Paths are `<field>/<identity>` at every depth: nesting is recorded in the
  # parent's structure row, so moving a block does not change its paths.
  defp flatten_block(block, parent_prefix, identities, spec) do
    prefix = "#{parent_prefix}/#{identities[block.uid]}"
    children = loaded(block.children)
    refs = loaded(block.refs)
    vars = loaded(block.vars)
    rows = loaded(block.table_rows)
    row_ids = row_identities(rows)

    structure =
      block
      |> Map.take(@block_structure_fields)
      |> Map.merge(%{
        children: Enum.map(children, &identities[&1.uid]),
        refs: Enum.map(refs, &{&1.name, ref_type(&1)}),
        vars: Enum.map(vars, &{&1.key, &1.type}),
        rows: Enum.map(rows, &row_ids[&1])
      })

    identifiers = {prefix <> "/identifiers", :shared, Enum.map(loaded(block.block_identifiers), & &1.identifier_id)}

    [{prefix, :structure, structure}, identifiers] ++
      Enum.flat_map(refs, &flatten_ref(&1, prefix)) ++
      Enum.flat_map(vars, &flatten_var(&1, "#{prefix}/vars", &1.key in spec.controlled_vars.(block))) ++
      Enum.flat_map(rows, fn row ->
        Enum.flat_map(loaded(row.vars), &flatten_var(&1, "#{prefix}/rows/#{row_ids[row]}/vars"))
      end) ++
      flatten_identifier_metas(block, prefix) ++
      Enum.flat_map(children, &flatten_block(&1, parent_prefix, identities, spec))
  end

  defp flatten_ref(ref, block_prefix) do
    prefix = "#{block_prefix}/refs/#{ref.name}"
    media = {prefix <> "/media", :shared, Map.take(ref, [:image_id, :video_id, :file_id])}

    data_rows =
      case ref.data do
        %wrapper{data: data} -> flatten_ref_data(wrapper, ref, data, prefix)
        _ -> []
      end

    [media | data_rows]
  end

  defp flatten_ref_data(wrapper, ref, data, prefix) do
    cond do
      wrapper in Translation.text_ref_wrapper_types() ->
        [{prefix <> "/text", :text, Map.get(data, :text)}]

      # An HTML ref's template is a superuser's markup, not text to
      # translate; its `text` parameters' values are.
      wrapper == HtmlBlock ->
        flatten_html(data, prefix)

      wrapper == PictureBlock ->
        for field <- [:title, :credits, :alt], do: {"#{prefix}/#{field}", :text, Map.get(data, field)}

      wrapper == VideoBlock ->
        [{prefix <> "/title", :text, Map.get(data, :title)}]

      wrapper == GalleryBlock ->
        flatten_gallery(ref, data, prefix)

      true ->
        [{prefix <> "/data", :local, data}]
    end
  end

  defp flatten_html(data, prefix) do
    values = data.values || %{}

    text_values =
      for {key, :text} <- HtmlBlock.params_by_key(data),
          do: {"#{prefix}/values/#{key}", :text, Map.get(values, key)}

    [{prefix <> "/data", :local, data} | text_values]
  end

  defp flatten_gallery(ref, data, prefix) do
    overrides =
      for override <- data.gallery_object_overrides || [],
          key = GalleryObjectOverride.media_key(override),
          key != nil,
          field <- [:title, :credits, :alt, :caption] do
        path = media_key_string(key, GalleryObjectOverride.placement(override))
        {"#{prefix}/gallery/#{path}/#{field}", :text, Map.get(override, field)}
      end

    [{prefix <> "/gallery", :shared, gallery_media(ref)} | overrides]
  end

  defp gallery_media(%{gallery: %{gallery_objects: objects}}) when is_list(objects) do
    Enum.map(objects, fn object -> {object.image_id, object.video_id} end)
  end

  defp gallery_media(_), do: nil

  # A media the gallery holds more than once has an override per placement
  defp media_key_string({type, id}, nil), do: "#{type || "any"}:#{id}"
  defp media_key_string({type, id}, placement), do: "#{type || "any"}:#{id}@#{placement}"

  defp flatten_var(var, parent_prefix, controlled? \\ false) do
    prefix = "#{parent_prefix}/#{var.key}"
    # A link's kind (an entry or a URL) follows the source like its target does
    media =
      {prefix <> "/media", :shared,
       var |> Map.take(@media_fks ++ link_kind(var)) |> Map.put(:identifier_id, linked_identifier_id(var))}

    values =
      cond do
        controlled? ->
          [{prefix <> "/value", :shared, Map.take(var, @var_values)}]

        var.type in Translation.translatable_var_types() ->
          [{prefix <> "/value", :text, var.value}]

        # A typed URL is often language-specific (a /no/ path, a localized
        # site), so it is text: kept per language, reviewed when the source's
        # changes, and started from the source's when the link is new
        # An empty link reads as a URL whatever its kind: that is only the tab
        # its dialog opens on, which a module save can move (`FollowLinkDefault`)
        var.type == :link and (var.link_type == :url or FollowLinkDefault.empty_link?(var)) ->
          [{prefix <> "/link_text", :text, var.link_text}, {prefix <> "/url", :text, var.value}]

        var.type == :link ->
          [{prefix <> "/link_text", :text, var.link_text}]

        true ->
          [{prefix <> "/value", :local, Map.take(var, [:value, :value_boolean])}]
      end

    [media | values]
  end

  defp link_kind(%{type: :link}), do: [:link_type]
  defp link_kind(_var), do: []

  defp flatten_identifier_metas(%{identifier_metas: metas}, prefix) when is_map(metas) do
    for {identifier, fields} <- Enum.sort(metas), is_map(fields), {field, value} <- Enum.sort(fields) do
      {"#{prefix}/identifier_metas/#{identifier}/#{field}", :text, value}
    end
  end

  defp flatten_identifier_metas(_, _), do: []

  defp flatten_subform(_entry, %{key: nil}), do: []

  defp flatten_subform(entry, %{name: name, key: :key}) do
    vars = loaded(Map.get(entry, name))
    [{to_string(name), :structure, Enum.map(vars, & &1.key)} | Enum.flat_map(vars, &flatten_var(&1, to_string(name)))]
  end

  defp flatten_subform(entry, %{name: name, key: key, text: text, module: module, related_key: related_key} = subform) do
    rows = loaded(Map.get(entry, name))
    fields = module.__schema__(:fields) -- [:id, key, related_key, :sequence, :inserted_at, :updated_at]

    [
      {to_string(name), :structure, Enum.map(rows, &Map.get(&1, key))}
      | Enum.flat_map(rows, fn row ->
          for field <- fields do
            class =
              cond do
                field in subform.shared -> :shared
                field in text -> :text
                true -> :local
              end

            {"#{name}/#{Map.get(row, key)}/#{field}", class, Map.get(row, field)}
          end
        end)
    ]
  end

  @doc """
  Gives each new ref of a pending version's `payload` (a ref without an id)
  that holds a saved gallery an unsaved copy of it, as `compute_pending/4`
  does. A version stored before it did holds the source's gallery there,
  which the translation's save would refuse.
  """
  def own_new_ref_galleries(payload), do: update_blocks(payload, &own_block_galleries/1)

  defp update_blocks(%schema{} = payload, fun) do
    Enum.reduce(blocks_fields(schema), payload, fn field, payload ->
      update_loaded(payload, field, &%{&1 | block: fun.(&1.block)})
    end)
  end

  defp blocks_fields(schema) do
    if Code.ensure_loaded?(schema) and function_exported?(schema, :__blocks_fields__, 0),
      do: Enum.map(schema.__blocks_fields__(), &:"entry_#{&1.name}"),
      else: []
  end

  defp own_block_galleries(%{refs: refs, children: children} = block) do
    refs =
      if is_list(refs) do
        Enum.map(refs, fn
          %{id: nil, gallery: %Gallery{id: id} = gallery} = ref when not is_nil(id) -> own_gallery(ref, gallery)
          ref -> ref
        end)
      else
        refs
      end

    children = if is_list(children), do: Enum.map(children, &own_block_galleries/1), else: children
    %{block | refs: refs, children: children}
  end

  defp own_block_galleries(block), do: block

  @doc """
  `payload`, a pending version's content, where the blocks and refs the source has
  added have the uids they had in `before`, the content of the version it replaces.
  An editor who has that one open can have typed in them, and gets the next one too.
  A uid that is `taken` is a stored row's, also when no entry shows the row any more.
  """
  def keep_new_uids(%schema{} = payload, before, taken?) do
    Enum.reduce(blocks_fields(schema), payload, fn field, payload ->
      [ids, before_ids] = for entry <- [payload, before], do: entry |> field_blocks(field) |> identities()
      ctx = %{ids: ids, before: before |> field_blocks(field) |> index_blocks(before_ids), taken?: taken?}
      update_loaded(payload, field, &%{&1 | block: keep_block_uids(&1.block, ctx)})
    end)
  end

  defp field_blocks(entry, field), do: for(join <- loaded(Map.get(entry, field)), do: join.block)

  defp keep_block_uids(block, ctx) do
    block = update_loaded(block, :children, &keep_block_uids(&1, ctx))

    with %{id: id, uid: uid} = before <- ctx.before[ctx.ids[block.uid]], false <- is_nil(id) and ctx.taken?.(uid) do
      refs = Map.new(loaded(before.refs), &{{&1.name, ref_type(&1)}, &1})
      block |> keep_uid(before) |> update_loaded(:refs, &keep_uid(&1, refs[{&1.name, ref_type(&1)}]))
    else
      _ -> block
    end
  end

  # A stored row has its own, and no new one gets that of a row that was stored
  defp keep_uid(%{id: nil} = new, %{id: nil, uid: uid}), do: %{new | uid: uid}
  defp keep_uid(row, _before), do: row

  # What each language sets on a block of its own, and no version compares: a
  # change to one makes no pending version stale
  @own_block_fields [:anchor, :description, :collapsed]

  @doc """
  `payload`, a pending version's content, with the settings its blocks have in
  `entry`, the translation as it is saved now: the anchor and description of a
  block with the same uid, whether it is collapsed, and the settings, not the
  texts, of its text, picture, video and gallery refs. They are the
  translation's own, and the version holds them as they were when it was
  computed.
  """
  def keep_block_settings(payload, %schema{} = entry) do
    saved =
      for field <- blocks_fields(schema),
          join <- loaded(Map.get(entry, field)),
          block <- block_tree(join.block),
          into: %{},
          do: {block.uid, block}

    if saved == %{}, do: payload, else: update_blocks(payload, &keep_settings(&1, saved))
  end

  defp block_tree(block), do: [block | Enum.flat_map(loaded(block.children), &block_tree/1)]

  defp keep_settings(block, saved) do
    block = update_loaded(block, :children, &keep_settings(&1, saved))

    case saved[block.uid] do
      nil ->
        block

      own ->
        refs = Map.new(loaded(own.refs), &{{&1.name, ref_type(&1)}, &1})

        block
        |> Map.merge(Map.take(own, own_fields(block, own)))
        |> update_loaded(:refs, &keep_ref_settings(&1, refs[{&1.name, ref_type(&1)}]))
    end
  end

  # The version names its module by its id. The saved block has it loaded.
  defp own_fields(%{module_id: id, module_origin: origin}, %{module_id: id, module_origin: origin}),
    do: [:module | @own_block_fields]

  defp own_fields(_block, _own), do: @own_block_fields

  defp keep_ref_settings(%{data: %wrapper{data: %{} = data} = block} = ref, %{data: %wrapper{data: %{} = own}}) do
    case ref_texts(wrapper) do
      nil -> ref
      texts -> %{ref | data: %{block | data: Map.merge(own, Map.take(data, texts))}}
    end
  end

  defp keep_ref_settings(ref, _own), do: ref

  # The rest of the data is settings. A ref of another type is compared whole.
  defp ref_texts(wrapper) do
    cond do
      wrapper in Translation.text_ref_wrapper_types() -> [:text]
      wrapper == PictureBlock -> [:title, :credits, :alt]
      wrapper == VideoBlock -> [:title]
      # They follow their place in the gallery, which follows the source's
      wrapper == GalleryBlock -> [:gallery_object_overrides]
      true -> nil
    end
  end

  # --- Reseed ---------------------------------------------------------------

  # Text still to translate takes the source's current text: what the
  # translation holds there is an earlier copy of it. Writes the same paths
  # `flatten/2` reads; a path the payload lacks is left alone.
  defp reseed(payload, source, spec, untranslated) do
    texts =
      for {path, :text, value} <- flatten(source, spec), MapSet.member?(untranslated, path), into: %{}, do: {path, value}

    if texts == %{}, do: payload, else: put_texts(payload, spec, texts)
  end

  @doc """
  Writes `texts` (`%{path => text}`, paths as `flatten_entry/4` gives them)
  into `entry`, at the paths `flatten_entry/4` reads. A path the entry lacks,
  or a source-controlled variable's, is left alone.
  """
  def put_entry_texts(entry, schema, texts, module_uids \\ %{}) do
    put_texts(entry, spec(schema, schema.__translatable_config__(), module_uids), texts)
  end

  defp put_texts(entry, spec, texts) do
    entry =
      Enum.reduce(spec.fields, entry, fn
        {name, :text}, acc -> put_text(acc, name, texts, to_string(name))
        _field, acc -> acc
      end)

    entry =
      Enum.reduce(spec.blocks_fields, entry, fn field, acc ->
        case Map.get(acc, field) do
          joins when is_list(joins) ->
            identities = identities(Enum.map(joins, & &1.block))
            ctx = %{identities: identities, texts: texts, spec: spec}
            Map.put(acc, field, Enum.map(joins, &%{&1 | block: put_block_texts(&1.block, to_string(field), ctx)}))

          _ ->
            acc
        end
      end)

    Enum.reduce(spec.subforms, entry, &put_subform_texts(&2, &1, texts))
  end

  defp put_text(struct, field, texts, path) do
    case Map.fetch(texts, path) do
      {:ok, value} -> Map.put(struct, field, value)
      :error -> struct
    end
  end

  defp put_block_texts(block, parent_prefix, ctx) do
    prefix = "#{parent_prefix}/#{ctx.identities[block.uid]}"
    controlled = ctx.spec.controlled_vars.(block)

    block
    |> update_loaded(:refs, &put_ref_texts(&1, prefix, ctx.texts))
    |> update_loaded(:vars, &put_var_texts(&1, "#{prefix}/vars", ctx.texts, &1.key in controlled))
    |> update_rows(prefix, ctx.texts)
    |> put_identifier_metas(prefix, ctx.texts)
    |> update_loaded(:children, &put_block_texts(&1, parent_prefix, ctx))
  end

  defp update_loaded(struct, field, fun) do
    case Map.get(struct, field) do
      list when is_list(list) -> Map.put(struct, field, Enum.map(list, fun))
      _ -> struct
    end
  end

  defp update_rows(%{table_rows: rows} = block, prefix, texts) when is_list(rows) do
    ids = row_identities(rows)

    rows =
      Enum.map(rows, fn row ->
        update_loaded(row, :vars, &put_var_texts(&1, "#{prefix}/rows/#{ids[row]}/vars", texts, false))
      end)

    %{block | table_rows: rows}
  end

  defp update_rows(block, _prefix, _texts), do: block

  defp put_identifier_metas(%{identifier_metas: metas} = block, prefix, texts) when is_map(metas) do
    metas =
      Map.new(metas, fn
        {identifier, fields} when is_map(fields) ->
          {identifier,
           Map.new(fields, fn {field, value} ->
             {field, Map.get(texts, "#{prefix}/identifier_metas/#{identifier}/#{field}", value)}
           end)}

        other ->
          other
      end)

    %{block | identifier_metas: metas}
  end

  defp put_identifier_metas(block, _prefix, _texts), do: block

  defp put_ref_texts(%{data: %wrapper{data: data} = wrapped} = ref, block_prefix, texts) when is_map(data) do
    prefix = "#{block_prefix}/refs/#{ref.name}"
    %{ref | data: %{wrapped | data: put_ref_data_texts(wrapper, data, prefix, texts)}}
  end

  defp put_ref_texts(ref, _block_prefix, _texts), do: ref

  defp put_ref_data_texts(wrapper, data, prefix, texts) do
    cond do
      wrapper in Translation.text_ref_wrapper_types() ->
        put_text(data, :text, texts, prefix <> "/text")

      wrapper == HtmlBlock ->
        put_html_values(data, prefix, texts)

      wrapper == PictureBlock ->
        Enum.reduce([:title, :credits, :alt], data, &put_text(&2, &1, texts, "#{prefix}/#{&1}"))

      wrapper == VideoBlock ->
        put_text(data, :title, texts, prefix <> "/title")

      wrapper == GalleryBlock ->
        update_loaded(data, :gallery_object_overrides, &put_override_texts(&1, prefix, texts))

      true ->
        data
    end
  end

  # Only the values of the template's `text` parameters
  defp put_html_values(data, prefix, texts) do
    values = data.values || %{}

    updated =
      for {key, :text} <- HtmlBlock.params_by_key(data), reduce: values do
        acc -> put_text(acc, key, texts, "#{prefix}/values/#{key}")
      end

    if updated == values, do: data, else: %{data | values: updated}
  end

  defp put_override_texts(override, prefix, texts) do
    case GalleryObjectOverride.media_key(override) do
      nil ->
        override

      key ->
        path = "#{prefix}/gallery/#{media_key_string(key, GalleryObjectOverride.placement(override))}"
        Enum.reduce([:title, :credits, :alt, :caption], override, &put_text(&2, &1, texts, "#{path}/#{&1}"))
    end
  end

  defp put_var_texts(var, _parent_prefix, _texts, true = _controlled?), do: var

  defp put_var_texts(var, parent_prefix, texts, _controlled?) do
    prefix = "#{parent_prefix}/#{var.key}"

    cond do
      var.type in Translation.translatable_var_types() ->
        put_text(var, :value, texts, prefix <> "/value")

      var.type == :link and (var.link_type == :url or FollowLinkDefault.empty_link?(var)) ->
        var |> put_text(:link_text, texts, prefix <> "/link_text") |> put_text(:value, texts, prefix <> "/url")

      var.type == :link ->
        put_text(var, :link_text, texts, prefix <> "/link_text")

      true ->
        var
    end
  end

  defp put_subform_texts(entry, %{key: nil}, _texts), do: entry

  defp put_subform_texts(entry, %{name: name, key: :key}, texts),
    do: update_loaded(entry, name, &put_var_texts(&1, to_string(name), texts, false))

  defp put_subform_texts(entry, %{name: name, key: key, text: text}, texts) do
    update_loaded(entry, name, fn row ->
      Enum.reduce(text, row, &put_text(&2, &1, texts, "#{name}/#{Map.get(row, key)}/#{&1}"))
    end)
  end

  # --- Merge ------------------------------------------------------------------

  defp merge(source, target, spec) do
    payload =
      Enum.reduce(spec.fields, target, fn
        {name, :shared}, acc -> Map.put(acc, name, Map.get(source, name))
        _, acc -> acc
      end)

    payload =
      Enum.reduce(spec.belongs_to, payload, fn name, acc ->
        acc
        |> Map.put(:"#{name}_id", Map.get(source, :"#{name}_id"))
        |> Map.put(name, Map.get(source, name))
      end)

    {payload, block_notes} =
      Enum.reduce(spec.blocks_fields, {payload, []}, fn field, {acc, notes} ->
        {entry_blocks, field_notes} =
          merge_entry_blocks(Map.get(source, field), Map.get(target, field), target, spec.controlled_vars)

        {Map.put(acc, field, entry_blocks), notes ++ field_notes}
      end)

    # A tree relation takes the source's value here; `resolve_tree/4` maps it
    # onto the version in the target's language.
    payload =
      Enum.reduce(spec.tree, payload, fn name, acc ->
        acc
        |> Map.put(:"#{name}_id", Map.get(source, :"#{name}_id"))
        |> Map.put(name, Map.get(struct(spec.schema), name))
      end)

    {payload, subform_notes} =
      Enum.reduce(spec.subforms, {payload, []}, fn subform, {acc, notes} ->
        case merge_subform(source, target, subform) do
          {:ok, rows} -> {Map.put(acc, subform.name, rows), notes}
          :skipped -> {acc, notes ++ [%{"kind" => "skipped_relation", "path" => to_string(subform.name)}]}
        end
      end)

    {payload, block_notes ++ subform_notes}
  end

  defp merge_entry_blocks(source_entry_blocks, target_entry_blocks, target, controlled_vars) do
    source_entry_blocks = loaded(source_entry_blocks)
    target_entry_blocks = loaded(target_entry_blocks)

    source_ids = identities(Enum.map(source_entry_blocks, & &1.block))
    target_blocks = Enum.map(target_entry_blocks, & &1.block)
    target_ids = identities(target_blocks)
    target_index = index_blocks(target_blocks, target_ids)
    target_joins = Map.new(target_entry_blocks, &{target_ids[&1.block.uid], &1})
    ctx = %{source_ids: source_ids, target_index: target_index, controlled_vars: controlled_vars}

    {entry_blocks, notes} =
      Enum.map_reduce(source_entry_blocks, [], fn source_join, notes ->
        identity = source_ids[source_join.block.uid]
        {block, block_notes} = merge_block(source_join.block, ctx)

        join =
          case target_joins[identity] do
            nil ->
              %{source_join | id: nil, entry_id: target.id, block_id: nil}
              |> put_in([Access.key(:__meta__), Access.key(:state)], :built)

            target_join ->
              target_join
          end

        {%{join | sequence: source_join.sequence, block: block}, notes ++ block_notes}
      end)

    {entry_blocks, notes}
  end

  defp merge_block(source_block, ctx) do
    identity = ctx.source_ids[source_block.uid]
    source_children = loaded(source_block.children)

    {children, child_notes} =
      Enum.map_reduce(source_children, [], fn child, notes ->
        {merged, merged_notes} = merge_block(child, ctx)
        {merged, notes ++ merged_notes}
      end)

    case ctx.target_index[identity] do
      nil ->
        block =
          %{source_block | children: []}
          |> Mutations.duplicate_block(true)
          |> Map.merge(%{sync_uid: identity, children: children})
          |> Map.update!(:refs, fn refs -> Enum.map(loaded(refs), &own_gallery(&1, &1.gallery)) end)

        {block, child_notes}

      target_block ->
        refs = merge_refs(loaded(source_block.refs), loaded(target_block.refs))

        block =
          target_block
          |> Map.merge(Map.take(source_block, @block_structure_fields))
          |> Map.merge(%{
            sequence: source_block.sequence,
            children: children,
            refs: refs,
            block_identifiers: Enum.map(loaded(source_block.block_identifiers), &new_block_identifier/1),
            vars: merge_vars(loaded(source_block.vars), loaded(target_block.vars), ctx.controlled_vars.(source_block)),
            table_rows: merge_rows(loaded(source_block.table_rows), loaded(target_block.table_rows))
          })

        {block, child_notes}
    end
  end

  defp merge_refs(source_refs, target_refs) do
    target_by_name = Map.new(target_refs, &{{&1.name, ref_type(&1)}, &1})

    Enum.map(source_refs, fn source_ref ->
      case target_by_name[{source_ref.name, ref_type(source_ref)}] do
        nil ->
          source_ref |> clone_ref() |> own_gallery(source_ref.gallery)

        target_ref ->
          target_ref
          |> Map.merge(Map.take(source_ref, [:sequence, :active, :image_id, :image, :video_id, :video, :file_id, :file]))
          |> merge_gallery(source_ref)
      end
    end)
  end

  # A ref without a gallery takes a copy of the source's
  defp merge_gallery(%{gallery: nil, gallery_id: nil} = ref, %{gallery: %Gallery{} = gallery}),
    do: own_gallery(ref, gallery)

  # The translation keeps its own gallery — galleries belong to their ref — but
  # its contents follow the source: same media, same order. Objects already in
  # it keep their ids; the rest are new. Captions and alt text live in the ref's
  # overrides and stay the translation's. Objects are matched in order first,
  # so of a media the gallery holds more than once, the placement the source
  # removed is the one the translation loses, and its overrides follow their
  # placements (`GalleryObjectOverride.follow_objects/3`). A new object has the
  # name it has in the source, unless one of the translation's has it already.
  defp merge_gallery(%{gallery: %{gallery_objects: target_objects} = gallery} = ref, %{
         gallery: %{gallery_objects: source_objects}
       })
       when is_list(target_objects) and is_list(source_objects) do
    matches = match_gallery_objects(source_objects, target_objects)

    kept = Map.new(matches, fn {index, target_index} -> {index, Enum.at(target_objects, target_index)} end)
    names = MapSet.new(kept, fn {_index, object} -> GalleryObject.name(object) end)

    {objects, _names} =
      source_objects
      |> Enum.with_index()
      |> Enum.map_reduce(names, fn
        {_source_object, index}, names when is_map_key(kept, index) ->
          {%{kept[index] | sequence: index}, names}

        {source_object, index}, names ->
          uid = GalleryObjectOverride.unique_uid(source_object, names)
          {%{clone(source_object) | uid: uid, gallery_id: gallery.id, sequence: index}, MapSet.put(names, uid)}
      end)

    before = target_objects |> Enum.with_index() |> Enum.map(fn {object, index} -> {index, object_media(object)} end)

    after_objects =
      Enum.map(Enum.with_index(objects), fn {object, index} ->
        {Map.get(matches, index, make_ref()), object_media(object)}
      end)

    %{ref | gallery: %{gallery | gallery_objects: objects}}
    |> follow_gallery_overrides(before, after_objects)
  end

  defp merge_gallery(ref, _source_ref), do: ref

  # A ref the translation does not have yet gets the source's gallery as an
  # unsaved copy: the same media, order and per-object config. The
  # translation's save inserts it as the ref's own gallery
  # (`Brando.Content.Block.ref_changeset/3` casts it), so no version of the
  # group ever shares a gallery ref, and nothing is written for a pending
  # version that is never saved. From then on `merge_gallery/2` keeps its
  # contents in step with the source.
  defp own_gallery(ref, %Gallery{gallery_objects: objects} = gallery) when is_list(objects) do
    objects =
      objects
      |> Enum.with_index()
      |> Enum.map(fn {object, index} ->
        %{(object |> GalleryObject.named() |> clone()) | gallery_id: nil, sequence: index}
      end)

    copy = %{clone(gallery) | inserted_at: nil, updated_at: nil, gallery_objects: objects}
    %{ref | gallery_id: nil, gallery: copy}
  end

  defp own_gallery(ref, _gallery), do: ref

  # `%{source_index => target_index}`: the longest run of objects holding the
  # same media in the same order, then each remaining source object to an
  # unmatched target object with its media, in order.
  defp match_gallery_objects(source_objects, target_objects) do
    source_keys = Enum.map(source_objects, &object_media/1)
    target_keys = Enum.map(target_objects, &object_media/1)
    aligned = align(source_keys, target_keys)

    unmatched =
      target_keys
      |> Enum.with_index()
      |> Enum.reject(fn {_key, index} -> index in Map.values(aligned) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    {matches, _unmatched} =
      source_keys
      |> Enum.with_index()
      |> Enum.reduce({aligned, unmatched}, fn {key, index}, {matches, unmatched} ->
        case {Map.has_key?(matches, index), Map.get(unmatched, key, [])} do
          {false, [target_index | rest]} -> {Map.put(matches, index, target_index), Map.put(unmatched, key, rest)}
          _ -> {matches, unmatched}
        end
      end)

    matches
  end

  # A longest common subsequence of two lists of media keys
  defp align(source_keys, target_keys) do
    source = List.to_tuple(source_keys)
    target = List.to_tuple(target_keys)
    {m, n} = {tuple_size(source), tuple_size(target)}

    lengths =
      for i <- (m - 1)..0//-1, j <- (n - 1)..0//-1, reduce: %{} do
        lengths ->
          length =
            if elem(source, i) == elem(target, j),
              do: Map.get(lengths, {i + 1, j + 1}, 0) + 1,
              else: max(Map.get(lengths, {i + 1, j}, 0), Map.get(lengths, {i, j + 1}, 0))

          Map.put(lengths, {i, j}, length)
      end

    walk(source, target, lengths, 0, 0, %{})
  end

  defp walk(source, target, _lengths, i, j, matches) when i >= tuple_size(source) or j >= tuple_size(target),
    do: matches

  defp walk(source, target, lengths, i, j, matches) do
    cond do
      elem(source, i) == elem(target, j) ->
        walk(source, target, lengths, i + 1, j + 1, Map.put(matches, i, j))

      Map.get(lengths, {i + 1, j}, 0) >= Map.get(lengths, {i, j + 1}, 0) ->
        walk(source, target, lengths, i + 1, j, matches)

      true ->
        walk(source, target, lengths, i, j + 1, matches)
    end
  end

  defp object_media(%{image_id: id}) when not is_nil(id), do: {:image, id}
  defp object_media(%{video_id: id}) when not is_nil(id), do: {:video, id}
  defp object_media(_object), do: nil

  defp follow_gallery_overrides(
         %{data: %{data: %{gallery_object_overrides: overrides} = data} = block} = ref,
         before,
         after_objects
       )
       when is_list(overrides) do
    moved = GalleryObjectOverride.follow_objects(overrides, before, after_objects)
    %{ref | data: %{block | data: %{data | gallery_object_overrides: moved}}}
  end

  defp follow_gallery_overrides(ref, _before, _after_objects), do: ref

  defp clone_ref(ref) do
    ref
    |> Map.merge(%{id: nil, block_id: nil, uid: Brando.Utils.generate_uid(), inserted_at: nil, updated_at: nil})
    |> put_in([Access.key(:__meta__), Access.key(:state)], :built)
  end

  defp merge_vars(source_vars, target_vars, controlled \\ []) do
    target_by_key = Map.new(target_vars, &{{&1.key, &1.type}, &1})

    Enum.map(source_vars, fn source_var ->
      case target_by_key[{source_var.key, source_var.type}] do
        nil ->
          clone(source_var)

        target_var ->
          Map.merge(
            target_var,
            Map.take(source_var, var_shared_fields(source_var) ++ controlled_fields(source_var, controlled))
          )
          |> drop_left_behind_entry(source_var)
          |> restart_changed_link(source_var, target_var)
      end
    end)
  end

  # A URL link shares no entry, whatever identifier its row still holds.
  defp drop_left_behind_entry(merged, %{type: :link, identifier_id: id} = source_var) when not is_nil(id) do
    if linked_identifier_id(source_var),
      do: merged,
      else: %{unload(merged, :identifier) | identifier_id: nil}
  end

  defp drop_left_behind_entry(merged, _source_var), do: merged

  # A link that changed kind in the source (an entry to a URL, or back) starts
  # over from the source's value; the translation's old one belonged to the
  # other kind.
  defp restart_changed_link(merged, %{type: :link, link_type: kind} = source_var, %{link_type: old})
       when kind != old do
    if no_link?(source_var),
      do: merged,
      else: Map.merge(merged, Map.take(source_var, [:value, :link_text]))
  end

  defp restart_changed_link(merged, _source_var, _target_var), do: merged

  # A URL link without an address, whatever entry its row still holds, or a
  # link with neither. A Content link with nothing chosen and an address left
  # in its row is a link the source ended: its kind is shared.
  defp no_link?(%{type: :link, link_type: :url} = var), do: is_nil(Var.link_target(var))
  defp no_link?(var), do: FollowLinkDefault.empty_link?(var)

  defp controlled_fields(var, controlled), do: if(var.key in controlled, do: @var_values, else: [])

  # A link to nothing (`Var.link_target/1`) has a kind that is only the tab its
  # dialog opens on, which a module save can move (`FollowLinkDefault`): the
  # translation keeps its own link.
  defp var_shared_fields(var) do
    kind = if no_link?(var), do: [], else: link_kind(var)
    [:sequence, :identifier_id, :identifier | @media_fks ++ @media_assocs ++ kind]
  end

  defp merge_rows(source_rows, target_rows) do
    source_ids = row_identities(source_rows)
    target_ids = row_identities(target_rows)
    target_by_id = Map.new(target_rows, &{target_ids[&1], &1})

    Enum.map(source_rows, fn source_row ->
      case target_by_id[source_ids[source_row]] do
        nil ->
          %{clone(source_row) | vars: Enum.map(loaded(source_row.vars), &clone/1)}

        target_row ->
          %{
            target_row
            | sequence: source_row.sequence,
              vars: merge_vars(loaded(source_row.vars), loaded(target_row.vars))
          }
      end
    end)
  end

  defp merge_subform(_source, _target, %{key: nil}), do: :skipped

  defp merge_subform(source, target, %{name: name, key: :key}) do
    {:ok, merge_vars(loaded(Map.get(source, name)), loaded(Map.get(target, name)))}
  end

  defp merge_subform(source, target, %{name: name, key: key, related_key: related_key} = subform) do
    target_by_key = Map.new(loaded(Map.get(target, name)), &{Map.get(&1, key), &1})

    rows =
      Enum.map(loaded(Map.get(source, name)), fn source_row ->
        case target_by_key[Map.get(source_row, key)] do
          nil -> new_subform_row(source_row, related_key, target)
          target_row -> merge_subform_row(target_row, source_row, subform.shared)
        end
      end)

    {:ok, rows}
  end

  defp new_subform_row(source_row, related_key, target) do
    row = clone(source_row)
    if related_key, do: Map.put(row, related_key, target.id), else: row
  end

  defp merge_subform_row(target_row, source_row, shared) do
    target_row = Map.merge(target_row, Map.take(source_row, shared))

    if Map.has_key?(source_row, :sequence),
      do: %{target_row | sequence: source_row.sequence},
      else: target_row
  end

  defp new_block_identifier(block_identifier) do
    %{unload(block_identifier, :identifier) | id: nil, block_id: nil}
    |> put_in([Access.key(:__meta__), Access.key(:state)], :built)
  end

  # --- Tree relations ---------------------------------------------------------

  @doc """
  The `belongs_to` relations of a schema with alternates that follow the
  source mapped onto the related entry's version in the target's language:
  one that points at the schema itself, like a page's parent, unless it is
  listed in `language_controlled_fields`; and one the trait declares
  `always_source_controlled` that points at another schema with alternates,
  like a fragment's page. Any other `belongs_to` is each language's own, or
  copied as it is when the application lists it in `source_controlled_fields`.
  """
  def tree_relations(schema, config \\ nil), do: schema |> tree_targets(config) |> Enum.map(&elem(&1, 0))

  @doc "`tree_relations/2` with the schema each relation points at: `[{name, module}]`."
  def tree_targets(schema, config \\ nil) do
    config = config || schema.__translatable_config__()

    if alternates?(schema) do
      for %{type: :belongs_to, name: name, opts: opts} <- Relations.__relations__(schema),
          tree_relation?(schema, name, opts[:module], config),
          do: {name, opts[:module]}
    else
      []
    end
  end

  defp tree_relation?(schema, name, schema, config), do: name not in Map.get(config, :language_controlled_fields, [])

  defp tree_relation?(schema, name, module, config) do
    name in schema.__translatable_always_source_controlled__() and name in config.source_controlled_fields and
      alternates?(module)
  end

  defp alternates?(module) do
    is_atom(module) and Code.ensure_loaded?(module) and function_exported?(module, :has_alternates?, 0) and
      module.has_alternates?()
  end

  # `:entries` maps each relation's source id (`{name, id}`) to the entry's
  # version in the target's language, or nil when there is none yet. Then the target keeps its own value and an
  # `:awaiting_translation` item records the field and the awaited id
  # (`parent/12`); a re-sync after that version is created fills it in.
  defp resolve_tree(payload, _target, _spec, nil, awaiting), do: {payload, awaiting}

  defp resolve_tree(payload, target, spec, map, awaiting) do
    Enum.reduce(spec.tree, {payload, awaiting}, fn name, {acc, awaiting} ->
      resolve_tree_field(name, acc, awaiting, target, map)
    end)
  end

  defp resolve_tree_field(name, acc, awaiting, target, map) do
    field = :"#{name}_id"

    case Map.get(acc, field) do
      nil ->
        {acc, awaiting}

      source_id ->
        case Map.get(map, {name, source_id}) do
          # The path names the awaited entry, so only its translation re-syncs this
          nil -> {Map.put(acc, field, Map.get(target, field)), [awaiting_item("#{name}/#{source_id}") | awaiting]}
          id -> {Map.put(acc, field, id), awaiting}
        end
    end
  end

  # --- Fragments --------------------------------------------------------------

  @doc "The ids of the fragments the blocks of `entry` embed."
  def fragment_ids(entry, schema, config \\ nil) do
    spec = spec(schema, config || schema.__translatable_config__(), %{})

    spec.blocks_fields
    |> Enum.flat_map(fn field -> entry |> Map.get(field) |> loaded() |> Enum.flat_map(&block_fragment_ids(&1.block)) end)
    |> Enum.uniq()
  end

  defp block_fragment_ids(block),
    do: List.wrap(block.fragment_id) ++ Enum.flat_map(loaded(block.children), &block_fragment_ids/1)

  defp resolve_fragments(payload, _spec, nil), do: payload

  defp resolve_fragments(payload, spec, map) do
    Enum.reduce(spec.blocks_fields, payload, fn field, acc ->
      joins = Enum.map(loaded(Map.get(acc, field)), &%{&1 | block: resolve_fragment(&1.block, map)})
      Map.put(acc, field, joins)
    end)
  end

  defp resolve_fragment(block, map) do
    block = %{block | children: Enum.map(loaded(block.children), &resolve_fragment(&1, map))}

    case map[block.fragment_id] do
      nil -> block
      id -> %{unload(block, :fragment) | fragment_id: id}
    end
  end

  # --- Identifiers ------------------------------------------------------------

  # Every link in the payload was taken from the source, so each is replaced by
  # its target-language counterpart. One with no counterpart yet keeps pointing
  # at the source-language entry, so the translation's link still works, and an
  # `:awaiting_translation` item records it; the next sync after that
  # translation is created points it there.
  defp resolve_identifiers(payload, _spec, nil), do: {payload, []}

  defp resolve_identifiers(payload, spec, map) do
    {payload, awaiting} =
      Enum.reduce(spec.blocks_fields, {payload, []}, fn field, {acc, awaiting} ->
        joins = loaded(Map.get(acc, field))
        ids = identities(Enum.map(joins, & &1.block))

        {joins, awaiting} =
          Enum.map_reduce(joins, awaiting, fn join, awaiting ->
            {block, awaiting} = resolve_block(join.block, "#{field}", ids, map, awaiting)
            {%{join | block: block}, awaiting}
          end)

        {Map.put(acc, field, joins), awaiting}
      end)

    Enum.reduce(var_relations(spec), {payload, awaiting}, fn name, {acc, awaiting} ->
      {vars, awaiting} = resolve_vars(loaded(Map.get(acc, name)), "#{name}", map, awaiting)
      {Map.put(acc, name, vars), awaiting}
    end)
  end

  defp resolve_block(block, field_prefix, ids, map, awaiting) do
    prefix = "#{field_prefix}/#{ids[block.uid]}"

    {block_identifiers, awaiting} =
      Enum.flat_map_reduce(loaded(block.block_identifiers), awaiting, fn row, awaiting ->
        case map[row.identifier_id] do
          # Keeps the source-language entry until its translation exists
          nil -> {[row], [awaiting_item("#{prefix}/identifiers/#{row.identifier_id}") | awaiting]}
          target_id -> {[%{unload(row, :identifier) | identifier_id: target_id}], awaiting}
        end
      end)

    {vars, awaiting} = resolve_vars(loaded(block.vars), prefix <> "/vars", map, awaiting)
    rows = loaded(block.table_rows)
    row_ids = row_identities(rows)

    {rows, awaiting} =
      Enum.map_reduce(rows, awaiting, fn row, awaiting ->
        {vars, awaiting} = resolve_vars(loaded(row.vars), "#{prefix}/rows/#{row_ids[row]}/vars", map, awaiting)
        {%{row | vars: vars}, awaiting}
      end)

    {children, awaiting} =
      Enum.map_reduce(loaded(block.children), awaiting, &resolve_block(&1, field_prefix, ids, map, &2))

    block = %{block | block_identifiers: block_identifiers, vars: vars, table_rows: rows, children: children}
    {block, awaiting}
  end

  defp resolve_vars(vars, prefix, map, awaiting) do
    Enum.map_reduce(vars, awaiting, &resolve_var(&1, linked_identifier_id(&1), prefix, map, &2))
  end

  defp resolve_var(var, nil, _prefix, _map, awaiting), do: {var, awaiting}

  defp resolve_var(var, source_id, prefix, map, awaiting) do
    case map[source_id] do
      # Keeps pointing at the source-language entry until its translation
      # exists: a working link, not an empty one
      nil ->
        {var, [awaiting_item("#{prefix}/#{var.key}/identifier/#{source_id}") | awaiting]}

      target_id ->
        {%{unload(var, :identifier) | identifier_id: target_id}, awaiting}
    end
  end

  # --- Links in text ---------------------------------------------------------

  defp repoint_text_links(payload, _spec, _own_texts, nil), do: {payload, []}

  defp repoint_text_links(payload, spec, own_texts, links) do
    {texts, items} =
      for {path, :text, value} <- flatten(payload, spec),
          MapSet.member?(own_texts, path),
          ids = IdentifierLinks.ids(value),
          ids != [],
          reduce: {%{}, []} do
        {texts, items} ->
          {text, text_items} = repoint_text(path, value, ids, links)
          {if(text == value, do: texts, else: Map.put(texts, path, text)), items ++ text_items}
      end

    {put_texts(payload, spec, texts), items}
  end

  # The text with its links repointed, a `:relinked` item per entry it now
  # links to and an `:awaiting_translation` item per entry without a version
  defp repoint_text(path, value, ids, links) do
    targets = for id <- ids, {:ok, {_id, _url} = target} <- [Map.fetch(links, id)], into: %{}, do: {id, target}
    waiting = for id <- ids, Map.fetch(links, id) == {:ok, nil}, do: awaiting_item("#{path}/identifier/#{id}")
    text = IdentifierLinks.repoint(value, targets)

    relinked =
      for {_id, {new_id, _url}} <- targets, uniq: true, do: item("#{path}/identifiers/#{new_id}", :relinked, digest(text))

    {text, relinked ++ waiting}
  end

  @doc """
  The text path of a rich-text link's `:relinked` item (`compute_pending/4`'s
  `:text_links`) and the identifier id the text now links to, or nil for any
  other item.
  """
  def relinked_text_link(%{kind: :relinked, path: path}) do
    case Regex.run(~r{^(.+)/identifiers/(\d+)$}, path) do
      [_, text_path, id] -> {text_path, String.to_integer(id)}
      nil -> nil
    end
  end

  def relinked_text_link(_item), do: nil

  # The preloaded association is the source's; the id alone now says where the
  # link points.
  defp unload(%module{} = struct, field) do
    Map.put(struct, field, %Ecto.Association.NotLoaded{__field__: field, __owner__: module, __cardinality__: :one})
  end

  defp awaiting_item(path),
    do: %{path: path, kind: :awaiting_translation, source_digest: nil, source_previous: nil, minor: false}

  defp clone(%{__meta__: %Ecto.Schema.Metadata{}} = struct) do
    struct
    |> Map.put(:id, nil)
    |> put_in([Access.key(:__meta__), Access.key(:state)], :built)
  end

  defp clone(struct), do: struct

  # --- Identity ---------------------------------------------------------------

  @doc """
  The identities of a blocks field's `blocks` (the top level; children are
  walked), by `uid`, as work item paths use them. A block's identity is its
  `sync_uid`, or its `uid` when it has none or when another block in the same
  tree already claimed the `sync_uid` — a copy made by a path that did not
  reset it.
  """
  def block_identities(blocks), do: identities(blocks)

  # Keyed by `uid`, which is unique.
  defp identities(blocks) do
    {ids, _seen} = walk_identities(blocks, {%{}, MapSet.new()})
    ids
  end

  defp walk_identities(blocks, acc) do
    Enum.reduce(blocks, acc, fn block, {ids, seen} ->
      candidate = block.sync_uid || block.uid
      identity = if MapSet.member?(seen, candidate), do: block.uid, else: candidate
      walk_identities(loaded(block.children), {Map.put(ids, block.uid, identity), MapSet.put(seen, identity)})
    end)
  end

  defp index_blocks(blocks, ids) do
    Enum.reduce(blocks, %{}, fn block, acc ->
      acc
      |> Map.put(ids[block.uid], block)
      |> Map.merge(index_blocks(loaded(block.children), ids))
    end)
  end

  @doc """
  The identities of a block's loaded table `rows`, by row, as work item paths
  use them: a row's `sync_uid`, or `"#<index>"` when it has none or another
  row already claimed it.
  """
  def row_identities(rows) do
    {ids, _} =
      rows
      |> Enum.with_index()
      |> Enum.reduce({%{}, MapSet.new()}, fn {row, index}, {ids, seen} ->
        candidate = row.sync_uid || "##{index}"
        identity = if MapSet.member?(seen, candidate), do: "##{index}", else: candidate
        {Map.put(ids, row, identity), MapSet.put(seen, identity)}
      end)

    ids
  end

  defp ref_type(%{data: %wrapper{}}), do: wrapper
  defp ref_type(_), do: nil

  defp loaded(%Ecto.Association.NotLoaded{}), do: []
  defp loaded(nil), do: []
  defp loaded(list) when is_list(list), do: list

  # --- Work -------------------------------------------------------------------

  defp work_items(source_rows, target_rows, payload_rows, baseline, flags) do
    ctx = %{
      source: Map.new(source_rows, fn {path, _class, value} -> {path, value} end),
      target: Map.new(target_rows, fn {path, class, value} -> {path, {class, value}} end),
      baseline: baseline,
      baseline_texts: flags[:baseline_texts],
      minor?: flags[:minor?],
      translate_all?: flags[:translate_all?],
      untranslated: flags[:untranslated]
    }

    Enum.flat_map(payload_rows, &work_item(&1, ctx))
  end

  defp work_item({path, :text, value}, ctx) do
    source_digest = digest(Map.get(ctx.source, path, value))

    cond do
      (ctx.translate_all? or not Map.has_key?(ctx.target, path)) and not blank?(value) ->
        [item(path, :translate, source_digest)]

      # Raised again against the text the payload now holds, a minor
      # correction's included
      MapSet.member?(ctx.untranslated, path) ->
        if blank?(value), do: [], else: [item(path, :translate, source_digest)]

      true ->
        review_item(path, source_digest, ctx)
    end
  end

  defp work_item({path, :shared, value}, ctx) do
    case ctx.target[path] do
      {:shared, ^value} -> []
      nil -> []
      _ -> [item(path, shared_kind(path, value, ctx), digest(value))]
    end
  end

  defp work_item(_row, _ctx), do: []

  # A translated text whose source changed since the last sync
  defp review_item(path, source_digest, ctx) do
    cond do
      not Map.has_key?(ctx.target, path) or ctx.minor? ->
        []

      Map.has_key?(ctx.baseline, path) and ctx.baseline[path] != source_digest ->
        [%{item(path, :review, source_digest) | source_previous: Map.get(ctx.baseline_texts, path)}]

      true ->
        []
    end
  end

  # Nothing changed in the source since the last sync, and the value differs
  # from it: a link now points at this language's version of the same content.
  # Not a source change, e.g. on a new translation, whose copy still links to
  # the source language's content.
  defp shared_kind(path, value, ctx) do
    source_value = Map.get(ctx.source, path)

    if value != source_value and Map.get(ctx.baseline, path) == digest(source_value),
      do: :relinked,
      else: :shared_update
  end

  defp item(path, kind, source_digest),
    do: %{path: path, kind: kind, source_digest: source_digest, source_previous: nil, minor: false}

  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(nil), do: true
  defp blank?(_), do: false

  defp baseline(rows) do
    for {path, class, value} <- rows, class in [:text, :shared], into: %{}, do: {path, digest(value)}
  end

  # The texts a review shows as the source's before
  defp baseline_texts(rows) do
    for {path, :text, value} <- rows, is_binary(value), into: %{}, do: {path, value}
  end

  defp fingerprint(rows), do: digest(rows)
end
