defmodule BrandoAdmin.Components.Form.Input.RadiosTest do
  # What a Blueprint form's radio group (drawn by `Primitives.input/1`, which
  # sets `post_choice`) submits and how it names itself.
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [to_form: 2]

  alias BrandoAdmin.Components.Form.Input
  alias Ecto.Changeset
  alias Phoenix.LiveViewTest

  require Phoenix.LiveViewTest

  defp field(value) do
    form = to_form(Changeset.change(%Brando.Pages.Page{}), as: "entry")
    %{form[:title] | value: value}
  end

  defp render_radios(value, options, label \\ "Answer") do
    Input
    |> Function.capture(:radios, 1)
    |> LiveViewTest.render_component(field: field(value), label: label, opts: [options: options], post_choice: true)
    |> LazyHTML.from_fragment()
  end

  # What the browser submits for the field: its inputs in order, a radio only
  # when checked ("on" without a value), the last one winning
  defp submitted(doc) do
    doc
    |> LazyHTML.query(~s(input[name="entry[title]"]))
    |> Enum.filter(&(LazyHTML.attribute(&1, "type") != ["radio"] or LazyHTML.attribute(&1, "checked") != []))
    |> Enum.map(fn input ->
      case {LazyHTML.attribute(input, "value"), LazyHTML.attribute(input, "type")} do
        {[value], _} -> value
        {[], ["radio"]} -> "on"
        {[], _} -> ""
      end
    end)
    |> List.last()
  end

  test "an option whose value is false submits false when chosen" do
    doc = render_radios(false, [%{label: "Yes", value: true}, %{label: "No", value: false}])

    assert submitted(doc) == "false"
  end

  test "a group with no options posts nothing" do
    doc = render_radios(nil, [])

    assert doc |> LazyHTML.query(~s(input[name="entry[title]"])) |> Enum.count() == 0
  end

  test "a formatted label names the group as text" do
    doc = render_radios(nil, [%{label: "High", value: "high"}], {:safe, "<em>Priority</em>"})

    assert doc |> LazyHTML.query(~s([role="radiogroup"])) |> LazyHTML.attribute("aria-label") == ["Priority"]
  end
end
