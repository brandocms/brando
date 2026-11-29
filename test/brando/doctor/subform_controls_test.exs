defmodule Brando.Doctor.SubformControlsTest do
  # Synchronous: it captures stderr, where any concurrent compile warning
  # would land too.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [capture_io: 2]

  alias Brando.Doctor.Checks.SubformControls
  alias Brando.Doctor.Context
  alias Brando.Doctor.Result

  defp compile_holder(relations) do
    module = Module.concat(__MODULE__, "Holder#{System.unique_integer([:positive])}")

    capture_io(:stderr, fn ->
      Code.compile_quoted(
        quote do
          defmodule unquote(module) do
            use Brando.Blueprint,
              application: "Brando",
              domain: "SubformControlsTest",
              schema: "Holder",
              singular: "holder",
              plural: "holders",
              gettext_module: Brando.Gettext

            identifier false
            persist_identifier false

            attributes do
              attribute :title, :string
            end

            unquote(relations)

            forms do
              form do
                tab "Content" do
                  fieldset do
                    inputs_for :rows do
                      cardinality :many
                      default %{}
                      input :title, :text
                    end

                    inputs_for :parts do
                      cardinality :many
                      default %{}
                      input :title, :text
                    end
                  end
                end
              end
            end
          end
        end,
        "test/support/holder.ex"
      )
    end)

    module
  end

  test "names each relation whose many-subform lacks a control, with the options to add" do
    holder =
      compile_holder(
        quote do
          relations do
            relation :rows, :embeds_many, module: Brando.SubformControlsTest.Row, on_replace: :delete

            relation :parts, :has_many,
              module: Brando.SubformControlsTest.Part,
              foreign_key: :holder_id,
              on_replace: :delete,
              cast: true,
              sort_param: :sort_parts_ids
          end
        end
      )

    assert [
             {^holder, :rows, [sort_param: :sort_rows_ids, drop_param: :drop_rows_ids]},
             {^holder, :parts, [drop_param: :drop_parts_ids]}
           ] = SubformControls.missing_controls([holder])

    assert %Result{status: :warning, items: [rows, parts]} =
             SubformControls.evaluate(SubformControls.missing_controls([holder]))

    assert rows == "#{inspect(holder)}: relation :rows, sort_param: :sort_rows_ids, drop_param: :drop_rows_ids"
    assert parts == "#{inspect(holder)}: relation :parts, drop_param: :drop_parts_ids"
  end

  test "passes with both options on every relation" do
    holder =
      compile_holder(
        quote do
          relations do
            relation :rows, :embeds_many,
              module: Brando.SubformControlsTest.Row,
              on_replace: :delete,
              sort_param: :sort_rows_ids,
              drop_param: :drop_rows_ids

            relation :parts, :has_many,
              module: Brando.SubformControlsTest.Part,
              foreign_key: :holder_id,
              on_replace: :delete,
              cast: true,
              sort_param: :sort_parts_ids,
              drop_param: :drop_parts_ids
          end
        end
      )

    assert SubformControls.missing_controls([holder]) == []
    assert SubformControls.raising_removals([holder]) == []
    assert %Result{status: :ok} = SubformControls.evaluate([])
  end

  test "names a has_many whose removed rows raise for want of an on_replace" do
    holder =
      compile_holder(
        quote do
          relations do
            relation :rows, :embeds_many,
              module: Brando.SubformControlsTest.Row,
              sort_param: :sort_rows_ids,
              drop_param: :drop_rows_ids

            relation :parts, :has_many,
              module: Brando.SubformControlsTest.Part,
              foreign_key: :holder_id,
              cast: true,
              sort_param: :sort_parts_ids,
              drop_param: :drop_parts_ids
          end
        end
      )

    assert SubformControls.missing_controls([holder]) == []
    assert SubformControls.raising_removals([holder]) == [{holder, :parts}]

    assert %Result{status: :warning, items: [parts]} =
             SubformControls.evaluate([], SubformControls.raising_removals([holder]))

    assert parts == "#{inspect(holder)}: relation :parts, on_replace: :delete"
  end

  test "Brando's and the application's Blueprints pass, but for two that raise on a removal by design" do
    blueprints = Enum.uniq(Brando.Blueprint.list_blueprints() ++ Brando.Blueprint.brando_blueprints())

    assert SubformControls.missing_controls(blueprints) == []

    # Test Blueprints whose relations raise on a replace on purpose.
    assert Enum.sort(SubformControls.raising_removals(blueprints)) ==
             [{Brando.LinkTest.Case, :archive}, {Brando.SavedElsewhereTest.Shelf, :items}]

    assert %Result{status: :warning, items: [_archive, _items]} = SubformControls.run(Context.new([]))
  end
end
