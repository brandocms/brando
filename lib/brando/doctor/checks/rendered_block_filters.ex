defmodule Brando.Doctor.Checks.RenderedBlockFilters do
  @moduledoc """
  A rendered block field keeps its stored HTML only until a filter changes it.
  Looks for a filter before `raw` in one Liquid expression. The last key
  must literally name a block field. Assignments across expressions and
  computed keys are not followed.
  """
  use Brando.Doctor.Check
  use Gettext, backend: Brando.Gettext

  import Ecto.Query, only: [from: 2]

  alias Brando.Blueprint
  alias Brando.Content.{BlockReferences, Container, Definitions, Module, Ref}
  alias Brando.Doctor.Context
  alias Brando.Doctor.TemplateFiles
  alias Brando.Navigation.Menu
  alias Brando.Repo
  alias Brando.Tenant
  alias Brando.Type.I18nString
  alias Brando.Villain.LiquexParser

  @impl true
  def id, do: "rendered_block_filters"

  @impl true
  def label, do: dgettext("doctor", "Filters on rendered blocks")

  @impl true
  def run(%Context{} = context) do
    fields =
      for blueprint <- Blueprint.list_blueprints(:include_brando),
          field <- blueprint.__blocks_fields__(),
          into: MapSet.new(),
          do: "rendered_#{field.name}"

    parser = Brando.config(Brando.Villain)[:liquex_parser] || LiquexParser

    environments = Context.each_environment(context, fn -> {stored(), definition_directory()} end)

    stored =
      for {label, {templates, _}} <- environments,
          {name, code} <- templates,
          do: {Context.label_item(label, name), code}

    root = if context.source?, do: context.root, else: Application.app_dir(Brando.otp_app())
    directories = for {_, {_, directory}} <- environments, directory != nil, uniq: true, do: directory
    definitions = Enum.flat_map(directories, &TemplateFiles.read(root, &1))

    evaluate(stored ++ definitions, fields, parser)
  end

  @doc "Checks named templates, including ones read from source alone by migrate55."
  def evaluate(templates, fields, parser \\ LiquexParser) do
    items =
      Enum.flat_map(templates, fn {name, code} ->
        case scan(code, fields, parser) do
          [] -> []
          :unreadable -> [dgettext("doctor", "could not check %{name}", name: name)]
          names -> ["#{name} (#{Enum.join(names, ", ")})"]
        end
      end)

    case items do
      [] ->
        ok(dgettext("doctor", "no rendered block field is filtered before raw"))

      items ->
        warning(
          dgettext("doctor", "check these templates for filters before raw"),
          fix:
            dgettext(
              "doctor",
              "a filter before raw makes the HTML print as text. Print the rendered field with raw alone and change the markup in the module's template"
            ),
          items: items
        )
    end
  end

  defp scan(:unreadable, _fields, _parser), do: :unreadable
  defp scan(nil, _fields, _parser), do: []

  defp scan(code, fields, parser) do
    if String.contains?(code, "rendered_") and String.contains?(code, "raw") do
      case Liquex.parse(code, parser) do
        {:ok, document} -> document |> filtered_fields() |> Enum.filter(&MapSet.member?(fields, &1)) |> Enum.uniq()
        _ -> :unreadable
      end
    else
      []
    end
  rescue
    _ -> :unreadable
  end

  # Liquex parses arguments, whitespace control, raw and comment sections.
  # The same field/filter pair occurs inside output, echo and assign tags.
  defp filtered_fields(field: [_, _ | _] = path, filters: [{:filter, [first | _]} | rest]) do
    if first != "raw" and Enum.any?(rest, &match?({:filter, ["raw" | _]}, &1)) do
      case List.last(path) do
        {:key, name} -> [name]
        {:accessor, {:literal, name}} -> [name]
        _ -> []
      end
    else
      []
    end
  end

  defp filtered_fields(list) when is_list(list), do: Enum.flat_map(list, &filtered_fields/1)
  defp filtered_fields({_key, value}), do: filtered_fields(value)
  defp filtered_fields(_), do: []

  # During an upgrade one environment or table may still be awaiting its
  # migrations. Keep the results from every source we could read.
  defp stored do
    [&modules/0, &containers/0, &menus/0, &refs/0]
    |> Enum.flat_map(&read/1)
    |> Enum.uniq()
  end

  defp read(source) do
    source.()
  rescue
    _ -> [{dgettext("doctor", "stored templates"), :unreadable}]
  end

  defp modules do
    for {id, name, type, code} <- templates(Module) do
      label = dgettext("doctor", "module %{name} #%{id}", name: I18nString.localized(name) || "-", id: id)
      {label, TemplateFiles.liquid(type, code)}
    end
  end

  defp containers do
    for {id, name, type, code} <- templates(Container) do
      {dgettext("doctor", "container %{name} #%{id}", name: name, id: id), TemplateFiles.liquid(type, code)}
    end
  end

  defp templates(schema) do
    rows(
      from t in schema,
        where: is_nil(t.deleted_at) and like(t.code, "%rendered_%raw%"),
        order_by: t.id,
        select: {t.id, t.name, t.type, t.code}
    )
  end

  defp menus do
    query =
      from m in Menu,
        where: like(m.template, "%rendered_%raw%"),
        order_by: m.id,
        select: {m.id, m.key, m.template}

    for {id, key, code} <- rows(query), do: {dgettext("doctor", "menu %{key} #%{id}", key: key, id: id), code}
  end

  defp rows(query) do
    opts = if Repo.repo().in_transaction?(), do: [mode: :savepoint], else: []
    Repo.all(query, opts)
  end

  defp refs do
    query =
      from r in Ref,
        left_join: m in assoc(r, :module),
        where: is_nil(m.deleted_at),
        where: fragment("?->>'type' in ('html', 'svg')", r.data),
        where: fragment("?::text LIKE '%rendered_%'", r.data),
        order_by: r.id,
        select:
          {r.name, r.module_id, r.block_id,
           fragment(
             "CASE ?->>'type' WHEN 'html' THEN ?#>>'{data,text}' ELSE ?#>>'{data,code}' END",
             r.data,
             r.data,
             r.data
           )}

    refs = rows(query)
    # Follow nested blocks to the entries that own them, including
    # fragments, leaving out loose blocks and entries in the trash.
    entries = BlockReferences.list_entries_for_block_ids(for {_, _, id, _} <- refs, id != nil, do: id)

    for {name, module_id, block_id, code} <- refs,
        module_id != nil or Map.has_key?(entries, block_id) do
      label =
        if block_id,
          do: dgettext("doctor", "%{name} on block #%{id}", name: name, id: block_id),
          else: dgettext("doctor", "%{name} on module #%{id}", name: name, id: module_id)

      {label, code}
    end
  end

  defp definition_directory do
    path =
      Brando.config(Definitions)[:release_path] ||
        if(Tenant.mode() == :multi, do: "priv/modules/{site_key}", else: "priv/modules")

    if String.contains?(path, "{site_key}") do
      if key = Tenant.current_site_key(), do: String.replace(path, "{site_key}", key)
    else
      path
    end
  end
end
