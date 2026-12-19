defmodule BrandoAdmin.Components.Form.ModulePropsTest do
  use Brando.ConnCase, async: true

  alias Brando.Content.Module
  alias Brando.Factory
  alias BrandoAdmin.Components.Form.ModuleProps

  test "parent choices keep translated identifiers without loading templates or sketches" do
    parent =
      Factory.insert(:module,
        name: %{"en" => "Cards", "no" => "Kort"},
        namespace: %{"en" => "Content", "no" => "Innhold"},
        code: "{{ content }}",
        markdown_code: "# {{ title }}",
        svg: Base.encode64("<svg/>")
      )

    child = Factory.insert(:module, parent_id: parent.id)
    socket = ModuleProps.assign_available_parents(%Phoenix.LiveView.Socket{})
    options = socket.assigns.available_parents

    refute Enum.any?(options, &(&1.id == child.id))

    option = Enum.find(options, &(&1.id == parent.id))
    assert %Module{code: nil, markdown_code: nil, svg: nil} = option
    assert option.name == parent.name
    assert option.namespace == parent.namespace
    assert Module.__identifier__(option, skip_cover: true).title == Module.__identifier__(parent, skip_cover: true).title
  end
end
