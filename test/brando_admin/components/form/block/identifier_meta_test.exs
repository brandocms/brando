defmodule BrandoAdmin.Components.Form.Block.IdentifierMetaTest do
  # A selection datasource's meta fields, under each selected entry in the
  # block editor: each type gets its own input.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Brando.Blueprint.Datasources.Meta
  alias BrandoAdmin.Components.Form.Block.Render

  @key "Brando.Pages.Page_1"

  defp render(type, value) do
    meta = [%Meta{key: :starts_at, type: type, label: "Starts", opts: []}]

    block_data =
      Phoenix.Component.to_form(
        %{"uid" => "metablock", "identifier_metas" => %{@key => %{"starts_at" => value}}},
        as: "entry_block[block]"
      )

    (&Render.identifier_meta/1)
    |> render_component(
      datasource_meta: meta,
      identifier: %{schema: Brando.Pages.Page, entry_id: 1},
      block_data: block_data
    )
    |> LazyHTML.from_fragment()
  end

  defp picker(html, hook), do: LazyHTML.query(html, ~s([phx-hook="#{hook}"]))

  defp stored(html) do
    html
    |> LazyHTML.query(~s(input[name="entry_block[block][identifier_metas][#{@key}][starts_at]"]))
    |> LazyHTML.attribute("value")
  end

  test "a datetime field gets the date and time picker" do
    html = render(:datetime, "2026-12-01T09:30:00.000Z")

    assert html |> picker("Brando.DateTimePicker") |> Enum.count() == 1
    assert html |> picker("Brando.DatePicker") |> Enum.empty?()
    assert stored(html) == ["2026-12-01T09:30:00.000Z"]
  end

  test "a datetime field that holds a date alone shows it as stored" do
    html = render(:datetime, "2026-12-01")

    assert html |> picker("Brando.DateTimePicker") |> LazyHTML.attribute("data-value") == ["2026-12-01"]
    assert stored(html) == ["2026-12-01"]
  end

  # A meta value is text: the picker keeps a date alone as stored
  # (`data-keep-date`). A typed field's picker writes the date and time it
  # shows, which the field casts.
  test "a datetime field keeps a date alone, a typed datetime input does not" do
    html = render(:datetime, "2026-12-01")
    assert html |> picker("Brando.DateTimePicker") |> LazyHTML.attribute("data-keep-date") == [""]

    form = Phoenix.Component.to_form(%{}, as: "entry")

    typed =
      (&BrandoAdmin.Components.Form.Input.datetime/1)
      |> render_component(field: form[:starts_at], label: "Starts", opts: [default: ~D[2026-12-01]])
      |> LazyHTML.from_fragment()
      |> picker("Brando.DateTimePicker")

    assert LazyHTML.attribute(typed, "data-value") == ["2026-12-01"]
    assert LazyHTML.attribute(typed, "data-keep-date") == []
  end

  test "a date field keeps the date picker" do
    html = render(:date, "2026-12-01")

    assert html |> picker("Brando.DatePicker") |> Enum.count() == 1
    assert html |> picker("Brando.DateTimePicker") |> Enum.empty?()
    assert stored(html) == ["2026-12-01"]
  end
end
