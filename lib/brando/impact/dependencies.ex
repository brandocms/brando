defmodule Brando.Impact.Dependencies do
  @moduledoc """
  Find readable consumers of a proposed edit. Re-render the fragments between
  the edit and the requested page in dependency order, once per side.
  """
  import Ecto.Query, only: [from: 2]
  alias Brando.Authorization.Boundary
  alias Brando.Content.{BlockReferences, Identifier}
  alias Brando.Impact.{Dynamic, Overrides, Page, Photos, Sources}
  alias Brando.LivePreview
  alias Brando.Navigation.Menu
  alias Brando.Pages.Fragment
  alias Brando.Repo
  alias Brando.Sites.GlobalSet

  def list(%{id: nil}), do: []

  def list(%schema{id: id} = entry) do
    {owners, _graph} = graph(entry)
    pages(owners, {schema, id})
  end

  defp pages(owners, source) do
    ids = for {schema, id} <- owners, schema != Fragment, uniq: true, do: id
    keys = MapSet.new(owners)
    targets = Enum.group_by(LivePreview.all_targets(), & &1.schema)
    {edited, _} = source

    for row <- Repo.all(from i in Identifier, where: i.entry_id in ^ids and not is_nil(i.url), order_by: i.url),
        key = {row.schema, row.entry_id},
        key != source and MapSet.member?(keys, key),
        row.url != "",
        views = targets[row.schema],
        view = Enum.find(views, &(edited in &1.depends_on)) || LivePreview.get_target_config(row.schema),
        do: %{key: key, path: row.url, target: view.name}
  end

  defp graph(%Fragment{id: id}) do
    {embedded, graph} = Sources.consumers([id])
    declared = LivePreview.all_targets() |> declared_targets(Fragment) |> candidates() |> Boundary.readable_entries()
    {embedded ++ MapSet.to_list(declared), graph}
  end

  # Every layout can read these, even when the entry contains no blocks.
  # Offer candidates for inspection, without claiming their output changed.
  defp graph(%schema{}) when schema in [Menu, GlobalSet] do
    schemas = LivePreview.all_targets() |> Enum.map(& &1.schema) |> Enum.uniq()
    {candidates(schemas) |> Boundary.readable_entries() |> MapSet.to_list(), :all_embedded}
  end

  defp graph(%schema{id: id}) do
    identifier = Repo.get_by(Identifier, schema: schema, entry_id: id)

    direct =
      schema
      |> Brando.Worker.EntryCascade.showing_block_ids(identifier && identifier.id)
      |> BlockReferences.list_entries_for_block_ids()
      |> Map.values()
      |> List.flatten()
      |> Enum.concat(related(schema, id))
      |> Boundary.readable_entries()
      |> MapSet.to_list()

    {others, graph} = Sources.consumers(for {Fragment, id} <- direct, do: id)
    {direct ++ others, graph}
  end

  defp candidates([]), do: []

  defp candidates(schemas) do
    Repo.all(from i in Identifier, where: i.schema in ^schemas and not is_nil(i.url), select: {i.schema, i.entry_id})
  end

  defp declared_targets(targets, schema), do: for(t <- targets, schema in t.depends_on, uniq: true, do: t.schema)

  defp related(schema, id) do
    targets = LivePreview.all_targets()
    declared = declared_targets(targets, schema)

    references =
      for module <- Enum.uniq(Enum.map(targets, & &1.schema)) -- declared,
          Code.ensure_loaded?(module) and function_exported?(module, :__schema__, 1),
          name <- module.__schema__(:associations),
          %Ecto.Association.BelongsTo{related: ^schema, owner_key: key} <- [module.__schema__(:association, name)],
          owner_id <- Repo.all(from e in module, where: field(e, ^key) == ^id, select: e.id),
          do: {module, owner_id}

    candidates(declared) ++ references
  end

  def compare(pair, {schema, id} = key, user, origin, target \\ nil) do
    {owners, graph} = graph(pair.proposed)

    with true <- key in owners,
         {:ok, page} <- Dynamic.load(schema, id, user) do
      photos = Photos.new(origin, user)
      fragments = fragments(page, graph, pair.proposed, user, target)
      {before, photos, old_reads} = preview(page, pair.before, fragments, photos, target)
      {proposed, _, new_reads} = preview(page, pair.proposed, fragments, photos, target)
      # The layers come from the rendered page before signing photo URLs.
      # Include the loaded rows as well, including the assets they preload.
      fingerprint = Page.fingerprint({page, old_reads, new_reads, before.layers, proposed.layers})
      %{before: before, proposed: proposed, fingerprint: fingerprint}
    else
      _ -> nil
    end
  end

  defp preview(page, entry, fragments, photos, target) do
    # A declared layout can use any parent of the edited fragment. Carry
    # nested reads into each parent's digest, but keep only the parents
    # the selected page actually renders.
    {overrides, digests} =
      Enum.reduce(fragments, {overrides(entry), %{}}, fn fragment, {acc, digests} ->
        {next, reads} = Overrides.with_fragment_reads(acc, fn -> overrides(fragment) end)
        digest = Page.fingerprint({fragment, Map.take(digests, reads)})
        {Map.merge(acc, next), Map.put(digests, fragment.id, digest)}
      end)

    {{frame, photos}, reads} =
      Overrides.with_fragment_reads(overrides, fn ->
        Dynamic.frame(page, target, photos, [{entry.__struct__, entry.id}])
      end)

    {frame, photos, Map.take(digests, reads)}
  end

  # Load each readable fragment once for both sides and render innermost
  # first. The edited fragment already has its own snapshot.
  defp fragments(page, graph, source, user, target) do
    seen = if is_struct(source, Fragment), do: MapSet.new([source.id]), else: MapSet.new()

    # A layout can call render_fragment/3 without a block connecting it
    # to the page. Any ancestor of the edited fragment can be that call.
    roots =
      if is_struct(source, Fragment) and Fragment in LivePreview.get_target_config(page.__struct__, target).depends_on do
        for {_, owners} <- graph, {Fragment, id} <- owners, uniq: true, do: id
      else
        embedded(graph, page)
      end

    {_, fragments} = collect_fragments(roots, graph, user, {seen, []})
    Enum.reverse(fragments)
  end

  defp collect_fragments(ids, graph, user, acc) do
    Enum.reduce(ids, acc, fn id, {seen, fragments} ->
      with false <- MapSet.member?(seen, id),
           {:ok, %{status: :published} = fragment} <- Dynamic.load(Fragment, id, user) do
        {seen, fragments} = collect_fragments(embedded(graph, fragment), graph, user, {MapSet.put(seen, id), fragments})
        {seen, [fragment | fragments]}
      else
        _ -> {MapSet.put(seen, id), fragments}
      end
    end)
  end

  # Any fragment can use globals or navigation. Follow only the selected
  # page's block trees, including fragments inside containers and slots.
  defp embedded(:all_embedded, entry) do
    for {_, blocks} <- block_fields(entry),
        %{block: block} <- blocks,
        id <- fragment_ids(block),
        do: id
  end

  defp embedded(graph, %schema{id: id}) do
    for {{:fragment, fragment}, owners} <- graph, {schema, id} in owners, do: fragment
  end

  defp fragment_ids(%{active: false}), do: []
  defp fragment_ids(%{type: :fragment, fragment_id: id}), do: List.wrap(id)
  defp fragment_ids(%{children: children}) when is_list(children), do: Enum.flat_map(children, &fragment_ids/1)
  defp fragment_ids(_), do: []

  defp block_fields(%schema{} = entry) do
    for %{name: name} <- schema.__blocks_fields__(),
        blocks = Map.get(entry, :"entry_#{name}"),
        is_list(blocks),
        do: {name, blocks}
  end

  defp render_blocks(entry) do
    Enum.reduce(block_fields(entry), entry, fn {name, blocks}, acc ->
      html = Brando.Villain.parse(blocks, entry, cache_modules: true, annotate_blocks: true)
      Map.put(acc, :"rendered_#{name}", html)
    end)
  end

  defp overrides(%Fragment{} = fragment) do
    %{{:fragment, fragment.id} => fragment |> Overrides.project() |> render_blocks()}
  end

  defp overrides(%Menu{} = menu) do
    menus = Brando.Cache.Navigation.get() || %{}
    old = Repo.get!(Menu, menu.id)
    path = [Brando.Utils.access_map(menu.key), to_string(menu.language)]
    {_, menus} = pop_in(menus, [old.key, to_string(old.language)])
    %{navigation: put_in(menus, path, menu)}
  end

  defp overrides(%GlobalSet{} = set) do
    globals = Brando.Cache.get_site(:globals) || Brando.Cache.Globals.set()
    old = Repo.get!(GlobalSet, set.id)
    path = [Brando.Utils.access_map(to_string(set.language)), set.key]
    {_, globals} = pop_in(globals, [to_string(old.language), old.key])
    %{globals: put_in(globals, path, Brando.Cache.Globals.preview(set))}
  end

  defp overrides(%schema{id: id} = entry) do
    entry = render_blocks(entry)

    case Repo.get_by(Identifier, schema: schema, entry_id: id) do
      nil ->
        %{entry: entry}

      identifier ->
        rendered = Brando.Content.render_identifier(schema, entry)
        %{entry: entry, identifier: %{rendered | id: identifier.id}}
    end
  end
end
