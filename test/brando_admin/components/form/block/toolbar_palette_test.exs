defmodule BrandoAdmin.Components.Form.Block.ToolbarPaletteTest do
  # A container block's toolbar shows its palette as a stack of colour dots.
  # Palettes may reuse a hex value for different keys (text and accent the
  # same colour), so the dots cannot be keyed by hex: LiveView raises
  # "found duplicate key" and the whole entry form fails to mount.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias BrandoAdmin.Components.Form.Block.Render

  test "renders a palette that reuses a hex value, one dot per colour" do
    palette = %Brando.Content.Palette{
      name: "Repeats",
      colors: [
        %Brando.Content.Palette.Color{key: "bg", name: "Background", hex_value: "#465238"},
        %Brando.Content.Palette.Color{key: "fg", name: "Text", hex_value: "#f8eece"},
        %Brando.Content.Palette.Color{key: "accent", name: "Accent", hex_value: "#f8eece"}
      ]
    }

    block =
      Phoenix.Component.to_form(
        %{"active" => "true", "collapsed" => "false", "anchor" => "", "description" => ""},
        as: "block"
      )

    html =
      render_component(&Render.toolbar/1,
        uid: "toolbarpalette",
        type: :container,
        block: block,
        target: nil,
        palette: palette
      )

    dots = Regex.scan(~r/class="circle tiny"/, html)
    assert length(dots) == 3
    assert html =~ ~s(data-popover="Text")
    assert html =~ ~s(data-popover="Accent")
  end
end
