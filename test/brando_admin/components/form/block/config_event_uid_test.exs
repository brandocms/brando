defmodule BrandoAdmin.Components.Form.Block.ConfigEventUidTest do
  # The seven block config handlers rebuild a ROOT block's form with its uid.
  #
  # For a root the changeset is the *entry_block* changeset, whose schema has no
  # `:uid` field — the block (and its uid) lives on the nested `:block` assoc.
  # `Changeset.get_field(changeset, :uid)` returns its default for an unknown
  # field, so reading it there silently yields nil and the rebuilt form gets the
  # id `"entry_block_form-"`.
  #
  # That id is load-bearing, not cosmetic: the BlockField JS hook keys its
  # sessionStorage recovery snapshot on `entry_block_form-${uid}`
  # (`assets/src/hooks/BlockField/index.js`), so a block whose form id lost its
  # uid cannot be recovered after the LiveView process dies. The DOM node would
  # also be re-created, since the id changes.
  #
  # Child blocks are not affected — their changeset *is* the block changeset.
  use ExUnit.Case, async: true
  use Brando.ConnCase

  alias Brando.Factory
  alias BrandoAdmin.Components.Form.Block
  alias BrandoAdmin.Components.Form.Block.Events
  alias BrandoAdmin.Components.Form.BlockField
  alias Ecto.Changeset
  alias Phoenix.Component

  defp create_module(user) do
    {:ok, module} =
      Brando.Content.create_module(
        %{
          name: %{"en" => "Refs and vars"},
          namespace: %{"en" => "test"},
          help_text: %{"en" => "help"},
          class: "refsandvars",
          code: "<div>{% ref refs.header %}{% ref refs.body %}{{ title }}{{ subtitle }}</div>",
          refs: [
            %{
              name: "header",
              uid: "refheader1",
              description: "header ref",
              data: %{type: "text", data: %{text: "Default header", type: "paragraph"}}
            },
            %{
              name: "body",
              uid: "refbody001",
              description: "body ref",
              data: %{type: "text", data: %{text: "Default body", type: "paragraph"}}
            }
          ],
          vars: [
            %{
              type: :string,
              label: "Title",
              key: "title",
              value: "Default title",
              placement: :content,
              width: :full
            },
            %{
              type: :string,
              label: "Subtitle",
              key: "subtitle",
              value: "Default subtitle",
              placement: :content,
              width: :full
            }
          ]
        },
        user
      )

    module
  end

  defp child_changeset(module, user) do
    BlockField.build_block(module.id, user.id, nil, "Elixir.Brando.Pages.Page.Blocks", :module)
  end

  defp wrap_block(block, :root) do
    %Brando.Pages.Page.Blocks{}
    |> Changeset.change()
    |> Changeset.put_assoc(:block, block)
  end

  defp wrap_block(block, :child), do: block

  defp uid_of(changeset, :root),
    do: changeset |> Changeset.get_assoc(:block) |> Changeset.get_field(:uid)

  defp uid_of(changeset, _child), do: Changeset.get_field(changeset, :uid)

  defp socket_for(changeset, belongs_to, module) do
    uid = uid_of(changeset, belongs_to)

    %Phoenix.LiveView.Socket{}
    |> Component.assign(:form, Block.build_form_from_changeset(changeset, uid, belongs_to))
    |> Component.assign(:belongs_to, belongs_to)
    |> Component.assign(:module_id, module.id)
    |> Component.assign(:uid, uid)
    |> Component.assign(:form_id, "page_form")
    |> Component.assign(:block_field, "blocks")
  end

  defp expected_form_id(uid, :root), do: "entry_block_form-#{uid}"
  defp expected_form_id(uid, _child), do: "child_block_form-#{uid}"

  defp vars_of(socket, :root) do
    socket.assigns.form.source
    |> Changeset.get_assoc(:block)
    |> Changeset.get_assoc(:vars)
  end

  defp vars_of(socket, _child), do: Changeset.get_assoc(socket.assigns.form.source, :vars)

  # Every handler that rebuilds the form via `Block.build_form_from_changeset/3`.
  @handlers [
    {"fetch_missing_refs", %{}},
    {"reset_ref", %{"id" => "header"}},
    {"reset_refs", %{}},
    {"fetch_missing_vars", %{}},
    {"reset_vars", %{}},
    {"reset_var", %{"id" => "title"}},
    {"delete_var", %{"id" => "title"}}
  ]

  for belongs_to <- [:root, :child] do
    describe "block config handlers keep the form uid (#{belongs_to} block)" do
      setup do
        user = Factory.insert(:random_user)
        module = create_module(user)
        {:ok, user: user, module: module}
      end

      for {event, params} <- @handlers do
        test "#{event} rebuilds the form with the block uid", %{user: user, module: module} do
          belongs_to = unquote(belongs_to)
          event = unquote(event)
          params = unquote(Macro.escape(params))

          changeset = module |> child_changeset(user) |> wrap_block(belongs_to)
          uid = uid_of(changeset, belongs_to)

          # Guard the premise: the fixture really does carry a uid, so a nil in
          # the rebuilt id can only come from the handler.
          assert is_binary(uid) and uid != ""

          socket = socket_for(changeset, belongs_to, module)
          assert {:halt, socket} = Events.handle_block_event(event, params, socket)

          assert socket.assigns.form.id == expected_form_id(uid, belongs_to)
          refute socket.assigns.form.id in ["entry_block_form-", "child_block_form-"]
        end
      end

      test "reset, delete and fetch keep unrelated edits and the order of the remaining vars", %{
        user: user,
        module: module
      } do
        belongs_to = unquote(belongs_to)
        block = child_changeset(module, user)
        [title, subtitle] = Changeset.get_assoc(block, :vars)
        title = Changeset.put_change(title, :value, "Discard me")
        subtitle = Changeset.put_change(subtitle, :value, "Still typing")
        extra = Changeset.put_change(subtitle, :key, "extra")

        socket =
          block
          |> Changeset.put_assoc(:vars, [title, extra, title, subtitle])
          |> wrap_block(belongs_to)
          |> socket_for(belongs_to, module)

        assert {:halt, reset} = Events.handle_block_event("reset_var", %{"id" => "title"}, socket)
        assert [default, ^extra, default, ^subtitle] = vars_of(reset, belongs_to)
        assert %{value: "Default title", id: nil, module_id: nil} = Changeset.apply_changes(default)

        # Deleting a var also works when its module is unavailable.
        no_module = update_in(reset.assigns, &Map.delete(&1, :module_id))
        assert {:halt, deleted} = Events.handle_block_event("delete_var", %{"id" => "title"}, no_module)
        assert [^extra, ^subtitle] = vars_of(deleted, belongs_to)

        socket = Component.assign(deleted, :module_id, module.id)
        assert {:halt, fetched} = Events.handle_block_event("fetch_missing_vars", %{}, socket)
        assert [^extra, ^subtitle, ^default] = vars_of(fetched, belongs_to)
      end

      # The var reset handlers rebuild each var from the module default via a
      # plain map. That map was hand-pruned of `Var`'s associations, and the
      # list never grew the `:video` and `:gallery` relations added later — so
      # both arrived at `put_assoc/3` as `%Ecto.Association.NotLoaded{}`, which
      # raises `UndefinedFunctionError` on `__changeset__/0` and kills the
      # editor LiveView. Every var type hit it, video/gallery vars included.
      test "reset_vars carries media vars without a NotLoaded assoc", %{
        user: user,
        module: module
      } do
        belongs_to = unquote(belongs_to)

        {:ok, module} =
          Brando.Content.update_module(
            module,
            %{
              vars:
                Enum.map(module.vars, fn var ->
                  var |> Map.from_struct() |> Map.put(:type, :video)
                end)
            },
            user
          )

        changeset = module |> child_changeset(user) |> wrap_block(belongs_to)
        socket = socket_for(changeset, belongs_to, module)

        assert {:halt, socket} = Events.handle_block_event("reset_vars", %{}, socket)

        vars = vars_of(socket, belongs_to)
        keys = vars |> Enum.map(&Changeset.get_field(&1, :key)) |> Enum.sort()

        assert keys == ["subtitle", "title"]
        assert Enum.all?(vars, &(Changeset.get_field(&1, :type) == :video))
      end
    end
  end
end
