defmodule BrandoAdmin.Components.Form.BlockField.Placeholder do
  @moduledoc """
  What stands in for a block that is not on the page yet
  (`BlockField.Window`): one button, in the wrapper the block will have, with
  its name, its description, how many blocks are in it and whether it is
  deactivated. The browser asks for the block as the editor gets near it
  (`assets/src/hooks/BlockWindow`), so the button is seldom seen. Reaching
  it with the keyboard brings the block.

  Code that reads the page for blocks finds here what the block and those in
  it would have shown it:

    * `data-blocks`: their uids, for a visit to one (`Form/visitBlock.js`)
    * `data-notes`: the footnotes their texts refer to, in the order they are
      drawn, for the numbers of the footnotes after them
    * `data-anchors`: the page anchors in their texts, for the link dialog and
      for telling a duplicate

  `describe/1` reads all of it from the blocks as the store has them. It runs
  when a list first draws and when a block it stands for changes, not when it
  is rendered.
  """
  use BrandoAdmin, :component
  use Gettext, backend: Brando.Gettext

  import Ecto.Query, only: [from: 2]

  alias BrandoAdmin.Components.Form.BlockField.ModulePicker

  @footnote ~r/data-footnote-uid="([^"]+)"/
  @anchor ~r/<span(?=[^>]*\sdata-type="jump-anchor")[^>]*\sid="([^"]+)"/

  @typedoc "What a placeholder says of its block."
  @type t :: %{
          type: atom(),
          kind: String.t(),
          name: String.t() | nil,
          description: String.t() | nil,
          count: non_neg_integer(),
          active?: boolean(),
          collapsed?: boolean(),
          blocks: String.t(),
          notes: String.t() | nil,
          anchors: String.t() | nil
        }

  @doc "What to show for each of `blocks`, whole with the blocks in them, by uid."
  @spec describe([struct()]) :: %{optional(String.t()) => t()}
  def describe([]), do: %{}

  def describe(blocks) do
    sources = blocks |> Enum.map(&source/1) |> Enum.uniq() |> Map.new(&{&1, read(&1)})
    fragments = fragment_titles(blocks)
    Map.new(blocks, &{&1.uid, describe(&1, sources[source(&1)], fragments)})
  end

  defp describe(block, source, fragments) do
    [_ | inner] = all = with_inner(block)

    %{
      type: block.type,
      kind: kind(block, source),
      name: name(block, source, fragments),
      description: present(block.description),
      count: Enum.count(inner, &(&1.type != :slot)),
      active?: block.active != false,
      collapsed?: block.collapsed == true,
      blocks: Enum.map_join(all, " ", & &1.uid),
      notes: all |> Enum.flat_map(&notes/1) |> Enum.uniq() |> list(),
      anchors: all |> Enum.flat_map(&anchors/1) |> Enum.uniq() |> anchors_json()
    }
  end

  # Where a block's name and what it is made of come from
  defp source(%{type: :container} = block), do: {:container, block.container_id, block.container_origin || :local}
  defp source(%{module_id: nil}), do: nil
  defp source(block), do: {:module, block.module_id, block.module_origin || :local}

  defp read({:module, id, origin}), do: Brando.Content.fetch_module(id, origin)
  defp read({:container, id, origin}) when not is_nil(id), do: Brando.Content.fetch_container(id, origin)
  defp read(_none), do: nil

  defp kind(%{type: :container}, _source), do: gettext("Container")
  defp kind(%{type: :fragment}, _source), do: gettext("Fragment")
  defp kind(%{type: :module_entry}, _source), do: gettext("Entry")
  defp kind(_block, %{multi: true}), do: "Multi " <> gettext("Module")
  defp kind(_block, _source), do: gettext("Module")

  defp name(%{type: :fragment, fragment_id: id}, _source, fragments), do: fragments[id]
  defp name(_block, %{name: name}, _fragments), do: present(ModulePicker.translate(name))
  defp name(_block, _source, _fragments), do: nil

  defp fragment_titles(blocks) do
    case for %{type: :fragment, fragment_id: id} when not is_nil(id) <- blocks, uniq: true, do: id do
      [] -> %{}
      ids -> Map.new(Brando.Repo.all(from(f in Brando.Pages.Fragment, where: f.id in ^ids, select: {f.id, f.title})))
    end
  end

  # A block and those in it, in the order they are drawn
  defp with_inner(%{children: children} = block) when is_list(children),
    do: [block | Enum.flat_map(children, &with_inner/1)]

  defp with_inner(block), do: [block]

  defp notes(block) do
    case for %{data: %{data: %{text: text}}} = ref when is_binary(text) <- rows(block.refs),
             uids = found(@footnote, text),
             uids != [],
             do: {ref.name, uids} do
      [] -> []
      [{_name, uids}] -> uids
      several -> several |> in_module_order(block) |> Enum.flat_map(&elem(&1, 1))
    end
  end

  # A module's texts are drawn where its code has them, whatever their order
  # as rows is.
  defp in_module_order(texts, block) do
    code = if module = read(source(block)), do: module.code || "", else: ""

    Enum.sort_by(texts, fn {name, _uids} ->
      case Regex.run(~r/\brefs\.#{Regex.escape(name)}\b/, code, return: :index) do
        [{at, _length}] -> at
        nil -> byte_size(code)
      end
    end)
  end

  defp anchors(block) do
    texts =
      for(%{data: %{data: %{text: text}}} <- rows(block.refs), do: text) ++
        for(var <- rows(block.vars) ++ Enum.flat_map(rows(block.table_rows), &rows(&1.vars)), do: var.value)

    for text when is_binary(text) <- texts, anchor <- found(@anchor, text), do: anchor
  end

  defp rows(rows) when is_list(rows), do: rows
  defp rows(_not_loaded), do: []

  defp found(regex, text), do: regex |> Regex.scan(text, capture: :all_but_first) |> List.flatten()

  defp present(value) when value in [nil, ""], do: nil
  defp present(value), do: value

  defp list([]), do: nil
  defp list(uids), do: Enum.join(uids, " ")

  # An anchor's name can hold any character but a space, and is escaped in the
  # text it stands in
  defp anchors_json([]), do: nil
  defp anchors_json(anchors), do: anchors |> Enum.map(&HtmlEntities.decode/1) |> Jason.encode!()

  attr :uid, :string, required: true
  attr :block, :map, required: true, doc: "from `describe/1`"

  # Safari's Tab passes a button by, unless the page itself gives it a place in
  # the tab order.
  def placeholder(assigns) do
    ~H"""
    <button
      id={"placeholder-#{@uid}"}
      type="button"
      tabindex="0"
      class={["block-placeholder", !@block.active? && "is-deactivated", @block.collapsed? && "is-collapsed"]}
      phx-hook="Brando.BlockPlaceholder"
      data-block-placeholder={@uid}
      data-blocks={@block.blocks}
      data-notes={@block.notes}
      data-anchors={@block.anchors}
    >
      <span class="block-placeholder-frame">
        <span class="block-placeholder-header">
          <span class="block-type">{@block.kind} |</span>
          <span :if={@block.name} class="block-name">{@block.name}</span>
          <span :if={!@block.active?}>&lt;{gettext("Deactivated")}&gt;</span>
          <span :if={@block.description} class="description">{@block.description}</span>
          <span :if={@block.count > 0}>{ngettext("%{count} block", "%{count} blocks", @block.count)}</span>
        </span>
      </span>
    </button>
    """
  end
end
