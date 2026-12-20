defmodule BrandoAdmin.Components.Form.DraftPreview do
  @moduledoc false
  use Gettext, backend: Brando.Gettext

  alias __MODULE__.References
  alias __MODULE__.Structure

  # Presentation only: the original payload remains intact for restore/export.
  @metadata ~w(id uid creator_id entry_id parent_id module_id block_id table_row_id module_version source sequence)

  def comparisons(saved, recovered, opts \\ []) do
    {saved, recovered} =
      if opts == [], do: {saved, recovered}, else: References.prepare(saved, recovered, opts)

    labels = field_labels(opts[:schema], opts[:blueprint])
    review = if opts[:review], do: opts[:schema]

    saved
    |> Structure.compare(recovered, review)
    |> Enum.flat_map(fn
      %{kind: :order} = order ->
        [order]

      comparison ->
        [before, after_section] =
          [section(comparison.title, comparison.before, review), section(comparison.title, comparison.after, review)]
          |> translate_fields(labels)

        if before.rows == [] && after_section.rows == [],
          do: [],
          else: [%{comparison | before: lines(before), after: lines(after_section)}]
    end)
  end

  defp lines(nil), do: []

  defp lines(section) do
    Enum.flat_map(section.rows, fn row ->
      [%{text: row.field, key: {row[:key] || row.field, :label}, type: :heading}] ++
        value_lines(row)
    end)
  end

  defp value_lines(%{value: %References{} = reference, field: field} = row) do
    [
      %{
        text: reference.title,
        key: {row[:key] || field, reference.kind, reference.id},
        type: :media,
        preview: %{kind: reference.kind, thumbnail: reference.thumbnail, detail: reference.detail}
      }
    ]
  end

  defp value_lines(row) do
    row.value
    |> to_string()
    |> String.split(~r/\r\n|\n|\r/)
    |> Enum.map(&%{text: &1, key: row[:key] || row.field})
  end

  defp field_labels(nil, _), do: %{}
  defp field_labels(_, nil), do: %{}

  defp field_labels(schema, blueprint) do
    naming = schema.__naming__()
    domain = String.downcase("#{naming.domain}_#{naming.schema}")

    blueprint.tabs
    |> Enum.flat_map(& &1.fields)
    |> Enum.flat_map(&Map.get(&1, :fields, []))
    |> Enum.flat_map(fn input ->
      case (Map.get(input, :opts) || [])[:label] do
        text when is_binary(text) ->
          [{label(to_string(input.name)), Gettext.dgettext(schema.__modules__().gettext, domain, text)}]

        _ ->
          []
      end
    end)
    |> Map.new()
  end

  defp translate_fields(sections, labels) do
    Enum.map(sections, fn section ->
      Map.update!(section, :rows, fn rows -> Enum.map(rows, &translate_row(&1, labels)) end)
    end)
  end

  defp translate_row(row, labels) do
    Map.update!(row, :field, fn field ->
      field |> String.split(" › ") |> Enum.map_join(" › ", &Map.get(labels, &1, &1))
    end)
  end

  def sections(payload) do
    entry = section(gettext("Entry fields"), payload["main"])

    blocks =
      payload
      |> groups("blocks")
      |> Enum.flat_map(fn {field, rows} ->
        rows
        |> List.wrap()
        |> Enum.with_index(1)
        |> Enum.map(fn {row, index} -> section(block_title(field, index), row) end)
      end)

    related =
      payload
      |> groups("transformers")
      |> Enum.map(fn {field, rows} -> section(label(field), rows) end)

    Enum.reject(blocks ++ [entry] ++ related, &(&1.rows == []))
  end

  defp block_title("blocks", index), do: gettext("Block %{number}", number: index)

  defp block_title(field, index),
    do: gettext("%{field} · Block %{number}", field: label(field), number: index)

  # The position in the copy distinguishes repeated blocks, rows and
  # gallery items, including objects that did not survive the restore.
  def media_location([{root, _, _} | _] = path, field, labels) do
    parts = Enum.map(path, &location_part(&1, labels))

    leaf =
      case List.last(path) do
        {:refs, _, _} when field == :cover_image -> References.kind_label(:image)
        {kind, _, _} when kind in [:gallery_objects, :refs, :vars] -> nil
        _ -> labels["#{root}/#{field}"] || label(to_string(field))
      end

    {root, Enum.join(Enum.reject(parts ++ [leaf], &is_nil/1), " › ")}
  end

  defp location_part({:gallery_objects, index, _}, _labels), do: gettext("Item %{number}", number: index)
  defp location_part({:gallery, nil, _}, _labels), do: gettext("Gallery")
  defp location_part({:refs, _, %{"name" => name}}, _labels) when is_binary(name), do: label(name)
  defp location_part({:vars, _, %{"key" => key} = var}, _labels) when is_binary(key), do: var_name(var, key)
  defp location_part({:table_rows, index, _}, _labels), do: gettext("Table row %{number}", number: index)
  defp location_part({:block, _, block}, _labels), do: module_name(block)

  defp location_part({:children, index, %{"type" => _} = block}, _labels),
    do: Enum.join(Enum.reject([block_title("blocks", index), module_name(block)], &is_nil/1), " › ")

  defp location_part({field, index, row}, labels) do
    name = to_string(field)

    case {name, row} do
      {"entry_" <> key, %{"block" => _}} -> block_title(key, index)
      _ -> Enum.join(Enum.reject([labels[name] || label(name), index], &is_nil/1), " ")
    end
  end

  defp module_name(%{"module_id" => id} = block) when not is_nil(id) do
    origin = if block["module_origin"] == "shared", do: :shared, else: :local

    case Brando.Content.fetch_module(id, origin) do
      %{name: name} -> Brando.Type.I18nString.localized(name)
      _ -> nil
    end
  end

  defp module_name(_), do: nil

  defp var_name(var, key), do: Brando.Type.I18nString.localized(var["label"]) || label(key)

  defp groups(payload, key) do
    case payload[key] do
      values when is_map(values) -> Enum.sort(values)
      _ -> []
    end
  end

  defp section(title, content, review \\ nil) do
    %{title: title, rows: review_rows(content, review) ++ rows(content, [])}
  end

  # An entry review also compares the page hierarchy and block visibility.
  # Recovery copies keep their existing presentation of structural metadata.
  defp review_rows(%{"uri" => _, "parent_id" => id}, Brando.Pages.Page), do: rows(id, [label("parent_id")])

  defp review_rows(%{"type" => type, "refs" => _, "active" => active}, review)
       when not is_nil(review) and type in ["module", "module_entry", "container"] do
    rows(if(active, do: gettext("Yes"), else: gettext("No")), [gettext("Active")])
  end

  defp review_rows(_, _), do: []

  defp rows(%Structure{items: items}, path) do
    Enum.flat_map(items, fn item ->
      rows(item.value, path ++ [item.label])
      |> Enum.map(&Map.put(&1, :key, {item.key, &1.field}))
    end)
  end

  defp rows(%References{} = reference, path), do: [%{field: Enum.join(path, " › "), value: reference}]

  defp rows(%{"key" => key, "type" => type} = var, path) when is_binary(key) do
    name = var_name(var, key)
    path = path ++ [name]

    case type do
      "boolean" ->
        rows(var["value_boolean"], path)

      asset when asset in ["image", "video", "file", "gallery", "form"] ->
        rows(Map.take(var, [asset <> "_id", asset]), path)

      "link" ->
        rows(Map.take(var, ~w(value identifier_id identifier link_text link_type link_target_blank)), path)

      _ ->
        rows(var["value"], path)
    end
  end

  defp rows(%{"name" => name, "data" => data} = ref, path) when is_binary(name) and is_map(data) do
    # Ref editor capabilities describe controls, not the authored content.
    data = Map.drop(data, ~w(type extensions footnote_module_set))

    data =
      if is_map(data["data"]),
        do: Map.update!(data, "data", &Map.drop(&1, ~w(extensions footnote_module_set))),
        else: data

    media = Map.take(ref, ~w(image_id image video_id video file_id file gallery_id gallery))
    rows(Map.merge(data, media), path ++ [label(name)])
  end

  defp rows(%{"type" => type, "refs" => _} = block, path) when type in ["module", "module_entry", "container"] do
    block
    |> Map.take(~w(refs vars children table_rows block_identifiers anchor description))
    |> content_rows(path)
  end

  defp rows(value, path) when is_map(value) do
    content_rows(value, path)
  end

  defp rows(values, path) when is_list(values) do
    values
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {value, index} ->
      if is_map(value) && (is_binary(value["key"]) || is_binary(value["name"])) do
        rows(value, path)
      else
        rows(value, path ++ [to_string(index)])
      end
    end)
  end

  defp rows(value, _) when value in [nil, ""], do: []
  defp rows(value, path), do: [%{field: Enum.join(path, " › "), value: readable(value)}]

  defp content_rows(value, path) do
    value
    |> Map.drop(@metadata)
    |> Enum.sort_by(fn {key, _} -> {key not in ~w(title text value refs vars), key} end)
    |> Enum.flat_map(fn {key, value} -> rows(value, content_path(key, value, path)) end)
  end

  # These are serialization wrappers, not field names an editor recognizes.
  defp content_path(key, value, path) do
    cond do
      key in ["block", "data", "refs", "vars"] ->
        path

      key == "identifier" && match?(%References{kind: :entry}, value) ->
        if path == [], do: [gettext("Related entry")], else: path

      true ->
        path ++ [label(key)]
    end
  end

  # Keep recovery text selectable without executing stored markup.
  defp readable(value) when is_binary(value) do
    if String.contains?(value, ["<p", "<br", "<div", "<h", "<ul", "<ol", "<strong", "<em", "<a "]) do
      value
      |> String.replace(~r/<br\s*\/?\s*>|<\/(p|div|h[1-6]|li)>/i, "\n")
      |> HtmlSanitizeEx.strip_tags()
      |> HtmlEntities.decode()
      |> String.trim()
    else
      value
    end
  end

  defp readable(value), do: value

  defp label("gallery_object_overrides"), do: gettext("Image and video settings")
  defp label("gallery_objects"), do: gettext("Images and videos")
  defp label("block_identifiers"), do: gettext("Related entries")

  defp label(key) do
    label = Phoenix.Naming.humanize(key)
    if String.ends_with?(key, "_id"), do: label <> " ID", else: label
  end
end
