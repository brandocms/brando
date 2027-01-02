defmodule Brando.Content.ModuleSyncRaceTest do
  # Two saves that bring a new variable of a module to a block of it, each on its own
  # connection: whichever comes first, the block gets one.
  # Not async: commits outside the sandbox
  use ExUnit.Case, async: false

  import Brando.Test.CommittedRows, only: [delete_since!: 1, last_ids: 0]
  import Brando.Test.Contention, only: [commit: 1, hold: 1, pause: 2, resume: 1, waiter: 1]
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.BlockPreloads
  alias Brando.Content.Blocks
  alias Brando.Content.Var
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias BrandoIntegration.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @title %{"type" => "string", "key" => "title", "label" => "Title", "value" => "Stored"}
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
        {"has read the block", ~s|FROM "content_vars" AS c0 WHERE (c0."block_id" = ANY|}
      ] do
    test "a save of the module as one of an entry that has fetched the variable #{moment}", c do
      entry = pause(fn -> save_entry(c) end, unquote(query))
      module = waiter(fn -> Brando.Content.update_module(c.module.id, %{class: "other"}, c.user) end)
      assert {:ok, _page} = resume(entry)
      assert {:ok, %{class: "other"}} = Task.await(module, 30_000)
      assert keys(c) == ~w(title added)
    end
  end

  # As "Fetch missing vars" adds it to the form
  defp save_entry(c) do
    block = %{"id" => to_string(c.block_id), "vars" => [%{"id" => to_string(c.title_id)}, @added]}
    [entry_block] = c.page.entry_blocks

    c.page
    |> Page.changeset(%{}, c.user)
    |> Ecto.Changeset.put_assoc(:entry_blocks, [
      Page.Blocks.changeset(entry_block, %{"block" => block}, c.user.id, true)
    ])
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

    page = Page |> Repo.get!(page.id) |> Repo.preload(BlockPreloads.for_schema(Page))
    [%{block: %{vars: [title]}}] = page.entry_blocks
    %{user: user, module: module, page: page, block_id: block.id, title_id: title.id}
  end
end
