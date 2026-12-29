defmodule Brando.BlockFixtures do
  @moduledoc "Saved blocks, and reading them back."

  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Block
  alias Brando.Pages.Page

  @doc "A page showing one block, its root: `{page, block}`."
  def page_block(title) do
    page = Brando.Factory.insert(:page, title: title, uri: Brando.Utils.slugify(title))
    Brando.Content.create_identifier(Page, page)
    source = "Elixir.Brando.Pages.Page.Blocks"
    block = Brando.Repo.insert!(%Block{type: :module, source: source, uid: Brando.Utils.generate_uid()})
    Brando.Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})
    {page, block}
  end

  @doc "The uids of the saved children of the block `parent_uid`, in order."
  def saved_children(parent_uid) do
    Brando.Repo.repo().all(
      from(b in Block,
        join: p in Block,
        on: p.id == b.parent_id,
        where: p.uid == ^parent_uid,
        order_by: [asc: b.sequence, asc: b.id],
        select: b.uid
      )
    )
  end

  @doc """
  Saves a block as root number `sequence` of `entry`, in the block field with
  the join schema `join`, from `params` as a form has them, with the blocks in
  it under `"children"`. A block without a type is a module's.
  """
  def insert_root!(user, entry, sequence, params, join \\ Page.Blocks) do
    params = row_params(params, user, join, sequence)
    block = %Block{} |> Block.recursive_block_changeset(params, user) |> Brando.Repo.insert!()
    Brando.Repo.insert!(struct(join, entry_id: entry.id, block_id: block.id, sequence: sequence))
    block
  end

  defp row_params(params, user, join, sequence) do
    children = params |> Map.get("children", []) |> Enum.with_index(&row_params(&1, user, join, &2))

    Map.merge(
      %{"type" => "module", "creator_id" => user.id, "source" => to_string(join), "sequence" => sequence},
      Map.put(params, "children", children)
    )
  end

  @doc """
  A page's block row as loaded, without the database: the row `id + 1000`
  at `sequence`, holding an empty module block `id` with `uid`.
  """
  def block_row(uid, id, sequence) do
    block =
      struct(Block, %{
        id: id,
        uid: uid,
        type: :module,
        active: true,
        collapsed: false,
        sequence: sequence,
        module_id: 5,
        creator_id: 1,
        source: Page.Blocks,
        vars: [],
        refs: [],
        table_rows: [],
        children: [],
        block_identifiers: []
      })

    %Page.Blocks{id: id + 1000, entry_id: 1, block_id: id, sequence: sequence, block: block}
  end

  @doc """
  Saves `page`'s blocks as the form saves them from the block editor's
  `ops`: each root materialized onto its row in `rows` (the page's
  `entry_blocks`), as `user`.
  """
  def save_from_ops!(page, rows, ops, user) do
    alias BrandoAdmin.Components.Form.BlockField.Ops
    alias Ecto.Changeset

    by_uid = Map.new(rows, &{&1.block.uid, &1})

    updated =
      Enum.map(ops.order, fn uid ->
        {:ok, params} = Ops.materialize_root(ops, uid)
        Page.Blocks.changeset(by_uid[uid], params, user.id, true)
      end)
      |> Brando.Content.Blocks.reject_deleted(true)
      |> Brando.Content.Blocks.strip_render_artifacts()
      |> Enum.map(&Brando.Utils.set_action/1)

    page
    |> Brando.Repo.preload(:entry_blocks)
    |> Changeset.change()
    |> Changeset.put_assoc(:entry_blocks, updated)
    |> Brando.Repo.update!()
  end
end
