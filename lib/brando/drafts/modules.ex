defmodule Brando.Drafts.Modules do
  @moduledoc "Captures and checks the module contracts a recovery copy depends on."
  alias Brando.Content.Var.FollowLinkDefault
  alias Brando.Drafts.Params

  @contract_fields ~w(type multi datasource datasource_module datasource_type datasource_query table_template_id)a

  def manifest(block_fields) do
    block_fields |> Map.values() |> List.flatten() |> Enum.reduce(%{}, &collect/2)
  end

  defp collect(%{"block" => block}, acc), do: collect(block, acc)

  defp collect(block, acc) do
    acc =
      if block["module_id"] do
        Map.put_new_lazy(acc, key(block), fn -> definition(fetch(block)) end)
      else
        acc
      end

    Enum.reduce(block["children"] || [], acc, &collect/2)
  end

  @doc "What `manifest/1` calls the module a block follows, nil for a block without one."
  def key(%{"module_id" => id} = block) when id not in [nil, ""], do: "#{block["module_origin"] || "local"}:#{id}"
  def key(_block), do: nil

  @doc "What `manifest/1` would say now of each of `keys` (`key/1`), to compare a draft's with."
  def definitions(keys) do
    Map.new(keys, fn key ->
      [origin, id] = String.split(key, ":", parts: 2)
      {key, definition(fetch(%{"module_id" => String.to_integer(id), "module_origin" => origin}))}
    end)
  end

  @doc """
  The blocks of `block_fields` whose modules still fit them, and an issue
  for each one left out. With `keep_saved: true` a block left out is kept in
  its place as a reference to the saved block (`kept?/1`): only its identity,
  for `Brando.Drafts.Restore` to keep that block as it is saved, or to leave
  it out when the entry has no such block.
  """
  def check(block_fields, captured, opts \\ []) do
    Enum.reduce(block_fields, {%{}, []}, fn {field, blocks}, {safe_fields, issues} ->
      {safe, found} = check_blocks(blocks, captured, opts)
      {Map.put(safe_fields, field, safe), issues ++ found}
    end)
  end

  @doc "Whether `params` is a block `check/3` kept as it is saved."
  def kept?(params), do: is_map(params) and Map.get(params, "__kept__") == true

  defp check_blocks(blocks, captured, opts) do
    blocks |> Enum.with_index(1) |> Enum.reduce({[], []}, &check_block(&1, &2, captured, opts))
  end

  defp check_block({entry_block, index}, {safe, issues}, captured, opts) do
    block = entry_block["block"] || entry_block
    current = if block["module_id"], do: fetch(block)
    old = Map.get(captured, key(block))
    reasons = reasons(block, old, current)

    if reasons == [] do
      {children, child_issues} = check_blocks(block["children"] || [], captured, opts)
      adapted = block |> Map.put("children", children) |> add_defaults(current)
      row = put_adapted(entry_block, adapted)
      # Only notices use the original position. The changeset must see
      # the filtered order, with incompatible siblings removed.
      row = if opts[:copy_positions], do: Map.put(row, "__copy_position__", index), else: row
      {safe ++ [row], issues ++ child_issues}
    else
      issue = %{uid: block["uid"], module_id: block["module_id"], reasons: reasons, content: entry_block}
      safe = if opts[:keep_saved], do: safe ++ [kept(entry_block, block)], else: safe
      {safe, issues ++ [issue]}
    end
  end

  defp kept(entry_block, block) do
    identity = %{"__kept__" => true, "id" => block["id"], "uid" => block["uid"]}

    if entry_block["block"],
      do: %{"__kept__" => true, "id" => entry_block["id"], "block" => identity},
      else: identity
  end

  defp put_adapted(entry_block, adapted) do
    if entry_block["block"], do: Map.put(entry_block, "block", adapted), else: adapted
  end

  defp reasons(%{"module_id" => id}, _old, nil) when not is_nil(id), do: ["The module is missing or unavailable."]

  defp reasons(%{"module_id" => id}, nil, _current) when not is_nil(id),
    do: ["The draft has no module definition to compare."]

  defp reasons(_block, _old, nil), do: []

  defp reasons(block, old, current) do
    latest = definition(current)
    contract = Enum.filter(@contract_fields, &(old[to_string(&1)] != latest[to_string(&1)]))

    identity = changed_reason(old, latest, "uid", "The original module was replaced.")
    tables = changed_reason(old, latest, "table", "The table definition changed.")
    fields = compare_definition_fields(old["refs"], old["vars"], latest)

    # A block may already have been stale when the copy was made.
    instance =
      compare_definition_fields(instance_ref_types(block, current, latest), var_types(block["vars"] || []), latest)

    Enum.uniq(identity ++ tables ++ fields ++ instance ++ Enum.map(contract, &"Module setting #{&1} changed."))
  end

  defp changed_reason(old, latest, key, reason) do
    if old[key] != latest[key], do: [reason], else: []
  end

  defp compare_definition_fields(refs, vars, latest) do
    compare_fields("Reference", refs || %{}, latest["refs"] || %{}) ++
      compare_fields("Variable", vars || %{}, latest["vars"] || %{})
  end

  defp compare_fields(label, old, current) do
    Enum.flat_map(old, fn {name, type} ->
      cond do
        # A Blocks ref only names an insertion point. Its content is owned by
        # a separate slot, retained and exposed by the unused-content controls.
        # Keeping an obsolete region binding must not reject that whole owner.
        label == "Reference" && type == "blocks" && !Map.has_key?(current, name) -> []
        not Map.has_key?(current, name) -> ["#{label} “#{name}” was removed or renamed."]
        compatible_type?(type, current[name]) -> []
        true -> ["#{label} “#{name}” changed type."]
      end
    end)
  end

  defp compatible_type?(type, type), do: true
  # A rich_text var was called html before 0.55
  defp compatible_type?("html", "rich_text"), do: true
  defp compatible_type?("rich_text", "html"), do: true
  defp compatible_type?(type, "media"), do: type in ["picture", "video", "gallery", "svg", "file"]
  defp compatible_type?("media", type), do: type in ["picture", "video", "gallery", "svg", "file"]
  defp compatible_type?(_, _), do: false

  defp add_defaults(block, nil), do: block

  defp add_defaults(block, module) do
    vars = Enum.map(module.vars || [], &(&1 |> Brando.Color.clear_invalid_var() |> FollowLinkDefault.put()))

    block
    |> Map.put("vars", Brando.Content.VarGuard.defined_keys(block["vars"] || [], vars))
    |> add_missing("refs", "name", module.refs || [])
    |> add_missing("vars", "key", vars)
  end

  defp add_missing(block, field, key, definitions) do
    existing = block[field] || []
    keys = MapSet.new(existing, & &1[key])

    additions =
      definitions
      |> Enum.map(&Params.snapshot/1)
      |> Enum.reject(&MapSet.member?(keys, &1[key]))
      |> Enum.map(&Params.without_identity/1)
      |> Enum.map(fn params ->
        if field == "refs", do: Map.put(params, "uid", Brando.Utils.generate_uid()), else: params
      end)

    Map.put(block, field, existing ++ additions)
  end

  defp definition(nil), do: nil

  defp definition(module) do
    params = Params.snapshot(module)

    params
    |> Map.take(Enum.map(@contract_fields, &to_string/1) ++ ["uid", "version"])
    |> Map.put("multi", params["multi"] || false)
    |> Map.put("refs", ref_types(params["refs"] || []))
    |> Map.put("vars", var_types(params["vars"] || []))
    |> Map.put("table", table_definition(module))
  end

  defp table_definition(%{table_template_id: nil}), do: nil

  defp table_definition(%{table_template_id: id} = module) do
    schema = Brando.Content.TableTemplate
    prefix = Ecto.get_meta(module, :prefix)

    case Brando.Repo.get(schema, id, prefix: prefix) do
      nil -> nil
      table -> table |> Brando.Repo.preload(:vars, prefix: prefix) |> Params.snapshot() |> Map.take(["vars"])
    end
  end

  defp table_definition(_), do: nil

  defp ref_types(refs), do: Map.new(refs, &{&1["name"], get_in(&1, ["data", "type"])})

  # The block's refs, but for one the module defines to hold a ref of any
  # type: the Legacy Content Wrapper's `content`
  # (`Brando.Content.Module.any_ref_type?/2`)
  defp instance_ref_types(block, module, latest) do
    (block["refs"] || [])
    |> Enum.reject(
      &(Map.has_key?(latest["refs"], &1["name"]) and Brando.Content.Module.any_ref_type?(module, &1["name"]))
    )
    |> ref_types()
  end

  defp var_types(vars), do: Map.new(vars, &{&1["key"], &1["type"]})

  defp fetch(block) do
    origin = if block["module_origin"] == "shared", do: :shared, else: :local

    case Brando.Content.fetch_module(block["module_id"], origin) do
      %{deleted_at: nil} = module -> module
      _ -> nil
    end
  end
end
