defmodule BrandoAdmin.Components.Form.Rows.Recovery do
  @moduledoc """
  An editor's own unsaved work in the entry's rows, applied again: the rows
  they added, removed or moved, and the inputs they typed in. A draft holds it
  (`Brando.EditSession.Recovery`), and `edits/3` makes it again on the rows there
  are by then.

  Text whose row is gone, because someone removed it or a colleague's unsaved
  row did not survive, is offered to its author for review (`loose/2`). It is
  never put in another row, and never brings the row back.

  Work is JSON: `"own"`, the operations in the order they apply, and
  `"names"`, the other names its rows can have by then
  (`Brando.EditSession.Rows`).
  """

  alias Brando.EditSession.Entry
  alias Brando.EditSession.Rows, as: Registers
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Changes
  alias BrandoAdmin.Components.Form.Rows.Grants

  defp mine?(_, _, %{withheld?: true}, _), do: false

  defp mine?(ctx, {:leaf, list, _, name} = key, held, user_id) do
    stored = with :unloaded <- Registers.stored(ctx.read, key), do: held.initial
    Entry.authored?(held, user_id) and not Changes.same?(Rows.spec(ctx, list), name, held.value, stored)
  end

  @doc """
  What `row` is called: by its position, and by the text that names it, as
  stored or as `user_id` has it. Nobody else's unsaved text is in it.
  """
  def place(ctx, list, row, user_id) do
    position = Enum.find_index(Rows.rows(ctx, list), &(elem(&1, 0) == row))

    label =
      Rows.label(Rows.spec(ctx, list), fn column ->
        key = Registers.leaf(list, row, column)

        case ctx.registers[key] do
          %{value: value} = held -> Entry.authored?(held, user_id) && value
          _ -> Registers.stored(ctx.read, key)
        end
      end)

    %{at: position && position + 1, label: label}
  end

  ## Applying work again

  @doc """
  `work` as edits on the rows of `ctx`. A row that is gone stays gone. What
  was typed in it has no row then, and `loose/2` finds it.

  `:author` is an editor who goes back to work they had: the rows they have
  removed since are there again.
  """
  def edits(ctx, work, opts) do
    ctx = naming(ctx, work)
    {author, opts} = Keyword.pop(opts, :author)

    {edits, _} =
      work["own"]
      |> List.wrap()
      |> Enum.flat_map_reduce(MapSet.new(), fn operation, added ->
        case read(ctx, operation) do
          {kind, list, row} -> apply_again(ctx, kind, list, row, operation, added, opts)
          nil -> {[], added}
        end
      end)

    undone(ctx, work, author, opts) ++ edits
  end

  defp undone(_, _, nil, _), do: []

  defp undone(ctx, work, author, opts) do
    {removed, added} =
      for(%{"op" => kind} = operation when kind in ["add", "remove"] <- List.wrap(work["own"]), do: read(ctx, operation))
      |> Enum.split_with(&match?({"remove", _, _}, &1))

    for {{:member, list, row, _}, %{value: :absent, operation: %{author_id: ^author}}} <- ctx.registers,
        {"remove", list, row} not in removed,
        row in Rows.stored_keys(ctx, list) or {"add", list, row} in added,
        do: Changes.undo_removal(ctx, list, row, opts)
  end

  defp apply_again(ctx, kind, list, row, operation, added, opts) do
    there? = there?(ctx, list, row) or MapSet.member?(added, {list, row})
    anchor = Registers.canonical_row(list, operation["after"], ctx.names)

    case kind do
      # Its membership says that someone has removed it since
      "add" when there? or is_map_key(ctx.registers, {:member, list, row, nil}) -> {[], added}
      "add" -> {Changes.insert(ctx, list, row, anchor, opts), MapSet.put(added, {list, row})}
      "remove" when there? -> {[Changes.remove(ctx, list, row, opts)], added}
      "move" when there? -> {[Changes.move(ctx, list, row, anchor, opts)], added}
      "type" -> {typed_again(ctx, list, row, operation, opts), added}
      _ -> {[], added}
    end
  end

  defp typed_again(ctx, list, row, operation, opts) do
    case register(ctx, "type", list, row, operation) do
      nil -> []
      {_, _, _, name} -> [Changes.leaf_edit(ctx, list, row, name, operation["value"], opts)]
    end
  end

  @doc "Whether the rows of the entry have what `operation` did, as they are saved."
  def saved?(ctx, operation) do
    with key when key != nil <- key(ctx, operation),
         stored when stored != :unloaded <- Registers.stored(ctx.read, key),
         do: did?(ctx, key, operation, stored),
         else: (_ -> false)
  end

  @doc "Whether they have it here, with everybody's unsaved work."
  def here?(ctx, operation),
    do: with(key when key != nil <- key(ctx, operation), do: did?(ctx, key, operation, now(ctx, key)))

  defp now(ctx, {:member, list, row, _}), do: if(shown?(ctx, list, row), do: :present, else: :absent)
  defp now(ctx, {:order, list, _, _}), do: for(row <- Rows.rows(ctx, list), do: elem(row, 0))

  defp now(ctx, {:leaf, _, _, _} = key),
    do: if(held = ctx.registers[key], do: held.value, else: Registers.stored(ctx.read, key))

  defp did?(_ctx, _key, %{"op" => "add"}, stored), do: stored == :present
  defp did?(_ctx, _key, %{"op" => "remove"}, stored), do: stored == :absent

  defp did?(ctx, {:leaf, list, _row, name}, %{"value" => value}, stored),
    do: Changes.same?(Rows.spec(ctx, list), name, value, stored)

  defp did?(ctx, {:order, list, _, _}, %{"row" => row, "after" => anchor}, order) do
    [row, anchor] = for name <- [row, anchor], do: Registers.canonical_row(list, name, ctx.names)
    row in order and order |> Enum.take_while(&(&1 != row)) |> List.last() == anchor
  end

  @doc "The register an operation is about, nil for one this form doesn't have."
  def key(ctx, operation) do
    with {kind, list, row} <- read(ctx, operation), do: register(ctx, kind, list, row, operation)
  end

  defp there?(ctx, list, row), do: List.keymember?(Rows.rows(ctx, list), row, 0)

  defp read(ctx, %{"op" => kind, "list" => list, "row" => row}) when is_binary(row) do
    with {:ok, list} <- address(ctx, list), do: {kind, list, Registers.canonical_row(list, row, ctx.names)}
  end

  defp read(_, _), do: nil

  defp address(ctx, [field | nested]) do
    with field when field != nil <- known(Map.keys(ctx.grants.lists), field), do: address(ctx, [field], nested)
  end

  defp address(_, _), do: nil

  defp address(_, list, []), do: {:ok, list}

  defp address(ctx, list, [row, field | nested]) when is_binary(row) do
    with field when field != nil <- known(Grants.nested(Rows.spec(ctx, list)), field),
         do: address(ctx, list ++ [Registers.canonical_row(list, row, ctx.names), field], nested)
  end

  defp address(_, _, _), do: nil

  defp column(ctx, list, [column, language]) when is_binary(language) do
    with name when name != nil <- column(ctx, list, column), do: {name, language}
  end

  defp column(ctx, list, column), do: known(Rows.spec(ctx, list).columns, column)

  defp known(names, name), do: Enum.find(names, &(Atom.to_string(&1) == name))

  @doc "`ctx` with the names `work` has for rows the form knows by another."
  def naming(ctx, work) do
    for(
      [list, row, name] when is_list(list) and is_binary(row) and is_binary(name) <- List.wrap(work["names"]),
      do: {list, row, name}
    )
    |> Enum.sort_by(fn {list, _, _} -> length(list) end)
    |> Enum.reduce(ctx, fn {list, row, name}, ctx ->
      with {:ok, list} <- address(ctx, list),
           known = Registers.canonical_row(list, name, ctx.names),
           true <- known != Registers.canonical_row(list, row, ctx.names) and there?(ctx, list, known) do
        Rows.put_alias(ctx, list, row, known)
      else
        _ -> ctx
      end
    end)
  end

  defp register(ctx, "type", list, row, operation) do
    with name when name != nil <- column(ctx, list, operation["name"]), do: Registers.leaf(list, row, name)
  end

  defp register(_, "move", list, _, _), do: Registers.order(list)
  defp register(_, _, list, row, _), do: Registers.member(list, row)

  ## Without a row

  @doc """
  The leaf registers of `user_id`'s unsaved text whose row is gone, unless they
  removed it themselves. What the row started with is not theirs, nor that they
  put a picture in (`:creator_id`). A value that may not leave its input (a password,
  a redacted field) goes with the row.
  """
  def loose(ctx, user_id) do
    for {{:leaf, list, row, column} = key, held} <- ctx.registers,
        column != :creator_id,
        mine?(ctx, key, held, user_id),
        held.operation.source != :default,
        Grants.access(ctx.grants, key) != :private,
        not shown?(ctx, list, row),
        not removed_by?(ctx, list, row, user_id),
        do: {key, held}
  end

  @doc "Whether the form has `row`, and every row around it."
  def shown?(ctx, list, row) do
    there?(ctx, list, row) and
      case Enum.split(list, -2) do
        {[], _} -> true
        {outer, [owner, _]} -> shown?(ctx, outer, owner)
      end
  end

  defp removed_by?(ctx, list, row, user_id) do
    case {ctx.registers[Registers.member(list, row)], Enum.split(list, -2)} do
      {%{value: :absent, operation: %{author_id: ^user_id}}, _} -> true
      {_, {[], _}} -> false
      {_, {outer, [owner, _]}} -> removed_by?(ctx, outer, owner, user_id)
    end
  end
end
