defmodule BrandoAdmin.Components.Form.CarriedVarTest do
  # A var the block editor shows no field for still round-trips its
  # definition through hidden inputs while it is unsaved. Its label, and its
  # options' labels, are language maps: one input per language.
  use ExUnit.Case, async: true
  use Phoenix.Component

  import Phoenix.LiveViewTest

  alias Brando.Content.Block
  alias Brando.Content.Var
  alias BrandoAdmin.Components.Form.Block.Render
  alias Ecto.Changeset

  @user 1
  @attacker 2

  defp wrapper(assigns) do
    ~H"""
    <.form :let={f} for={@changeset} as={:block}>
      <.inputs_for :let={var} field={f[:vars]}>
        <input :for={{name, value} <- Render.carried_var(var)} type="hidden" name={name} value={value} />
      </.inputs_for>
    </.form>
    """
  end

  test "a label map and option label maps are carried as one input per language" do
    var = %Var{
      key: "size",
      type: :select,
      label: %{"en" => "Size", "no" => "Størrelse"},
      value: "40",
      options: [%Var.Option{label: %{"en" => "Small", "no" => "Liten"}, value: "40"}]
    }

    changeset = Changeset.change(%Block{vars: [var]})
    html = render_component(&wrapper/1, changeset: changeset)

    assert html =~ ~s(name="block[vars][0][label][en]" value="Size")
    assert html =~ ~s(name="block[vars][0][label][no]" value="Størrelse")
    assert html =~ ~s(name="block[vars][0][options][0][label][en]" value="Small")
    assert html =~ ~s(name="block[vars][0][options][0][label][no]" value="Liten")
    assert html =~ ~s(name="block[vars][0][options][0][value]" value="40")
  end

  # `carried_var/1` round-trips an unsaved var's cast surface through hidden
  # inputs, so every attribute in that set is hand-editable before submit, and
  # a field added to `@var_attrs` widens that DOM surface with it.
  describe "what is carried" do
    test "excludes ownership and parentage, keeps values" do
      carried = Block.carried_var_attrs()

      for owner_attr <- [
            :creator_id,
            :block_id,
            :page_id,
            :module_id,
            :global_set_id,
            :table_template_id
          ] do
        refute owner_attr in carried,
               "#{owner_attr} is server authority and must not be client-editable"
      end

      # A palette or identifier var stores its value in these — dropping them
      # would be silent data loss on the first save, which is the trap the
      # identity-only shortcut falls into.
      for value_attr <- [
            :type,
            :key,
            :value,
            :placement,
            :palette_id,
            :identifier_id,
            :image_id,
            :video_id,
            :gallery_id,
            :file_id,
            :config_target
          ] do
        assert value_attr in carried
      end
    end

    test "carried set is within the cast surface, and neither holds an owner" do
      carried = MapSet.new(Block.carried_var_attrs())
      cast = MapSet.new(Block.var_attrs())

      # Anything carried but not cast would be a dead input.
      assert MapSet.subset?(carried, cast)
      assert MapSet.disjoint?(cast, MapSet.new(Brando.Content.VarAttrs.owner()))
    end

    test "var_changeset ignores a client-supplied creator_id" do
      changeset =
        Block.var_changeset(
          %Var{},
          %{"type" => "string", "key" => "title", "creator_id" => to_string(@attacker)},
          @user
        )

      assert Changeset.get_field(changeset, :creator_id) == @user
    end

    test "an existing var keeps its original creator" do
      # Not "last editor wins" — forcing on every cast would rewrite authorship
      # whenever someone else edits the block.
      changeset =
        Block.var_changeset(
          %Var{id: 1, creator_id: @attacker},
          %{"value" => "edited", "creator_id" => to_string(@attacker)},
          @user
        )

      assert Changeset.get_field(changeset, :creator_id) == @attacker
      refute Map.has_key?(changeset.changes, :creator_id)
    end
  end
end
