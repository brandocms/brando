defmodule BrandoAdmin.Components.Form.Block.ConfigRadioPostsTest do
  # A ref's config posts the same values whether its modal is open (the
  # widgets) or closed (`carried_config`). The ref's data is rebuilt from the
  # params, so a radio group that posts "" where the closed config posts
  # nothing turns a missing value into nil instead of the schema's default.
  use ExUnit.Case, async: true
  use Phoenix.Component

  import Phoenix.LiveViewTest

  alias Brando.Content.Block
  alias Brando.Content.Ref
  alias Brando.Villain.Blocks.HeaderBlock
  alias Brando.Villain.Blocks.TextBlock
  alias BrandoAdmin.Components.Form.Block.Render

  defp wrapper(assigns) do
    ~H"""
    <.form :let={f} for={@changeset} as={:block}>
      <Render.ref refs_field={f[:refs]} ref_name="r" config_open={@config_open} target={nil} />
    </.form>
    """
  end

  # What the browser submits for the inputs named `name`: a radio only when
  # checked ("on" without a value), any other input always ("" without one).
  defp posted(html, name) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(input[name="#{name}"]))
    |> Enum.filter(fn input ->
      LazyHTML.attribute(input, "type") != ["radio"] or LazyHTML.attribute(input, "checked") != []
    end)
    |> Enum.map(fn input ->
      case {LazyHTML.attribute(input, "value"), LazyHTML.attribute(input, "type")} do
        {[value], _} -> value
        {[], ["radio"]} -> "on"
        {[], _} -> ""
      end
    end)
  end

  defp submitted(data, field) do
    ref = %Ref{name: "r", uid: "refuid0001", data: data}
    changeset = Ecto.Changeset.change(%Block{uid: "blockuid01", refs: [ref]})
    name = "block[refs][0][data][data][#{field}]"

    for config_open <- [nil, "refuid0001"] do
      render_component(&wrapper/1, changeset: changeset, config_open: config_open) |> posted(name)
    end
  end

  test "an untouched radio with no value posts nothing, open or closed" do
    text = %TextBlock{type: "text", data: %TextBlock.Data{text: "Hei", type: nil}}
    header = %HeaderBlock{type: "header", data: %HeaderBlock.Data{text: "Hei", level: nil}}

    assert submitted(text, "type") == [[], []]
    assert submitted(header, "level") == [[], []]
  end
end
