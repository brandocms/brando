defmodule BrandoAdmin.Components.Form.Input.MultiSelectIdentifierTest do
  use ExUnit.Case, async: true

  alias Brando.Content.Var
  alias BrandoAdmin.Components.Form.Input.MultiSelect
  alias Ecto.Changeset
  alias Phoenix.Component
  alias Phoenix.LiveViewTest

  defmodule Choice do
    # A value field on an entry is unrelated to the option's value (its id).
    defstruct [:id, :title, value: "unrelated"]

    def __identifier__(entry, skip_cover: true) do
      send(self(), {:identifier, entry.title})
      %{title: entry.title, status: :published}
    end
  end

  defp mount do
    {:ok, socket} =
      MultiSelect.mount(%Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, myself: %Phoenix.LiveComponent.CID{cid: 1}}
      })

    socket
  end

  defp var_field(values, key \\ "a") do
    var = %Var{key: key, link_identifier_schemas: values}
    Component.to_form(Changeset.change(var), as: "var")[:link_identifier_schemas]
  end

  defp html(socket) do
    socket.assigns |> Map.put(:__changed__, nil) |> MultiSelect.render() |> LiveViewTest.rendered_to_string()
  end

  test "a closed field labels each selection once, even when the parent changes it" do
    for count <- [3, 50] do
      options = for id <- 1..count, do: %Choice{id: id, title: "Choice #{id}"}
      options = options ++ [%Choice{id: "1", title: "Duplicate"}]
      props = %{id: "multi", field: var_field(["1"]), opts: [options: options]}
      {:ok, socket} = MultiSelect.update(props, mount())
      assert_received {:identifier, "Choice 1"}
      assert html(socket) =~ "Choice 1"
      assert html(socket) =~ "status-published"
      refute_received {:identifier, _}

      props = %{props | field: var_field(["2", "1", "missing"])}
      {:ok, socket} = MultiSelect.update(props, socket)
      assert_received {:identifier, "Choice 2"}
      assert html(socket) =~ "Choice 2, Choice 1, Missing option"
      assert socket.assigns.invalid_options == [%{title: "missing"}]

      {:ok, socket} = MultiSelect.update(props, socket)
      assert html(socket) =~ "Choice 2"
      refute_received {:identifier, _}
    end
  end

  test "refresh and dependency changes invalidate labels, and opening shows every option" do
    provider = fn form, _ ->
      key = form[:key].value
      [%Choice{id: 1, title: key}, %Choice{id: 2, title: "Other"}]
    end

    props = %{id: "multi", field: var_field([]), opts: [options: provider, options_depends_on: [:key]]}
    {:ok, socket} = MultiSelect.update(props, mount())
    refute_received {:identifier, _}

    props = %{props | field: var_field(["1"])}
    {:ok, socket} = MultiSelect.update(props, socket)
    assert_received {:identifier, "a"}
    props = %{props | field: var_field(["1"], "b")}
    {:ok, socket} = MultiSelect.update(props, socket)
    assert_received {:identifier, "b"}
    {:ok, socket} = MultiSelect.update(%{action: :force_refresh_options}, socket)
    assert_received {:identifier, "b"}
    refute_received {:identifier, _}

    {:ok, socket} = MultiSelect.update(Map.put(props, :open, true), socket)
    assert html(socket) =~ ~s(data-label="Other")
    assert_received {:identifier, "b"}
    assert_received {:identifier, "Other"}
    {:ok, socket} = MultiSelect.update(props, socket)
    assert html(socket) =~ ~s(data-label="Other")
    refute_received {:identifier, _}
  end

  test "a closed field holds what it shows, and an open one all its options" do
    choice = fn id, title -> %Choice{id: id, title: title} end
    provider = fn _, _ -> Process.get(:choices) end
    props = %{id: "multi", field: var_field(["1"]), opts: [options: provider]}
    Process.put(:choices, [choice.(1, "One"), choice.(2, "Two")])
    {:ok, socket} = MultiSelect.update(props, mount())
    assert %{input_options: nil, shown_options: %{"1" => %{label: "One", entry: nil}} = shown} = socket.assigns
    assert map_size(shown) == 1

    # Something else to pick from was saved, or something else in the entry it shows
    Process.put(:choices, [%{choice.(1, "One") | value: "changed"}, choice.(2, "Second")])
    {:ok, socket} = MultiSelect.update(%{action: :force_refresh_options}, put_in(socket.assigns.__changed__, %{}))
    assert socket.assigns.__changed__ == %{}

    # Another editor picks one it hasn't shown
    {:ok, socket} = MultiSelect.update(%{props | field: var_field(["1", "2"])}, socket)
    assert html(socket) =~ "One, Second"

    {:ok, socket} = MultiSelect.update(Map.put(props, :open, true), socket)
    assert Enum.map(socket.assigns.input_options, & &1.label) == ["One", "Second"]
    {:noreply, socket} = MultiSelect.handle_event("toggle_modal", %{}, socket)
    assert %{open: false, input_options: nil} = socket.assigns
    assert html(socket) =~ "One"
  end

  test "a preset names its unselected entries before the picker opens" do
    options = [%Choice{id: 1, title: "Bold"}, %{label: "Italic", value: 2}]
    preset = %{key: "basic", label: "Basic", values: ["1", "2"]}
    props = %{id: "multi", field: var_field([]), opts: [options: options, presets: [preset]]}
    {:ok, socket} = MultiSelect.update(props, mount())
    assert html(socket) =~ "Bold, Italic"
  end

  # Another editor can have made the same choice since the browser drew the row
  test "a click on an option does what the browser showed it would, once" do
    options = for value <- ~w(red green), do: %{label: value, value: value}
    field = %Var{link_identifier_schemas: ~w(red)} |> Changeset.change() |> Component.to_form(as: "entry")
    props = %{id: "tags", field: field[:link_identifier_schemas], opts: [options: options]}
    {:ok, socket} = MultiSelect.update(props, mount())

    click = fn value, pick ->
      elem(MultiSelect.handle_event("select_option", %{"value" => value, "pick" => pick}, socket), 1)
    end

    assert click.("red", "true").assigns.selected_options == ~w(red)
    assert click.("green", "true").assigns.selected_options == ~w(red green)
    assert click.("red", false).assigns.selected_options == []
    assert click.("green", false).assigns.selected_options == ~w(red)
  end

  test "transformer selections survive intermediate echoes and take later external changes" do
    options = for value <- ~w(red green blue), do: %{label: value, value: value}

    props = fn values ->
      var = %Var{link_identifier_schemas: values}
      field = Component.to_form(Changeset.change(var), as: "transformer_item")[:link_identifier_schemas]
      %{id: "tags", field: field, opts: [options: options]}
    end

    {:ok, socket} = MultiSelect.update(props.(~w(red)), mount())
    {:noreply, socket} = MultiSelect.handle_event("select_option", %{"value" => "green"}, socket)
    {:noreply, socket} = MultiSelect.handle_event("select_option", %{"value" => "blue"}, socket)
    {:ok, socket} = MultiSelect.update(props.(~w(red green)), socket)
    assert socket.assigns.selected_options == ~w(red green blue)
    {:noreply, socket} = MultiSelect.handle_event("select_option", %{"value" => "red"}, socket)
    {:ok, socket} = MultiSelect.update(props.(~w(red green blue)), socket)
    assert socket.assigns.selected_options == ~w(green blue)
    {:ok, socket} = MultiSelect.update(props.(~w(green blue)), socket)
    {:ok, socket} = MultiSelect.update(props.(~w(red green)), socket)
    assert socket.assigns.selected_options == ~w(red green)
  end
end
