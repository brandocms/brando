defmodule Brando.Impact.EnvironmentSnapshot do
  @moduledoc """
  Published URL inventory and promotion guard for the current tenant prefix.
  Only readable pages leave this module. The checksum also covers published
  entries outside the actor's scope and content shared by several pages.
  """
  import Ecto.Query, only: [dynamic: 2, from: 2]

  alias Brando.Activity.Event
  alias Brando.Authorization.Boundary
  alias Brando.Content.{Identifier, Var}
  alias Brando.Impact.{Manifest, Page}
  alias Brando.Navigation.{Item, Menu}
  alias Brando.Pages.Fragment
  alias Brando.Repo
  alias Brando.SEO.Markdown
  alias Brando.Sites.{GlobalSet, Identity, SEO}
  alias Brando.Tenant

  defp required_schemas, do: [Identifier, Event, Menu, Item, GlobalSet, Var, Fragment, Identity, SEO]

  def read(lock?) do
    # The two environments may have different application tables. Check
    # each side before authorization, which also queries the entry table.
    tables = tenant_tables()

    with :ok <- prepare(tables, required_schemas(), lock?),
         groups = identifiers(),
         :ok <- prepare(tables, Map.keys(groups), lock?) do
      published = Enum.flat_map(groups, &entries/1)
      keys = for {_, page} <- published, do: {page.schema, page.id}
      readable = Boundary.readable_entries(keys)
      visible = Enum.filter(published, fn {_, page} -> MapSet.member?(readable, {page.schema, page.id}) end)
      pages = Map.new(visible)

      if map_size(pages) == length(visible) do
        shared = shared_entries()
        guard = Page.fingerprint({Enum.sort(published), shared, activity(keys ++ Map.keys(shared))})
        {:ok, pages, guard}
      else
        {:error, :ambiguous_path}
      end
    end
  end

  defp tenant_tables do
    sql = "SELECT tablename FROM pg_tables WHERE schemaname = $1"
    %{rows: rows} = Ecto.Adapters.SQL.query!(Repo.repo(), sql, [Tenant.current_prefix()])
    MapSet.new(rows, fn [name] -> name end)
  end

  # SHARE still permits visitor reads. Lock identifiers first so the list
  # of application tables cannot grow between discovery and comparison.
  defp prepare(tables, schemas, lock?) do
    names = schemas |> Enum.map(& &1.__schema__(:source)) |> Enum.uniq() |> Enum.sort()

    cond do
      not Enum.all?(names, &MapSet.member?(tables, &1)) -> {:error, :unavailable}
      lock? and names != [] -> lock_tables(names)
      true -> :ok
    end
  end

  defp lock_tables(names) do
    prefix = Tenant.current_prefix()

    tables =
      Enum.map_join(names, ", ", fn name ->
        table = String.replace(name, ~s("), ~s(""))
        ~s("#{prefix}"."#{table}")
      end)

    Ecto.Adapters.SQL.query!(Repo.repo(), "LOCK TABLE " <> tables <> " IN SHARE MODE NOWAIT", [])
    :ok
  end

  defp identifiers do
    from(i in Identifier, where: not is_nil(i.url) and i.url != "", select: {i.schema, i.entry_id, i.url})
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0))
    |> Map.filter(fn {schema, _} ->
      Identifier.Registry.has_persistent_identifier?(schema) and is_binary(schema.__schema__(:source))
    end)
  end

  # IDs can diverge after a copy. Compare authored fields and stored block
  # HTML across environments, keeping identity in the switch guard only.
  @ignored [:id, :inserted_at, :updated_at, :creator_id, :edited_at, :updated_by_id, :content_modified_at]
  defp entries({schema, identifiers}) do
    fields = Enum.reject(schema.__schema__(:fields) -- @ignored, &String.match?(to_string(&1), ~r/^rendered_.*_at$/))

    identifiers
    |> Enum.chunk_every(100)
    |> Enum.flat_map(fn rows ->
      ids = Enum.map(rows, &elem(&1, 1))
      entries = Repo.all(from e in schema, where: e.id in ^ids) |> Map.new(&{&1.id, &1})

      for {_, id, url} <- rows, entry = entries[id], Markdown.published?(entry) do
        {Manifest.review_path(url), %{schema: schema, id: id, hash: Page.fingerprint(Map.take(entry, fields))}}
      end
    end)
  end

  # Menus and global sets have no persistent URL identifiers. Include the
  # item, link and value rows too, even if saving them left the owner untouched.
  defp shared_entries do
    menus = Repo.all(from m in Menu, where: m.status == :published)
    menu_ids = Enum.map(menus, & &1.id)
    items = Repo.all(from i in Item, where: i.status == :published and i.menu_id in ^menu_ids)
    parent_ids = Enum.map(items, & &1.id)
    children = Repo.all(from i in Item, where: i.status == :published and i.parent_id in ^parent_ids)
    item_ids = Enum.map(items ++ children, & &1.id)

    vars =
      Repo.all(from v in Var, where: not is_nil(v.global_set_id) or v.menu_item_id in ^item_ids, preload: [:identifier])

    fragments = Repo.all(from f in Fragment, where: f.status == :published and is_nil(f.deleted_at))

    for %schema{id: id} = entry <-
          menus ++ items ++ children ++ vars ++ fragments ++ Repo.all(GlobalSet) ++ Repo.all(Identity) ++ Repo.all(SEO),
        Markdown.published?(entry),
        into: %{},
        do: {{schema, id}, Page.fingerprint(shared_fields(entry))}
  end

  # Menu and global links also follow identifiers with only an external
  # destination. Keep the resolved link in the guard, outside the page list.
  defp shared_fields(%Var{type: :link, link_type: :identifier} = var) do
    {Map.take(var, Var.__schema__(:fields)), Identifier.link_url(var.identifier),
     var.link_text || Identifier.title_text(var.identifier)}
  end

  defp shared_fields(%schema{} = entry), do: Map.take(entry, schema.__schema__(:fields))

  # Include logged changes to these entries (including association edits).
  # A note, a tool invocation or an account change is not a publishing change.
  defp activity(keys) do
    subjects =
      keys
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce(false, fn {schema, ids}, acc ->
        dynamic([e], ^acc or (e.schema == ^to_string(schema) and e.entry_id in ^ids))
      end)

    Repo.all(
      from e in Event,
        where: ^subjects,
        where: e.action not in [:note_added, :note_resolved, :note_reopened, :tool_called, :caches_cleared],
        order_by: e.id,
        select: e.id
    )
  end
end
