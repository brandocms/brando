defmodule BrandoAdmin.Components.Form.Block.ContainerScopingTest do
  # Only container blocks render palette options. Loading them for every
  # root block would copy the list off ETS once per block into one LiveView.
  use ExUnit.Case, async: true
  use Brando.ConnCase

  alias Brando.Factory
  alias BrandoAdmin.Components.Form.Block

  setup do
    {:ok, user: Factory.insert(:random_user)}
  end

  defp socket_with(assigns) do
    defaults = %{
      container_id: nil,
      type: :module,
      belongs_to: :root,
      container_not_found: false,
      fragment_not_found: false
    }

    %Phoenix.LiveView.Socket{}
    |> Phoenix.Component.assign(Map.merge(defaults, assigns))
  end

  test "only the block's own open settings hold its choices", %{user: user} do
    fragment = Factory.insert(:fragment, creator: user)
    socket = socket_with(%{type: :fragment, uid: "block-uid"})

    assert Block.set_config_open(socket, "other-uid").assigns.config_options == []
    open = Block.set_config_open(socket, "block-uid")
    assert Enum.any?(open.assigns.config_options, &(&1.id == fragment.id))
    assert Block.set_config_open(open, nil).assigns.config_options == []
  end

  describe "palette_options scoping" do
    test "a container block loads the palette list" do
      socket = Block.maybe_assign_container(socket_with(%{type: :container}))

      assert is_list(socket.assigns.palette_options)
    end

    test "a ROOT module block does not — `belongs_to` is not a reader" do
      socket = Block.maybe_assign_container(socket_with(%{type: :module, belongs_to: :root}))

      assert socket.assigns.palette_options == nil
    end

    test "nor does a child module block" do
      socket = Block.maybe_assign_container(socket_with(%{type: :module, belongs_to: :child}))

      assert socket.assigns.palette_options == nil
    end
  end

  describe "palette_options is nil, never []" do
    # `container_config` branches on `if @palette_options` to choose between the
    # palette <select> and a hidden carrier input. `[]` is truthy in Elixir, so
    # returning it renders a <select> with no options — which submits nothing for
    # `block[palette_id]`, dropping an already-set palette on the next validate.
    test "a container that disallows a custom palette gets nil, not an empty list", ctx do
      {:ok, container} =
        Brando.Content.create_container(
          %{
            name: "Scoping test container",
            namespace: "general",
            code: "<section>{{ content }}</section>",
            allow_custom_palette: false
          },
          ctx.user
        )

      socket =
        Block.maybe_assign_container(socket_with(%{type: :container, container_id: container.id}))

      refute socket.assigns.palette_options == []
      assert socket.assigns.palette_options == nil
    end
  end

  describe "a missing container or fragment does not crash the editor" do
    # `render(%{type: :container})` reads @container and @palette_options;
    # `render(%{type: :fragment})` reads @fragment. Setting only the not-found
    # flag would leave those unassigned, so a block referencing a deleted
    # container would raise KeyError mid-render and take the editor LiveView
    # down, unsaved block edits included.
    test "a deleted container still leaves :container and :palette_options assigned" do
      socket =
        Block.maybe_assign_container(socket_with(%{type: :container, container_id: 999_999_999}))

      assert socket.assigns.container_not_found
      assert Map.has_key?(socket.assigns, :container)
      assert Map.has_key?(socket.assigns, :palette_options)
    end

    test "a deleted fragment still leaves :fragment assigned" do
      socket =
        Block.maybe_assign_fragment(socket_with(%{type: :fragment, fragment_id: 999_999_999}))

      assert socket.assigns.fragment_not_found
      assert Map.has_key?(socket.assigns, :fragment)
    end
  end
end
