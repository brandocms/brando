defmodule BrandoAdmin.Components.Form.ChainTest do
  # `Chain` makes the forms of `inputs_for` and `polymorphic_embed_inputs_for`
  # itself, by their private rules. If an upgrade changes how they name, number
  # or hide a form, this fails instead of the editor drifting.
  use ExUnit.Case, async: true
  use Phoenix.Component

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import PolymorphicEmbed.HTML.Component

  alias Brando.Content.Block
  alias Brando.Content.Ref
  alias Brando.Villain.Blocks.HeaderBlock
  alias Brando.Villain.Blocks.TextBlock
  alias BrandoAdmin.Components.Form.Block.Render
  alias BrandoAdmin.Components.Form.Chain
  alias Ecto.Changeset

  @text %TextBlock{type: "text", data: %TextBlock.Data{text: "Hei"}}
  @header %HeaderBlock{type: "header", data: %HeaderBlock.Data{text: "Hei"}}
  @refs [%Ref{id: 1, name: "a", data: @text}, %Ref{id: 2, name: "b", data: @header}, %Ref{id: 3, name: "c", data: @text}]
  @numbered %{"refs" => %{"0" => %{"id" => "2", "_persistent_id" => "1"}, "1" => %{"id" => "3"}, "2" => %{"name" => "d"}}}

  # A block that is saved, and a new one
  @blocks [saved: %Block{id: 3, uid: "abc", type: :module, refs: @refs}, new: %Block{uid: "abc", type: :module, refs: []}]

  # What each is: one in a field, many, and many that the browser has posted
  defp field(:one, block), do: root(block)[:block]
  defp field(:many, block), do: block_form(block, %{})[:refs]
  defp field(:posted, block), do: block_form(block, @numbered)[:refs]

  defp block_form(block, params) do
    block
    |> Changeset.cast(params, [])
    |> Changeset.cast_assoc(:refs, with: &Changeset.cast(&1, &2, [:name]))
    |> to_form(as: "block", id: "block_form-abc")
  end

  defp root(block) do
    %Brando.Pages.Page.Blocks{id: 7, entry_id: 1, sequence: 0, block: block}
    |> Changeset.change()
    |> to_form(as: "entry_block", id: "entry_block_form-abc")
  end

  attr :form, :any

  defp shown(assigns) do
    ~H"""
    <i data-form={inspect(Map.take(@form, [:id, :name, :index, :hidden, :params, :errors, :data]))} />
    """
  end

  defp html(rendered), do: rendered |> rendered_to_string() |> String.replace(~r/\s+/, " ") |> String.replace("> <", "><")

  for of <- [:one, :many, :posted], {kind, _} <- @blocks, skip_hidden <- [false, true] do
    test "inputs_for is LiveView's: #{of}, in a #{kind} block, skip_hidden: #{skip_hidden}" do
      assigns = %{field: field(unquote(of), @blocks[unquote(kind)]), skip_hidden: unquote(skip_hidden)}

      ours = ~H"""
      <Chain.inputs_for :let={f} field={@field} skip_hidden={@skip_hidden}><.shown form={f} /></Chain.inputs_for>
      """

      theirs = ~H"""
      <.inputs_for :let={f} field={@field} skip_hidden={@skip_hidden}><.shown form={f} /></.inputs_for>
      """

      assert html(ours) == html(theirs)
      assert String.contains?(html(ours), "data-form") == ({unquote(of), unquote(kind)} != {:many, :new})
    end
  end

  test "polymorphic_embed_inputs_for is the library's" do
    for ref <- Chain.forms(field(:many, @blocks[:saved])) do
      assigns = %{field: ref[:data]}

      ours = ~H"""
      <Chain.polymorphic_embed_inputs_for :let={f} field={@field}><.shown form={f} /></Chain.polymorphic_embed_inputs_for>
      """

      theirs = ~H"""
      <.polymorphic_embed_inputs_for :let={f} field={@field}><.shown form={f} /></.polymorphic_embed_inputs_for>
      """

      assert html(ours) == html(theirs)
      assert html(ours) =~ "data-form"
    end
  end

  test "a root's block form is the one inputs_for makes" do
    form = root(@blocks[:saved])
    assert [Render.nested_block_form(form)] == Chain.forms(form[:block])
  end
end
