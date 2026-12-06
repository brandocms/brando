defmodule Brando.Content.Proposals.Codec do
  use Gettext, backend: Brando.Gettext

  @moduledoc """
  JSON form of proposal operations.

  One shape serves both directions: the operations an agent submits through
  the `prepare_proposal` tool, and the frozen operations stored with a
  proposal. Content types are Blueprint module names (`"Brando.Pages.Page"`)
  and are resolved against the content type catalogue (`schema/1`), never
  turned into atoms. A target and a new entry name only a content type a
  proposal may change (`writable_schema/1`); a value, such as a link, may
  name any in the catalogue.

      %{"op" => "create_entry", "content_type" => "…", "ref" => "case", "fields" => %{}}
      %{"op" => "create_translation", "source" => %{"content_type" => "…", "id" => 12}, "language" => "en", "ref" => "en"}
      %{"op" => "set_fields", "target" => target, "fields" => %{}}
      %{"op" => "insert_block", "target" => target, "field" => "blocks", "module" => "local:12",
        "parent" => uid | nil, "placement" => "append" | %{"before" => uid} | %{"after" => uid},
        "values" => %{}, "texts" => %{}, "media" => %{"cover" => asset}}
      %{"op" => "set_block_media", "target" => target, "block_uid" => uid, "ref" => name, "asset" => asset}
      %{"op" => "set_block_values", "target" => target, "block_uid" => uid, "values" => %{}}
      %{"op" => "set_block_text", "target" => target, "block_uid" => uid, "ref" => name, "text" => text}
      %{"op" => "move_block", "target" => target, "block_uid" => uid, "placement" => placement | %{"into" => uid}}
      %{"op" => "set_block_active", "target" => target, "block_uid" => uid, "ref" => name | nil, "active" => false}
      %{"op" => "delete_block", "target" => target, "block_uid" => uid}
      %{"op" => "copy_block", "target" => target, "block_uid" => uid, "placement" => placement, "uid" => uid}
      %{"op" => "set_block_details", "target" => target, "block_uid" => uid, "anchor" => a, "description" => d}
      %{"op" => "set_ref_config", "target" => target, "block_uid" => uid, "ref" => name, "config" => %{}}
      %{"op" => "set_block_table", "target" => target, "block_uid" => uid, "rows" => [%{}]}
      %{"op" => "set_block_selection", "target" => target, "block_uid" => uid, "identifiers" => [id]}
      %{"op" => "replace_image_file", "asset" => %{"kind" => "image", "id" => old}, "with" => %{"kind" => "image", "id" => new}}
      %{"op" => "translate", "target" => target, "source_digest" => token, "texts" => %{key => text}, "reviewed" => [key]}
      %{"op" => "sync_translation", "target" => target}

  A `target` is `%{"content_type" => …, "id" => 12}` or `%{"new" => ref}`. An
  `asset` is `%{"kind" => "image" | "video" | "file", "id" => 3}`, the alias
  of a conversation attachment such as `"image1"`, or `%{"gallery" => [asset]}`
  for a gallery. In `values`, a media var takes `%{"kind" => …, "id" => …}`,
  `%{"asset" => "image1"}` or `%{"gallery" => […]}`, and a link var an entry
  as `%{"content_type" => …, "id" => …}`, or
  `%{"link" => url | entry | nil, "text" => text, "new_tab" => boolean}` for its
  text and target too (without `"link"` it keeps its target). A text, in `texts` or
  `set_block_text`, may be `%{"from" => %{"block_uid" => uid, "ref" => name}}`:
  the text of a saved block's ref in the same entry and field, which
  `Brando.Content.Proposals.prepare/2` copies in.
  """
  alias Brando.Content.Proposals.{
    CopyBlock,
    CreateEntry,
    CreateTranslation,
    DeleteBlock,
    InsertBlock,
    MoveBlock,
    ReplaceImageFile,
    SetBlockActive,
    SetBlockDetails,
    SetBlockMedia,
    SetBlockSelection,
    SetBlockTable,
    SetBlockText,
    SetBlockValues,
    SetFields,
    SetRefConfig,
    SyncTranslation,
    Translate
  }

  @doc "Decode one operation. `attachments` maps aliases to `{:image | :video, id}`."
  @spec decode(map(), map()) :: {:ok, struct()} | {:error, String.t()}
  def decode(map, attachments \\ %{})

  def decode(%{"op" => op} = map, attachments) do
    {:ok, decode!(op, map, attachments)}
  catch
    {:invalid, message} -> {:error, message}
  end

  def decode(_, _), do: {:error, dgettext("content_proposals", "Each operation needs an \"op\".")}

  @doc "Decode a list, stopping at the first invalid operation (reported with its index)."
  @spec decode_all([map()], map()) :: {:ok, [struct()]} | {:error, String.t()}
  def decode_all(maps, attachments \\ %{}) when is_list(maps) do
    maps
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {map, index}, {:ok, acc} ->
      case decode(map, attachments) do
        {:ok, op} -> {:cont, {:ok, [op | acc]}}
        {:error, message} -> {:halt, {:error, "Operation #{index}: #{message}"}}
      end
    end)
    |> then(fn
      {:ok, ops} -> {:ok, Enum.reverse(ops)}
      error -> error
    end)
  end

  defp decode!("create_entry", map, attachments),
    do: %CreateEntry{
      schema: writable!(map["content_type"]),
      ref: ref!(map["ref"]),
      fields: values(map!(map["fields"]), attachments)
    }

  defp decode!("create_translation", map, _),
    do: %CreateTranslation{
      source: source!(map["source"]),
      language: string!(map["language"], "language"),
      ref: ref!(map["ref"])
    }

  # The answer's shape is checked with the rest of it, as a problem the
  # client can correct (`Brando.Translations.Work.check/4`).
  defp decode!("translate", map, _),
    do: %Translate{
      target: target!(map["target"]),
      source_digest: string!(map["source_digest"], "source_digest"),
      texts: if(is_nil(map["texts"]), do: %{}, else: map["texts"]),
      reviewed: if(is_nil(map["reviewed"]), do: [], else: map["reviewed"])
    }

  # `takes` and `digest` are stored with a prepared proposal; prepare counts
  # them again.
  defp decode!("sync_translation", map, _),
    do: %SyncTranslation{
      target: target!(map["target"]),
      takes: snapshot(map["takes"]),
      digest: if(is_binary(map["digest"]), do: map["digest"])
    }

  defp decode!("set_fields", map, attachments),
    do: %SetFields{target: target!(map["target"]), fields: values(map!(map["fields"]), attachments)}

  defp decode!("insert_block", map, attachments) do
    %InsertBlock{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      module: module!(map["module"]),
      parent: optional_string!(map["parent"], "parent"),
      placement: placement!(map["placement"] || "append"),
      values: block_values(map!(map["values"]), attachments),
      texts: Map.new(map!(map["texts"]), fn {name, text} -> {name, copied_text(text)} end),
      media: Map.new(map!(map["media"]), fn {name, asset} -> {name, asset!(asset, attachments)} end),
      configs: Map.new(map!(map["configs"]), fn {name, config} -> {name, map!(config)} end),
      uid: optional_string!(map["uid"], "uid"),
      ref_uids: map!(map["ref_uids"])
    }
  end

  defp decode!("set_block_media", map, attachments) do
    %SetBlockMedia{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      block_uid: string!(map["block_uid"], "block_uid"),
      ref: string!(map["ref"], "ref"),
      asset: asset!(map["asset"], attachments)
    }
  end

  defp decode!("set_block_values", map, attachments) do
    %SetBlockValues{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      block_uid: string!(map["block_uid"], "block_uid"),
      values: block_values(map!(map["values"]), attachments)
    }
  end

  defp decode!("set_block_active", map, _) do
    %SetBlockActive{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      block_uid: string!(map["block_uid"], "block_uid"),
      ref: optional_string!(map["ref"], "ref"),
      active: boolean!(map["active"], "active")
    }
  end

  defp decode!("set_block_text", map, _) do
    %SetBlockText{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      block_uid: string!(map["block_uid"], "block_uid"),
      ref: string!(map["ref"], "ref"),
      text: text!(map["text"])
    }
  end

  defp decode!("move_block", map, _) do
    %MoveBlock{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      block_uid: string!(map["block_uid"], "block_uid"),
      placement: placement!(map["placement"], true)
    }
  end

  defp decode!("set_block_table", map, attachments) do
    rows =
      case map["rows"] do
        rows when is_list(rows) -> Enum.map(rows, &block_values(map!(&1), attachments))
        _ -> invalid!(dgettext("content_proposals", "rows is a list of objects."))
      end

    %SetBlockTable{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      block_uid: string!(map["block_uid"], "block_uid"),
      rows: rows
    }
  end

  defp decode!("set_block_selection", map, _) do
    identifiers =
      case map["identifiers"] do
        ids when is_list(ids) -> Enum.map(ids, &id!/1)
        _ -> invalid!(dgettext("content_proposals", "identifiers is a list of identifier ids."))
      end

    %SetBlockSelection{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      block_uid: string!(map["block_uid"], "block_uid"),
      identifiers: identifiers
    }
  end

  defp decode!("set_ref_config", map, _) do
    %SetRefConfig{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      block_uid: string!(map["block_uid"], "block_uid"),
      ref: string!(map["ref"], "ref"),
      config: map!(map["config"])
    }
  end

  defp decode!("copy_block", map, _) do
    %CopyBlock{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      block_uid: string!(map["block_uid"], "block_uid"),
      placement: placement!(map["placement"] || "append", true),
      uid: optional_string!(map["uid"], "uid"),
      to_target: map["to"] && target!(map["to"]),
      to_field: optional_string!(map["to_field"], "to_field")
    }
  end

  defp decode!("set_block_details", map, _) do
    %SetBlockDetails{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      block_uid: string!(map["block_uid"], "block_uid"),
      anchor: optional_text!(map["anchor"], "anchor"),
      description: optional_text!(map["description"], "description")
    }
  end

  defp decode!("delete_block", map, _) do
    %DeleteBlock{
      target: target!(map["target"]),
      field: map["field"] || "blocks",
      block_uid: string!(map["block_uid"], "block_uid")
    }
  end

  # What the two files were is frozen when the proposal is prepared
  # (`Brando.Content.Proposals.prepare/2` puts it in), and kept in the stored
  # operation; one a tool sends is replaced.
  defp decode!("replace_image_file", map, attachments) do
    %ReplaceImageFile{
      asset: image!(map["asset"], attachments, "asset"),
      with: image!(map["with"], attachments, "with"),
      old: snapshot(map["old"]),
      new: snapshot(map["new"])
    }
  end

  defp decode!(op, _, _), do: invalid!(dgettext("content_proposals", "Unknown operation %{op}.", op: inspect(op)))

  @doc "Encode one operation to its JSON form."
  @spec encode(struct()) :: map()
  def encode(%CreateEntry{} = op),
    do: %{
      "op" => "create_entry",
      "content_type" => content_type(op.schema),
      "ref" => op.ref,
      "fields" => Map.new(op.fields, fn {key, value} -> {key, value(value)} end)
    }

  def encode(%CreateTranslation{} = op),
    do: %{"op" => "create_translation", "source" => target(op.source), "language" => op.language, "ref" => op.ref}

  def encode(%Translate{} = op),
    do: %{
      "op" => "translate",
      "target" => target(op.target),
      "source_digest" => op.source_digest,
      "texts" => op.texts,
      "reviewed" => op.reviewed
    }

  def encode(%SyncTranslation{target: target, takes: takes, digest: digest}) do
    %{"op" => "sync_translation", "target" => target(target)}
    |> then(&if(takes, do: Map.put(&1, "takes", takes), else: &1))
    |> then(&if(digest, do: Map.put(&1, "digest", digest), else: &1))
  end

  def encode(%SetFields{} = op),
    do: %{
      "op" => "set_fields",
      "target" => target(op.target),
      "fields" => Map.new(op.fields, fn {key, value} -> {key, value(value)} end)
    }

  def encode(%InsertBlock{} = op) do
    %{
      "op" => "insert_block",
      "target" => target(op.target),
      "field" => op.field,
      "module" => module(op.module),
      "parent" => op.parent,
      "placement" => placement(op.placement),
      "values" => Map.new(op.values, fn {key, value} -> {key, value(value)} end),
      "texts" => Map.new(op.texts, fn {name, text} -> {name, text(text)} end),
      "media" => Map.new(op.media, fn {name, asset} -> {name, asset(asset)} end),
      "configs" => op.configs,
      "uid" => op.uid,
      "ref_uids" => op.ref_uids
    }
  end

  def encode(%SetBlockMedia{} = op),
    do: %{
      "op" => "set_block_media",
      "target" => target(op.target),
      "field" => op.field,
      "block_uid" => op.block_uid,
      "ref" => to_string(op.ref),
      "asset" => asset(op.asset)
    }

  def encode(%SetBlockValues{} = op),
    do: %{
      "op" => "set_block_values",
      "target" => target(op.target),
      "field" => op.field,
      "block_uid" => op.block_uid,
      "values" => Map.new(op.values, fn {key, value} -> {key, value(value)} end)
    }

  def encode(%SetBlockText{} = op),
    do: %{
      "op" => "set_block_text",
      "target" => target(op.target),
      "field" => op.field,
      "block_uid" => op.block_uid,
      "ref" => to_string(op.ref),
      "text" => text(op.text)
    }

  def encode(%MoveBlock{} = op),
    do: %{
      "op" => "move_block",
      "target" => target(op.target),
      "field" => op.field,
      "block_uid" => op.block_uid,
      "placement" => placement(op.placement)
    }

  def encode(%SetBlockActive{} = op),
    do: %{
      "op" => "set_block_active",
      "target" => target(op.target),
      "field" => op.field,
      "block_uid" => op.block_uid,
      "ref" => op.ref,
      "active" => op.active
    }

  def encode(%SetBlockTable{} = op),
    do: %{
      "op" => "set_block_table",
      "target" => target(op.target),
      "field" => op.field,
      "block_uid" => op.block_uid,
      "rows" => Enum.map(op.rows, fn row -> Map.new(row, fn {key, value} -> {key, value(value)} end) end)
    }

  def encode(%SetBlockSelection{} = op),
    do: %{
      "op" => "set_block_selection",
      "target" => target(op.target),
      "field" => op.field,
      "block_uid" => op.block_uid,
      "identifiers" => op.identifiers
    }

  def encode(%SetRefConfig{} = op),
    do: %{
      "op" => "set_ref_config",
      "target" => target(op.target),
      "field" => op.field,
      "block_uid" => op.block_uid,
      "ref" => op.ref,
      "config" => op.config
    }

  def encode(%CopyBlock{} = op),
    do: %{
      "op" => "copy_block",
      "target" => target(op.target),
      "field" => op.field,
      "block_uid" => op.block_uid,
      "placement" => placement(op.placement),
      "uid" => op.uid,
      "to" => op.to_target && target(op.to_target),
      "to_field" => op.to_field
    }

  def encode(%SetBlockDetails{} = op),
    do: %{
      "op" => "set_block_details",
      "target" => target(op.target),
      "field" => op.field,
      "block_uid" => op.block_uid,
      "anchor" => op.anchor,
      "description" => op.description
    }

  def encode(%ReplaceImageFile{} = op),
    do: %{
      "op" => "replace_image_file",
      "asset" => asset(op.asset),
      "with" => asset(op.with),
      "old" => op.old,
      "new" => op.new
    }

  def encode(%DeleteBlock{} = op),
    do: %{"op" => "delete_block", "target" => target(op.target), "field" => op.field, "block_uid" => op.block_uid}

  @doc "The name agents use for a content type."
  @spec content_type(module()) :: String.t()
  def content_type(schema), do: inspect(schema)

  @doc """
  Resolve a content type name to a schema a proposal may name: one in the
  content type catalogue (`Brando.Content.Transfer.Catalog.editable_schemas/0`,
  what `list_content_types` lists). Brando's internal schemas, such as users,
  global sets, menus or vars, resolve to `:error` like an unknown name.
  """
  @spec schema(term()) :: {:ok, module()} | :error
  def schema(name) when is_binary(name) do
    case Enum.find(Brando.Authorization.Catalog.schemas(), &(inspect(&1) == name || to_string(&1) == name)) do
      nil -> :error
      schema -> if Brando.Content.Transfer.Catalog.editable?(schema), do: {:ok, schema}, else: :error
    end
  end

  def schema(schema) when is_atom(schema) and not is_nil(schema), do: schema(inspect(schema))
  def schema(_), do: :error

  @doc """
  Resolve a content type name to a schema a proposal may create entries of
  and change (`Brando.Content.Transfer.Catalog.proposable_schemas/0`, what
  `list_content_types` lists). A palette resolves with `schema/1`, so a
  proposal can pick one, but not here.
  """
  @spec writable_schema(term()) :: {:ok, module()} | :error
  def writable_schema(name) do
    with {:ok, schema} <- schema(name),
         true <- Brando.Content.Transfer.Catalog.proposable?(schema) do
      {:ok, schema}
    else
      _ -> :error
    end
  end

  @doc "Why a proposal may not create or change entries of `name` (`writable_schema/1`)."
  @spec unwritable_message(term()) :: String.t()
  def unwritable_message(name) do
    name = if is_atom(name) and not is_nil(name), do: content_type(name), else: name

    case schema(name) do
      {:ok, _schema} ->
        dgettext(
          "content_proposals",
          "A proposal cannot create or change %{name} entries. It can only change the content types list_content_types lists.",
          name: inspect(name)
        )

      :error ->
        unknown_message(name)
    end
  end

  defp unknown_message(name),
    do:
      dgettext(
        "content_proposals",
        "Unknown content type %{name}. A proposal can only name the content types list_content_types lists.",
        name: inspect(name)
      )

  @doc "Encode a proposal target."
  @spec target(term()) :: map()
  def target({:new, ref}), do: %{"new" => ref}
  def target({schema, id}), do: %{"content_type" => content_type(schema), "id" => id}

  defp target!(%{"new" => ref}), do: {:new, string!(ref, "new")}

  defp target!(%{"content_type" => name, "id" => id}) do
    {writable!(name), Brando.Content.Transfer.Catalog.id!(id)}
  rescue
    Brando.Content.Transfer.Error -> invalid!(dgettext("content_proposals", "A target needs a numeric id."))
  end

  defp target!(_),
    do: invalid!(dgettext("content_proposals", "A target is {content_type, id} or {new: ref}."))

  # A translation is made of a saved entry.
  defp source!(%{"content_type" => _, "id" => _} = source) when not is_map_key(source, "new"), do: target!(source)

  defp source!(_),
    do: invalid!(dgettext("content_proposals", "source is a saved entry: {content_type, id}."))

  defp schema!(name) do
    case schema(name) do
      {:ok, schema} -> schema
      :error -> invalid!(unknown_message(name))
    end
  end

  defp writable!(name) do
    case writable_schema(name) do
      {:ok, schema} -> schema
      :error -> invalid!(unwritable_message(name))
    end
  end

  defp module(id) when is_integer(id), do: "local:#{id}"
  defp module({origin, id}), do: "#{origin}:#{id}"
  defp module(reference) when is_binary(reference), do: reference

  defp module!(reference) when is_integer(reference) or is_binary(reference) do
    Brando.Content.SharedLibrary.reference(reference)
  rescue
    _ -> invalid!(dgettext("content_proposals", "Unknown module reference %{module}.", module: inspect(reference)))
  end

  defp module!(reference),
    do: invalid!(dgettext("content_proposals", "Unknown module reference %{module}.", module: inspect(reference)))

  defp placement(:append), do: "append"
  defp placement({side, uid}), do: %{to_string(side) => uid}

  defp placement!(placement, into? \\ false)
  defp placement!("append", _), do: :append
  defp placement!(%{"before" => uid}, _) when is_binary(uid), do: {:before, uid}
  defp placement!(%{"after" => uid}, _) when is_binary(uid), do: {:after, uid}
  defp placement!(%{"into" => uid}, true) when is_binary(uid), do: {:into, uid}

  defp placement!(_, true),
    do: invalid!(dgettext("content_proposals", "Placement is \"append\", {before: uid}, {after: uid} or {into: uid}."))

  defp placement!(_, false),
    do: invalid!(dgettext("content_proposals", "Placement is \"append\", {before: uid} or {after: uid}."))

  defp asset({:gallery, items}), do: %{"gallery" => Enum.map(items, &asset/1)}
  defp asset({kind, id}), do: %{"kind" => to_string(kind), "id" => id}

  defp asset!(%{"kind" => kind, "id" => id}, _) when kind in ~w(image video file) and is_integer(id),
    do: {String.to_existing_atom(kind), id}

  defp asset!(%{"gallery" => items}, attachments) when is_list(items) do
    {:gallery,
     Enum.map(items, fn item ->
       case asset!(item, attachments) do
         {kind, _} = asset when kind in [:image, :video] -> asset
         _ -> invalid!(dgettext("content_proposals", "A gallery holds images and videos."))
       end
     end)}
  end

  defp asset!(alias, attachments) when is_binary(alias) do
    case Map.fetch(attachments, alias) do
      {:ok, {kind, id}} -> {kind, id}
      :error -> invalid!(dgettext("content_proposals", "No attachment is called %{alias}.", alias: alias))
    end
  end

  defp asset!(_, _),
    do:
      invalid!(
        dgettext("content_proposals", "Media is {kind: image|video|file, id}, an attachment alias or {gallery: [media]}.")
      )

  # Only an image's file can be replaced so far.
  defp image!(nil, _attachments, key), do: invalid!(dgettext("content_proposals", "%{key} is required.", key: key))

  defp image!(value, attachments, key) do
    case asset!(value, attachments) do
      {:image, id} ->
        {:image, id}

      _ ->
        invalid!(
          dgettext(
            "content_proposals",
            "%{key} is an image ({kind: image, id}): only an image's file can be replaced so far.",
            key: key
          )
        )
    end
  end

  defp snapshot(%{} = snapshot), do: snapshot
  defp snapshot(_), do: nil

  # A block variable's value. A link may come with its text or new-tab
  # setting; without "link" (or "url"), it keeps where it points, and with
  # `"link": null` it points nowhere (`:none`).
  defp block_values(values, attachments),
    do: Map.new(values, fn {key, value} -> {key, block_value(value, attachments)} end)

  defp block_value(%{} = map, attachments)
       when is_map_key(map, "link") or is_map_key(map, "text") or is_map_key(map, "new_tab") do
    target = block_link_target(map, attachments)

    opts =
      map
      |> Map.take(["text", "new_tab"])
      |> Map.new(fn
        {"text", text} when is_binary(text) -> {:text, text}
        {"text", _} -> invalid!(dgettext("content_proposals", "A link's text is a string."))
        {"new_tab", new_tab} -> {:new_tab, boolean!(new_tab, "new_tab")}
      end)

    {:link, target, opts}
  end

  defp block_value(value, attachments), do: decode_value(value, attachments)

  defp block_link_target(map, attachments) do
    cond do
      is_map_key(map, "link") and is_nil(map["link"]) -> :none
      is_map_key(map, "link") -> link_target!(map["link"], attachments)
      is_map_key(map, "url") -> link_target!(map["url"], attachments)
      is_map_key(map, "content_type") -> link_target!(Map.take(map, ["content_type", "id"]), attachments)
      is_map_key(map, "new") -> link_target!(Map.take(map, ["new"]), attachments)
      true -> nil
    end
  end

  defp values(values, attachments),
    do: Map.new(values, fn {key, value} -> {key, decode_value(value, attachments)} end)

  # A reference to an entry the proposal creates. It is kept so validation
  # can report the draft dependency.
  defp decode_value(%{"new" => ref}, _) when is_binary(ref), do: {:new, ref}
  defp decode_value(%{"asset" => alias}, attachments), do: asset!(alias, attachments)
  defp decode_value(%{"kind" => _, "id" => _} = asset, attachments), do: asset!(asset, attachments)
  defp decode_value(%{"gallery" => _} = asset, attachments), do: asset!(asset, attachments)

  defp decode_value(%{"content_type" => name, "id" => id}, _) do
    {:entry, schema!(name), Brando.Content.Transfer.Catalog.id!(id)}
  rescue
    Brando.Content.Transfer.Error -> invalid!(dgettext("content_proposals", "A target needs a numeric id."))
  end

  defp decode_value(list, attachments) when is_list(list), do: Enum.map(list, &decode_value(&1, attachments))
  defp decode_value(value, _), do: value

  defp value(list) when is_list(list), do: Enum.map(list, &value/1)

  defp value({:link, target, opts}) do
    opts = Map.new(opts, fn {key, value} -> {to_string(key), value} end)

    case target do
      nil -> opts
      :none -> Map.put(opts, "link", nil)
      target -> Map.put(opts, "link", value(target))
    end
  end

  defp value({:new, ref}), do: %{"new" => ref}
  defp value({:entry, schema, id}), do: %{"content_type" => content_type(schema), "id" => id}
  defp value({kind, _} = asset) when kind in [:image, :video, :file, :gallery], do: asset(asset)
  defp value(value), do: value

  defp map!(nil), do: %{}
  defp map!(map) when is_map(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
  defp map!(_), do: invalid!(dgettext("content_proposals", "Expected an object."))

  # A created entry's ref, which results name it by: as short as a block uid
  @max_ref 128
  defp ref!(value) do
    ref = string!(value, "ref")

    if String.length(ref) > @max_ref,
      do: invalid!(dgettext("content_proposals", "A ref is at most %{max} characters.", max: @max_ref)),
      else: ref
  end

  defp string!(value, _) when is_binary(value) and value != "", do: value
  defp string!(value, _) when is_atom(value) and not is_nil(value), do: to_string(value)
  defp string!(_, key), do: invalid!(dgettext("content_proposals", "%{key} is required.", key: key))

  defp boolean!(value, _key) when is_boolean(value), do: value
  defp boolean!(_, key), do: invalid!(dgettext("content_proposals", "%{key} is true or false.", key: key))

  defp id!(id) when is_integer(id), do: id

  defp id!(id) when is_binary(id) do
    case Integer.parse(id) do
      {id, ""} -> id
      _ -> invalid!(dgettext("content_proposals", "Expected a numeric id."))
    end
  end

  defp id!(_), do: invalid!(dgettext("content_proposals", "Expected a numeric id."))

  # Text that may be cleared with "".
  defp optional_text!(value, _key) when is_nil(value) or is_binary(value), do: value
  defp optional_text!(_, key), do: invalid!(dgettext("content_proposals", "%{key} is text.", key: key))

  # A text copied from a saved block: `Proposals.prepare/2` puts that block's
  # text in its place.
  defp copied_text(%{"from" => %{} = from}) do
    from = map!(from)
    {:from, string!(from["block_uid"], "from.block_uid"), string!(from["ref"], "from.ref")}
  end

  defp copied_text(%{"from" => _}),
    do: invalid!(dgettext("content_proposals", ~s(from takes {"block_uid": UID, "ref": NAME}.)))

  defp copied_text(text), do: text

  defp text!(%{"from" => _} = text), do: copied_text(text)
  defp text!(text), do: string!(text, "text")

  defp text({:from, uid, ref}), do: %{"from" => %{"block_uid" => uid, "ref" => ref}}
  defp text(text), do: text

  defp link_target!(url, _attachments) when is_binary(url) and url != "", do: url

  defp link_target!(%{} = entry, attachments) when is_map_key(entry, "content_type") or is_map_key(entry, "new"),
    do: decode_value(entry, attachments)

  defp link_target!(_, _),
    do: invalid!(dgettext("content_proposals", ~s(A link points to a URL or an entry {"content_type": T, "id": N}.)))

  defp optional_string!(nil, _key), do: nil
  defp optional_string!(value, key), do: string!(value, key)

  defp invalid!(message), do: throw({:invalid, message})
end
