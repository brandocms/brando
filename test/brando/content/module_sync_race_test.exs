defmodule Brando.Content.ModuleSyncRaceTest do
  # Two saves of one entry, or of an entry and a module its blocks are of, each on its own
  # connection: neither stops the other, and a new variable of the module is added once.
  # Not async: commits outside the sandbox
  use ExUnit.Case, async: false

  import Brando.Test.CommittedRows, only: [delete_since!: 1, last_ids: 0]
  import Brando.Test.Contention, only: [commit: 1, hold: 1, pause: 2, resume: 1, waiter: 1]
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Block
  alias Brando.Content.BlockPreloads
  alias Brando.Content.Blocks
  alias Brando.Content.StaleBlocks
  alias Brando.Content.Var
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias Brando.Revisions
  alias BrandoIntegration.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @title %{"type" => "string", "key" => "title", "label" => "Title", "value" => "Stored"}
  @reads_vars ~s|FROM "content_vars" AS c0 WHERE (c0."block_id" = ANY|
  @added %{"type" => "string", "key" => "added", "label" => "Added", "value" => "Added"}

  setup do
    before = last_ids()
    on_exit(fn -> delete_since!(before) end)
    :ok = Sandbox.checkout(Repo, sandbox: false)
    fixture!()
  end

  # A library module's blocks are synced once its save is over, with nothing locked
  test "two saves of a library module", c do
    sync = fn -> Blocks.sync_blocks([c.block_id], c.module.id) end
    first = hold(sync)
    second = waiter(sync)
    assert commit(first) == [c.block_id]
    assert Task.await(second, 30_000) == [c.block_id]
    assert keys(c) == ~w(title added)
  end

  for {moment, query} <- [
        {"has written it", ~s|INSERT INTO "content_vars"|},
        {"has read the block", @reads_vars}
      ] do
    test "a save of the module as one of an entry that has fetched the variable #{moment}", c do
      entry = pause(fn -> save_entry(c) end, unquote(query))
      module = waiter(fn -> Brando.Content.update_module(c.module.id, %{class: "other"}, c.user) end)
      assert {:ok, _page} = resume(entry)
      assert {:ok, %{class: "other"}} = Task.await(module, 30_000)
      assert keys(c) == ~w(title added)
    end
  end

  # The one takes the block before it writes the entry, the other only writes it
  test "a save of an entry with a variable changed as one that only switches the block off", c do
    typed = pause(fn -> save_entry(c) end, @reads_vars)
    switched = waiter(fn -> save_entry(c, %{"active" => false}) end)
    assert {:ok, _page} = resume(typed)
    assert {:ok, _page} = Task.await(switched, 30_000)
    assert keys(c) == ~w(title added)
    refute Repo.get!(Block, c.block_id).active
  end

  test "Resolve blocks as a save of an entry with one of them", c do
    Repo.insert!(%Var{block_id: c.block_id, type: :string, key: "gone", label: "Gone", sequence: 2})
    Repo.update_all(from(b in Block, where: b.id == ^c.block_id), set: [module_version: 0])
    resolve = fn -> StaleBlocks.apply(c.module.id, %{{:var, "gone"} => :drop}, c.user) end

    resolved = pause(resolve, ~s|ORDER BY c0."id" FOR UPDATE|)
    saved = waiter(fn -> save_entry(c) end)
    assert {:ok, %{changed: [_block]}} = resume(resolved)
    assert {:ok, _page} = Task.await(saved, 30_000)
    assert keys(c) == ~w(title added)
  end

  # A save writes the blocks in their new order, and a module's goes by their IDs
  test "a save of an entry that only moves blocks as one of their module", c do
    c = container!(c)
    [first, second] = c.block_ids
    children = for {id, place} <- Enum.with_index([second, first]), do: %{"id" => id, "sequence" => place}
    moved = pause(fn -> save_entry(c, %{"children" => children}) end, ~s|UPDATE "content_blocks" SET "sequence"|)
    synced = waiter(fn -> Blocks.sync_blocks(c.block_ids, c.module.id) end)
    assert {:ok, _page} = resume(moved)
    assert Enum.sort(Task.await(synced, 30_000)) == c.block_ids
    assert Repo.all(from(b in Block, where: b.id in ^c.block_ids, order_by: b.sequence, select: b.id)) == [second, first]
  end

  test "a restore of blocks in another order as one of their module", c do
    c = container!(c)
    [first, second] = c.block_ids
    order = &for {id, place} <- Enum.with_index(&1), do: %{"id" => id, "sequence" => place}
    {:ok, _page} = save_entry(c, %{"children" => order.([second, first])})
    {:ok, %{revision: revision}} = Revisions.create_revision(load(c.page), c.user)
    {:ok, _page} = save_entry(%{c | page: load(c.page)}, %{"children" => order.([first, second])})

    restore = fn -> Revisions.set_entry_to_revision(Page, c.page.id, revision, c.user) end
    restored = pause(restore, ~s|UPDATE "content_blocks" SET "sequence"|)
    synced = waiter(fn -> Blocks.sync_blocks(c.block_ids, c.module.id) end)
    assert {:ok, _page} = resume(restored)
    assert Enum.sort(Task.await(synced, 30_000)) == c.block_ids
    assert Repo.all(from(b in Block, where: b.id in ^c.block_ids, order_by: b.sequence, select: b.id)) == [second, first]
  end

  # As "Fetch missing vars" adds it to the form
  defp save_entry(c), do: save_entry(c, %{"vars" => [%{"id" => to_string(c.title_id)}, @added]})

  defp save_entry(%{page: %{entry_blocks: [entry_block]}} = c, params) do
    params = %{"block" => Map.put(params, "id", entry_block.block_id)}

    c.page
    |> Page.changeset(%{}, c.user)
    |> Ecto.Changeset.put_assoc(:entry_blocks, [Page.Blocks.changeset(entry_block, params, c.user.id, true)])
    |> Brando.Pages.update_page(c.user)
  end

  defp keys(c) do
    Repo.all(from(v in Var, where: v.block_id == ^c.block_id, order_by: [v.sequence, v.id], select: v.key))
  end

  # A block from before its module got the second variable
  defp fixture! do
    user = Factory.insert(:random_user, role: :superuser, avatar: nil)
    module = ProposalFixtures.module!(user, "Teaser", "<p>{{ title }}{{ added }}</p>", vars: [@title, @added])
    page = Factory.insert(:page, creator: user, uri: "race-#{System.unique_integer([:positive])}")

    {:ok, block} =
      module.id |> Blocks.build_module_block(user.id, nil, to_string(Page.Blocks), :module) |> Repo.insert()

    Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})
    Repo.delete!(Enum.find(block.vars, &(&1.key == "added")))

    page = load(page)
    [%{block: %{vars: [title]}}] = page.entry_blocks
    %{user: user, module: module, page: page, block_id: block.id, title_id: title.id}
  end

  # The page with two blocks of the module in a container instead
  defp container!(c) do
    block = %{"type" => "module", "module_id" => c.module.id, "source" => to_string(Page.Blocks), "vars" => [@title]}
    children = for place <- 0..1, do: Map.merge(block, %{"uid" => Brando.Utils.generate_uid(), "sequence" => place})
    params = %{"uid" => Brando.Utils.generate_uid(), "type" => "container", "source" => to_string(Page.Blocks)}

    container =
      %Block{} |> Block.recursive_block_changeset(Map.put(params, "children", children), c.user) |> Repo.insert!()

    Repo.update_all(from(j in Page.Blocks, where: j.entry_id == ^c.page.id), set: [block_id: container.id])
    Map.merge(c, %{page: load(c.page), block_ids: container.children |> Enum.map(& &1.id) |> Enum.sort()})
  end

  defp load(page), do: Page |> Repo.get!(page.id) |> Repo.preload(BlockPreloads.for_schema(Page))
end
