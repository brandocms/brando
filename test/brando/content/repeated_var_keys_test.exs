defmodule Brando.Content.RepeatedVarKeysTest do
  # Two variables of a block, or two cells of a table row, with one key: an old revision, import
  # or recovery copy can have them. Whoever writes them, each is stored under a key of its own:
  # the last one, which is the one that prints, keeps it, as after the upgrade (`brando_262`).
  use Brando.ConnCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Block
  alias Brando.Content.Blocks
  alias Brando.Content.StaleBlocks
  alias Brando.Content.Transfer
  alias Brando.Content.Transfer.Catalog
  alias Brando.Content.Var
  alias Brando.Drafts
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.ProposalFixtures
  alias Ecto.Changeset

  @named [{"title__2", "First"}, {"title", "Last"}]

  setup do
    user = Factory.insert(:random_user)
    title = %{type: :string, key: "title", label: "Title", creator_id: user.id}
    {:ok, template} = Brando.Content.create_table_template(%{name: "Rows", vars: [title]}, user)
    module = ProposalFixtures.module!(user, "Teaser", "{{ title }}", table_template_id: template.id, vars: [title])
    %{user: user, module: Repo.preload(module, :vars)}
  end

  defp var(value), do: %{"type" => "string", "key" => "title", "label" => "Title", "value" => value}
  defp pair, do: [var("First"), var("Last")]

  defp params(c, extra) do
    base = %{"type" => "module", "module_id" => c.module.id, "source" => to_string(Page.Blocks)}
    base |> Map.merge(%{"uid" => Brando.Utils.generate_uid(), "vars" => pair()}) |> Map.merge(extra)
  end

  defp insert!(c, extra \\ %{}),
    do: %Block{} |> Block.recursive_block_changeset(params(c, extra), c.user) |> Repo.insert!()

  defp update!(%{id: id}, params, user, opts \\ []) do
    Block
    |> Repo.get!(id)
    |> Repo.preload([:children, :refs, :vars, :block_identifiers, table_rows: :vars])
    |> Block.recursive_block_changeset(params, user, opts)
    |> Repo.update!()
  end

  defp vars(field, id) do
    Repo.all(from(v in Var, where: field(v, ^field) == ^id, order_by: [v.sequence, v.id], select: {v.key, v.value}))
  end

  defp rename!(field, id, key), do: Repo.update_all(from(v in Var, where: field(v, ^field) == ^id), set: [key: key])

  # What the upgrade does to a module or a block with two `title`. The release starts anew.
  defp upgrade!(field, id) do
    first = Repo.one!(from(v in Var, where: field(v, ^field) == ^id, order_by: [v.sequence, v.id], limit: 1))
    Repo.update!(Changeset.change(first, key: "title__2"))
    if field == :module_id, do: Brando.Cache.Query.evict({:ok, Repo.get!(Brando.Content.Module, id)})
  end

  # A module from before the upgrade: nobody can save one with two now
  defp old_module!(c) do
    vars = for key <- ~w(one title), do: %{type: :string, key: key, label: "Title", value: "Default"}
    module = ProposalFixtures.module!(c.user, "Old teaser", "{{ title }}", vars: vars)
    %{c | module: ProposalFixtures.one_key!(module, "title")}
  end

  # A page with a block of the module, both from before the upgrade
  defp old_page!(c) do
    page = Factory.insert(:page, creator: c.user, status: :draft)
    block = insert!(c)
    rename!(:block_id, block.id, "title")
    Repo.insert!(struct(Page.Blocks, entry_id: page.id, block_id: block.id, sequence: 0))
    {page, block}
  end

  defp load(page, user), do: Catalog.load!(Page, page.id, user)
  defp stored(page, user), do: for(%{block: %{id: id}} <- load(page, user).entry_blocks, do: vars(:block_id, id))

  test "in a block, in one inside it and in a table row", c do
    cells = [%{"vars" => pair()}]
    changeset = Block.recursive_block_changeset(%Block{}, params(c, %{"children" => [params(c, %{})]}), c.user)
    # Nobody sees another key while they type
    assert ["title", "title"] = changeset |> Changeset.apply_changes() |> Map.fetch!(:vars) |> Enum.map(& &1.key)

    block = Repo.insert!(changeset)
    assert ["title__2", "title"] = Enum.map(block.vars, & &1.key)
    for %{id: id} <- [block | block.children], do: assert(vars(:block_id, id) == @named)

    %{table_rows: [row]} = insert!(c, %{"table_rows" => cells})
    assert vars(:table_row_id, row.id) == @named
  end

  test "stored past the changeset, by the next save of the block, whatever it changes", c do
    block = insert!(c, %{"table_rows" => [%{"vars" => pair()}]})
    %{table_rows: [%{id: row_id, vars: [first, last]}]} = block
    row = %{"id" => row_id, "vars" => [%{"id" => first.id, "value" => "New"}, %{"id" => last.id}]}

    for {params, value} <- [{%{"description" => "Edited"}, "First"}, {%{"table_rows" => [row]}, "New"}] do
      rename!(:block_id, block.id, "title")
      rename!(:table_row_id, row_id, "title")

      assert %{vars: [%{key: "title__2"}, %{key: "title"}]} = update!(block, params, c.user)
      assert vars(:block_id, block.id) == @named
      assert vars(:table_row_id, row_id) == [{"title__2", value}, {"title", "Last"}]
    end
  end

  test "a name that is taken is passed over, and the last in the block's order keeps its key", c do
    block = insert!(c, %{"vars" => pair() ++ [var("Third")]})
    assert vars(:block_id, block.id) == [{"title__3", "First"}, {"title__2", "Last"}, {"title", "Third"}]

    [one, two, three] = block.vars
    Repo.update!(Changeset.change(two, key: "title"))
    update!(block, %{"vars" => for(var <- [three, one, two], do: %{"id" => var.id})}, c.user)
    assert vars(:block_id, block.id) == [{"title__2", "Third"}, {"title__3", "First"}, {"title", "Last"}]
  end

  test "a save of a module that has two gives a block both, and the block is no longer behind", c do
    c = old_module!(c)
    block = insert!(c, %{"vars" => []})
    Repo.update_all(from(b in Block, where: b.id == ^block.id), set: [module_version: 0])
    assert {:ok, %{blocks: [%{leftovers: []}]}} = StaleBlocks.report(c.module, c.user)

    assert Blocks.sync_blocks([block.id], c.module.id) == [block.id]
    assert vars(:block_id, block.id) == [{"title__2", "Default"}, {"title", "Default"}]
    assert Blocks.list_stale_block_ids(c.module) == []

    Repo.update_all(from(b in Block, where: b.id == ^block.id), set: [module_version: 0])
    assert {:ok, %{blocks: [%{leftovers: []}]}} = StaleBlocks.report(c.module, c.user)
    assert StaleBlocks.count_with_leftovers(c.module) == 0
  end

  test "a block of a module that has two names them from the start, and keeps both when it moves", c do
    c = old_module!(c)

    {:ok, block} =
      c.module.id
      |> Blocks.build_module_block(c.user.id, nil, to_string(Page.Blocks), :module)
      |> Changeset.apply_action(:insert)

    assert Enum.map(block.vars, & &1.key) == ["title__2", "title"]

    # Under another parent a block is written anew
    [first, last] = pair()
    moved = insert!(c, %{"vars" => [%{first | "key" => "title__2"}, last]})
    assert vars(:block_id, moved.id) == @named
  end

  test "a copy of a block that has two names them from the start, in its rows too", c do
    block = insert!(c, %{"table_rows" => [%{"vars" => pair()}]})
    for {field, %{id: id}} <- [block_id: block, table_row_id: hd(block.table_rows)], do: rename!(field, id, "title")
    block = Repo.preload(Repo.get!(Block, block.id), [:children, :refs, :vars, :block_identifiers, table_rows: :vars])
    copy = block |> Changeset.change() |> Blocks.duplicate_block(user_id: c.user.id) |> Changeset.apply_changes()
    for %{vars: vars} <- [copy | copy.table_rows], do: assert(Enum.map(vars, &{&1.key, &1.value}) == @named)
  end

  # It prints under the key the module has for it now. A revision with both is told apart
  test "a revision from before a variable was renamed leaves the text where it prints", c do
    %{table_rows: [row]} = block = insert!(c, %{"vars" => [var("Now")], "table_rows" => [%{"vars" => [var("Now")]}]})
    for {field, id} <- [block_id: block.id, table_row_id: row.id], do: rename!(field, id, "heading")

    old = fn [%{id: id}] -> [%{var("Hello") | "key" => "title"} |> Map.put("id", id)] end
    params = %{"vars" => old.(block.vars), "table_rows" => [%{"id" => row.id, "vars" => old.(row.vars)}]}
    update!(block, params, c.user, restore: true)
    assert vars(:block_id, block.id) == [{"heading", "Hello"}]
    assert vars(:table_row_id, row.id) == [{"heading", "Hello"}]

    both = &(old.(&1) ++ [%{var("Its own") | "key" => "heading"}])
    params = %{"vars" => both.(block.vars), "table_rows" => [%{"id" => row.id, "vars" => both.(row.vars)}]}
    update!(block, params, c.user, restore: true)
    assert vars(:block_id, block.id) == [{"title", "Hello"}, {"heading", "Its own"}]
    assert vars(:table_row_id, row.id) == [{"title", "Hello"}, {"heading", "Its own"}]
  end

  describe "an import from before the upgrade" do
    setup c do
      c = old_module!(c)
      {page, block} = old_page!(c)
      {:ok, exported} = Transfer.export([%{schema: Page, id: page.id, fields: ["blocks"]}], c.user, definitions: false)
      {:ok, archive} = Transfer.read(exported.binary)
      target = Factory.insert(:page, creator: c.user, status: :draft)
      Map.merge(c, %{archive: archive, target: target, block: block})
    end

    defp import!(c) do
      [field] = c.archive.bundle["fields"]
      target = %{"schema" => to_string(Page), "id" => c.target.id, "field" => "blocks", "mode" => "replace"}
      {:ok, plan} = Transfer.preview(c.archive, %{field["key"] => target}, c.user, dependencies: %{})
      assert plan.problems == []
      {:ok, receipt} = Transfer.apply(plan, c.user)
      receipt
    end

    test "keeps each text where the module has it now", c do
      upgrade!(:module_id, c.module.id)
      import!(c)
      assert stored(c.target, c.user) == [@named]
    end

    test "keeps both where the module has one of them left", c do
      upgrade!(:module_id, c.module.id)
      Repo.delete_all(from(v in Var, where: v.module_id == ^c.module.id and v.key == "title__2"))
      Brando.Cache.Query.evict({:ok, c.module})
      import!(c)
      assert stored(c.target, c.user) == [@named]
    end

    test "can be undone, and gives back the two that were there", c do
      old = insert!(c, %{"vars" => [var("Older"), var("Old")]})
      rename!(:block_id, old.id, "title")
      Repo.insert!(struct(Page.Blocks, entry_id: c.target.id, block_id: old.id, sequence: 0))
      receipt = import!(c)

      # As it was stored then, and its digest
      [%{block: %{id: id}}] = load(c.target, c.user).entry_blocks
      rename!(:block_id, id, "title")
      [key] = Map.keys(receipt.after)

      digest =
        load(c.target, c.user).entry_blocks |> Brando.Drafts.Params.snapshot() |> Brando.Content.Definition.Value.digest()

      receipt |> Changeset.change(after: put_in(receipt.after, [key, "fingerprint"], digest)) |> Repo.update!()

      upgrade!(:module_id, c.module.id)
      upgrade!(:block_id, id)
      assert {:ok, _} = Transfer.restore(receipt.id, c.user)
      assert stored(c.target, c.user) == [[{"title__2", "Older"}, {"title", "Old"}]]
    end
  end

  test "a whole recovery copy from before the upgrade keeps each text where the module has it now", c do
    c = old_module!(c)
    page = Factory.insert(:page, creator: c.user)
    {:ok, page} = Brando.Blueprint.EntryQuery.get(Page, page.id)
    blocks = %{"blocks" => [%{"block" => params(c, %{"module_origin" => "local", "refs" => [], "children" => []})}]}

    copy = %{
      format_version: 1,
      schema_version: Brando.Blueprint.Snapshot.get_current_version(Page),
      base_fingerprint: Drafts.fingerprint(page),
      payload: %{"main" => %{}, "blocks" => blocks, "modules" => Drafts.Modules.manifest(blocks)}
    }

    upgrade!(:module_id, c.module.id)
    assert {:ok, changeset, [], []} = Drafts.Restore.prepare_copy(copy, page, Page, c.user)
    %{entry_blocks: [%{block: block}]} = Repo.update!(changeset)
    assert vars(:block_id, block.id) == @named
  end
end
