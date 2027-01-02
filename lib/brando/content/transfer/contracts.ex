defmodule Brando.Content.Transfer.Contracts do
  use Gettext, backend: Brando.Gettext
  @moduledoc false
  alias Brando.Content.Transfer.Error
  alias Brando.Content.Var.FollowLinkDefault
  alias Brando.Content.VarGuard
  alias Brando.Drafts.Params
  alias Brando.Repo
  alias Brando.Type.I18nString

  @settings ~w(type multi datasource datasource_module datasource_type datasource_query)
  def capture(module) do
    module = Repo.preload(module, [:refs, :vars])
    data = Params.snapshot(module)

    table =
      if module.table_template_id,
        do: Repo.get!(Brando.Content.TableTemplate, module.table_template_id) |> Repo.preload(:vars) |> table()

    data
    |> settings()
    |> Map.merge(%{
      "refs" => Map.new(data["refs"], &{&1["name"], &1["data"]["type"]}),
      "vars" => types(data["vars"]),
      "table" => table
    })
  end

  # An unset `multi` means false, the column's default: a module stored
  # without it (NULL) and the same definition installed elsewhere (false) are
  # one contract. Mirrors Brando.Content.Definition.Model.normalize_module!/1.
  defp settings(data), do: data |> Map.take(@settings) |> unset_multi()
  defp unset_multi(data), do: Map.update(data, "multi", false, &(&1 || false))

  def table(table), do: table |> Params.snapshot() |> Map.fetch!("vars") |> types()
  defp types(vars), do: Map.new(vars, &{&1["key"], var_type(&1["type"])})

  # A `rich_text` var was called `html` before brando_225: a bundle exported
  # before the upgrade names it so.
  defp var_type("html"), do: "rich_text"
  defp var_type(type), do: type

  defp var_types(nil), do: nil
  defp var_types(types) when is_map(types), do: Map.new(types, fn {key, type} -> {key, var_type(type)} end)
  defp var_types(types), do: types

  defp rename_html_vars(%{"vars" => vars} = definition) when is_list(vars),
    do: %{definition | "vars" => Enum.map(vars, &Map.update(&1, "type", nil, fn type -> var_type(type) end))}

  defp rename_html_vars(definition), do: definition

  @doc "Whether `module` is the definition a bundle names, which may be from before brando_225."
  def same_definition?(module, definition) when is_map(definition),
    do: with_plain_instructions(normalized(module)) == definition |> rename_html_vars() |> with_plain_instructions()

  def same_definition?(_module, _definition), do: false

  @doc """
  `snapshot` (`Brando.Drafts.Params.snapshot/1` of blocks) with its
  `rich_text` vars named `html`, as a snapshot taken before brando_225 has
  them: for comparing with a digest recorded then.
  """
  def with_html_vars(%{"vars" => vars} = map) when is_list(vars) do
    map
    |> Map.new(fn {key, value} -> {key, with_html_vars(value)} end)
    |> Map.put("vars", Enum.map(vars, &html_var/1))
  end

  def with_html_vars(map) when is_map(map), do: Map.new(map, fn {key, value} -> {key, with_html_vars(value)} end)
  def with_html_vars(list) when is_list(list), do: Enum.map(list, &with_html_vars/1)
  def with_html_vars(other), do: other

  defp html_var(%{"type" => "rich_text"} = var), do: var |> with_html_vars() |> Map.put("type", "html")
  defp html_var(var), do: with_html_vars(var)

  @doc """
  `snapshot`, and what it was before brando_225, brando_234 and brando_262, each alone and
  together: for comparing with a digest recorded by then.
  """
  def earlier(snapshot) do
    for snapshot <- [snapshot, with_plain_instructions(snapshot)],
        snapshot <- [snapshot, with_html_vars(snapshot)],
        snapshot <- [snapshot, with_repeated_keys(snapshot)],
        do: snapshot
  end

  # Each var that brando_262 can have named `key__2` under the `key` of the one after it again
  defp with_repeated_keys(%{"vars" => vars} = map) when is_list(vars) do
    keys = Enum.map(vars, & &1["key"])

    original = fn key ->
      original = String.replace(key || "", ~r/__\d+\z/, "")
      if original in keys, do: original, else: key
    end

    vars = Enum.map(vars, &Map.update!(&1, "key", original))
    map |> Map.delete("vars") |> with_repeated_keys() |> Map.put("vars", vars)
  end

  defp with_repeated_keys(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, with_repeated_keys(value)} end)

  defp with_repeated_keys(list) when is_list(list), do: Enum.map(list, &with_repeated_keys/1)
  defp with_repeated_keys(other), do: other

  @doc """
  `value` (a definition or a snapshot of blocks) with each var's
  instructions in one language as plain text, as they were stored before
  brando_234: for comparing with a definition or a digest from then.
  """
  def with_plain_instructions(%{"vars" => vars} = map) when is_list(vars) do
    map
    |> Map.new(fn {key, value} -> {key, with_plain_instructions(value)} end)
    |> Map.put("vars", Enum.map(vars, &plain_instructions/1))
  end

  def with_plain_instructions(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, with_plain_instructions(value)} end)

  def with_plain_instructions(list) when is_list(list), do: Enum.map(list, &with_plain_instructions/1)
  def with_plain_instructions(other), do: other

  defp plain_instructions(%{"instructions" => instructions} = var),
    do: var |> with_plain_instructions() |> Map.put("instructions", I18nString.plain(instructions))

  defp plain_instructions(var), do: with_plain_instructions(var)

  def normalized(module) do
    definition =
      module |> Params.snapshot() |> Map.take(@settings ++ ~w(code class refs vars)) |> unset_multi() |> normalize()

    # The keys here are author-defined, even "id" and "sequence". An empty
    # dictionary compares equal to a bundle from before brando_258.
    case module do
      %{translations: translations} when map_size(translations) > 0 -> Map.put(definition, "translations", translations)
      _ -> definition
    end
  end

  defp normalize(value) when is_map(value) do
    value
    |> Map.reject(fn {key, _} ->
      key in ~w(id uid version sequence creator_id updated_by_id inserted_at updated_at edited_at content_modified_at) ||
        String.ends_with?(key, "_id")
    end)
    |> Map.new(fn {key, val} -> {key, normalize(val)} end)
  end

  defp normalize(value) when is_list(value), do: Enum.map(value, &normalize/1)
  defp normalize(value), do: value

  def differences(%{"kind" => "module", "definition" => source}, %Brando.Content.Module{} = module) do
    source = source |> rename_html_vars() |> with_plain_instructions()
    destination = module |> normalized() |> with_plain_instructions()
    for key <- ~w(code class translations refs vars), source[key] != destination[key], do: key
  end

  def differences(_, _), do: []

  def check!(block, old, module, latest \\ nil) do
    # Bundles exported before the unset-multi rule carry `nil`
    old = unset_multi(old)
    latest = latest || capture(module)
    changed = Enum.filter(@settings, &(old[&1] != latest[&1]))

    if changed != [],
      do:
        Error.fail!(
          dgettext("content_transfer", "Module “%{value1}” has incompatible settings: %{value2}.",
            value1: Brando.Content.Transfer.Dependencies.label(module),
            value2: Enum.join(changed, ", ")
          )
        )

    compare!(old["refs"], latest["refs"], "reference")
    compare!(Map.new(block["refs"], &{&1["name"], &1["data"]["type"]}), latest["refs"], "reference")
    compare!(var_types(old["vars"]), latest["vars"], "variable")
    compare!(types(block["vars"]), latest["vars"], "variable")

    if var_types(old["table"]) != latest["table"],
      do:
        Error.fail!(
          dgettext(
            "content_transfer",
            "The destination table columns differ from the source. Reconcile the table template first."
          )
        )

    Enum.each(block["table_rows"], &compare!(types(&1["vars"]), latest["table"] || %{}, "table column"))
    :ok
  end

  defp compare!(old, current, kind) do
    Enum.each(old || %{}, fn {name, type} ->
      # Retained region content survives a removed insertion point.
      unless (kind == "reference" && type == "blocks" && is_nil(current[name])) || compatible?(type, current[name]),
        do:
          Error.fail!(
            dgettext(
              "content_transfer",
              "The destination %{value1} “%{value2}” is missing or has a different type.",
              value1: kind,
              value2: name
            )
          )
    end)
  end

  defp compatible?(same, same), do: true
  defp compatible?(type, "media"), do: type in ~w(picture video gallery svg file)
  defp compatible?(_, _), do: false

  def defaults(params, module) do
    vars = Enum.map(module.vars || [], &(&1 |> Brando.Color.clear_invalid_var() |> FollowLinkDefault.put()))
    params = Map.update!(params, "vars", &VarGuard.defined_keys(&1, vars))

    Enum.reduce([{"refs", "name", module.refs}, {"vars", "key", vars}], params, fn {field, key, definitions}, acc ->
      existing = acc[field]

      additions =
        definitions
        |> Enum.reject(fn definition ->
          Enum.any?(existing, &(&1[key] == Map.get(definition, String.to_existing_atom(key))))
        end)
        |> Enum.map(&definition_defaults(&1, field))

      Map.put(acc, field, existing ++ additions)
    end)
  end

  defp definition_defaults(definition, field) do
    definition
    |> Params.snapshot()
    |> Map.take(
      if(field == "vars",
        do: Brando.Content.Transfer.Portable.var_fields(),
        else: ~w(name description active collapsed sequence data image_id video_id file_id gallery_id)
      )
    )
    |> then(fn value -> if field == "refs", do: Map.put(value, "uid", Brando.Utils.generate_uid()), else: value end)
  end
end
