defmodule Brando.Impact.Sources do
  @moduledoc """
  Attribute saved HTML without adding editor metadata to public builds.
  Resolve the current entry by its identifier, then use frontend edit's
  annotated render only as a key. The displayed nodes always come from the
  artifact. Ambiguous matches and later edits get no shortcut.
  """
  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.Boundary
  alias Brando.Content.BlockReferences
  alias Brando.Content.Identifier
  alias Brando.Forms.Delivery
  alias Brando.FrontendEdit
  alias Brando.FrontendEdit.{Manifest, Targets}
  alias Brando.HTML.Tree
  alias Brando.Impact.Page
  alias Brando.Pages.Fragment
  alias Brando.Repo
  alias Brando.Tenant

  @marker ~r/^ \[\+:B<([^>]+)>\] $/
  @attribute "data-impact-source"

  def clear(document), do: Tree.map(document, &clear_source/1)

  def annotate(document, body, path, site, build, user) do
    clean = clear(document)

    if user && current_environment?(site, build) do
      Boundary.with_scope(Boundary.actor_scope(user), fn -> match_entry(clean, body, path, user, pin(site, build)) end)
    else
      {clean, []}
    end
  end

  # A draft can change hands without a permission change. Check the page
  # and block owner again, then query just the pages using this dependency.
  def refresh(sources, uid, site, build, user) do
    with %{} = source <- Enum.find(sources, &(&1.uid == uid)),
         true <- current_environment?(site, build),
         true <- Enum.all?(source.records, &readable?(&1, user)) do
      Boundary.with_scope(Boundary.actor_scope(user), fn ->
        %{source | paths: Map.get(usage([source]), source.dependency, [])}
      end)
    else
      _ -> nil
    end
  end

  defp readable?({schema, id}, user), do: Boundary.authorize_record(user, :read, schema, id) == :ok

  defp current_environment?(site, %{environment: %{id: id, site_id: site_id} = env, environment_id: id}) do
    # A replacement can reuse both the prefix and the original block UIDs.
    site_id == site.id and Tenant.current_prefix() == Tenant.prefix(site, env) and
      match?(%{id: ^id}, Tenant.Registry.get_environment_by_key(site_id, env.key)) and
      Brando.Migration.Introspect.table_exists?("content_identifiers", repo: Repo.repo(), prefix: Tenant.current_prefix())
  end

  defp current_environment?(_, _), do: not Tenant.enabled?()

  defp clear_source({tag, attrs, children}), do: {tag, Enum.reject(attrs, &(elem(&1, 0) == @attribute)), children}
  defp clear_source(node), do: node

  defp match_entry(document, body, path, user, pin) do
    urls =
      for url <- [path, URI.decode(path)],
          variant <- [url, String.trim_trailing(url, "/") <> "/"],
          uniq: true,
          do: variant

    with [%{schema: schema, entry_id: id}] <- Repo.all(from(i in Identifier, where: i.url in ^urls, limit: 2)),
         true <- FrontendEdit.blocks_schema?(schema),
         :ok <- Boundary.authorize_record(user, :read, schema, id),
         %{} = entry <- Repo.get(schema, id),
         nil <- Map.get(entry, :deleted_at) do
      annotated = FrontendEdit.with_active(fn -> fields(schema, entry, body) end)
      match_blocks(document, annotated, user, pin, {schema, id})
    else
      _ -> {document, []}
    end
  end

  defp fields(schema, entry, body) do
    for %{name: name} <- schema.__blocks_fields__(),
        stored = Delivery.finalize(Map.get(entry, :"rendered_#{name}")),
        is_binary(stored) and stored != "" and String.contains?(body, stored),
        into: "" do
      Delivery.finalize(FrontendEdit.rendered_html(entry, name)) || ""
    end
  end

  defp match_blocks(document, "", _user, _pin, _entry), do: {document, []}

  defp match_blocks(document, annotated, user, pin, entry) do
    # A marker applies only to its siblings. The nearest nested module or
    # fragment wins, just as in frontend editing.
    blocks = annotated |> Tree.parse_fragment() |> marked([]) |> Enum.uniq()
    tags = MapSet.new(blocks, &elem(&1, 0))
    candidates = Tree.find(document, fn {tag, _, _} -> tag in tags end)
    hashes = Enum.map(candidates, &digest/1)
    counts = Enum.frequencies(hashes)
    by_digest = Enum.group_by(blocks, &elem(&1, 1), &elem(&1, 2))

    # Follow the saved page's order, even when fields appear in a different
    # order in the Blueprint. A match must be unique on both sides.
    unique = for hash <- hashes, counts[hash] == 1, [uid] <- [by_digest[hash]], do: {uid, hash}

    sources = describe(unique, annotated, user, pin, entry)
    by_hash = Map.new(sources, &{&1.hash, &1.uid})
    marked = Tree.map(document, &mark_node(&1, tags, by_hash))
    {marked, Enum.uniq_by(sources, & &1.uid)}
  end

  defp marked([], found), do: found

  defp marked([{:comment, text} | rest], found) do
    with [_, uid] <- Regex.run(@marker, text),
         [{tag, _, _} = node | _] <- Enum.drop_while(rest, &(is_binary(&1) and String.trim(&1) == "")) do
      marked(rest, [{tag, digest(node), uid} | found])
    else
      _ -> marked(rest, found)
    end
  end

  defp marked([{_, _, children} | rest], found), do: marked(rest, marked(children, found))
  defp marked([_ | rest], found), do: marked(rest, found)

  defp digest(node) do
    [node]
    |> Tree.map(fn
      {:comment, _} -> []
      {tag, attrs, children} -> {tag, Enum.sort(List.keydelete(attrs, @attribute, 0)), children}
      text when is_binary(text) -> if String.trim(text) == "", do: [], else: text
      other -> other
    end)
    |> Page.fingerprint()
  end

  defp mark_node({tag, attrs, children} = node, tags, by_hash) do
    case MapSet.member?(tags, tag) && by_hash[digest(node)] do
      uid when is_binary(uid) -> {tag, [{@attribute, uid} | attrs], children}
      _ -> node
    end
  end

  defp mark_node(node, _, _), do: node

  defp describe(unique, annotated, user, pin, entry) do
    chains = Targets.chains(Enum.map(unique, &elem(&1, 0)))
    owners = MapSet.new(Manifest.field_keys(annotated))
    targets = chains |> Map.values() |> Enum.map(&Targets.target/1) |> Enum.uniq_by(& &1.uid)
    labels = Manifest.labels(targets)

    roots = chains |> Map.values() |> Enum.map(&Targets.root/1) |> Enum.uniq()
    by_root = Map.new(roots, &{&1, Targets.owner(&1)})

    permissions =
      for {:ok, {schema, id, field} = owner} <- Enum.uniq(Map.values(by_root)),
          MapSet.member?(owners, FrontendEdit.field_key(schema, id, field)),
          :ok == Boundary.authorize_record(user, :read, schema, id),
          into: %{} do
        {owner, Brando.Blueprint.admin_editor?(schema) and Manifest.editable?(owner, user)}
      end

    matches =
      for {uid, hash} <- unique,
          chain = chains[uid],
          target = Targets.target(chain),
          {:ok, {schema, id, _} = owner} <- [by_root[Targets.root(chain)]],
          Map.has_key?(permissions, owner) do
        %{
          uid: target.uid,
          hash: hash,
          label: labels[target.uid],
          shared: schema == Fragment,
          records: Enum.uniq([entry, {schema, id}]),
          dependency: dependency(target, owner),
          edit: if(permissions[owner], do: edit_path(schema, id, target.uid, pin))
        }
      end

    usage = usage(matches)
    Enum.map(matches, &Map.put(&1, :paths, Map.get(usage, &1.dependency, [])))
  end

  defp pin(site, build) do
    if Tenant.enabled?() do
      [
        brando_site_key: site.key,
        brando_environment_key: build.environment.key,
        brando_site_id: site.id,
        brando_environment_id: build.environment_id
      ]
    else
      []
    end
  end

  defp edit_path(schema, id, uid, pin) do
    schema.__admin_route__(:update, [id]) <> "?" <> URI.encode_query([{:block, uid} | pin])
  end

  defp dependency(_, {Fragment, id, _}), do: {:fragment, id}

  defp dependency(%{module_id: id, module_origin: origin}, _) when is_integer(id),
    do: {:module, id, to_string(origin || :local)}

  defp dependency(_, _), do: nil

  # Usage describes the current content graph, independently of which
  # pages changed. Shared-library and local module ids can overlap.
  defp usage(matches) do
    deps = matches |> Enum.map(& &1.dependency) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    graph = uses(deps, %{})
    ids = for {_, owners} <- graph, {schema, id} <- owners, schema != Fragment, uniq: true, do: id

    urls =
      Repo.all(
        from i in Identifier,
          where: i.entry_id in ^ids and not is_nil(i.url),
          select: {{i.schema, i.entry_id}, i.url}
      )
      |> Map.new(fn {owner, url} -> {owner, Brando.Impact.Manifest.review_path(url)} end)

    Map.new(deps, fn dep ->
      pages = pages([dep], graph, MapSet.new(), [])
      {dep, pages |> Enum.map(&urls[&1]) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()}
    end)
  end

  # Visit each layer of embedding fragments in a batch. An unreadable
  # fragment must not expose either its contents or its consumers.
  @doc "Readable direct and transitive consumers, including the fragment edges for a preview render."
  def consumers(ids) do
    deps = Enum.map(ids, &{:fragment, &1})
    graph = uses(deps, %{})
    {pages(deps, graph, MapSet.new(), []) |> Enum.uniq(), graph}
  end

  defp uses([], graph), do: graph

  defp uses(deps, graph) do
    modules = for {:module, id, _} <- deps, do: id
    fragments = for {:fragment, id} <- deps, do: id

    blocks =
      Repo.all(
        from b in "content_blocks",
          where: b.module_id in ^modules or b.fragment_id in ^fragments,
          select: {b.id, b.module_id, b.module_origin, b.fragment_id}
      )

    entries = BlockReferences.list_entries_for_block_ids(Enum.map(blocks, &elem(&1, 0)))
    readable = entries |> Map.values() |> List.flatten() |> Enum.uniq() |> Boundary.readable_entries()

    edges =
      for {block_id, mod, origin, fragment} <- blocks,
          owner <- Map.get(entries, block_id, []),
          MapSet.member?(readable, owner),
          dep = if(fragment, do: {:fragment, fragment}, else: {:module, mod, origin || "local"}) do
        {dep, owner}
      end

    graph = Map.merge(graph, Enum.group_by(edges, &elem(&1, 0), &elem(&1, 1)))
    next = for {_, {Fragment, id}} <- edges, not Map.has_key?(graph, {:fragment, id}), uniq: true, do: {:fragment, id}
    uses(next, graph)
  end

  defp pages([], _, _, found), do: found

  defp pages([dep | rest], graph, seen, found) do
    if MapSet.member?(seen, dep) do
      pages(rest, graph, seen, found)
    else
      owners = Map.get(graph, dep, [])
      next = for {Fragment, id} <- owners, do: {:fragment, id}
      pages(next ++ rest, graph, MapSet.put(seen, dep), owners ++ found)
    end
  end
end
