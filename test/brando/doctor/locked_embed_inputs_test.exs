defmodule Brando.Doctor.LockedEmbedInputsTest do
  # Synchronous: it captures stderr, where any concurrent compile warning
  # would land too.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [capture_io: 2]

  alias Brando.Doctor.Checks.LockedEmbedInputs
  alias Brando.Doctor.Context
  alias Brando.Doctor.Result

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field :title, :string
      field :note, :string
    end
  end

  defmodule IdRow do
    @moduledoc false
    use Ecto.Schema

    embedded_schema do
      field :title, :string
      field :note, :string
    end
  end

  # A Blueprint whose subforms lock `note`, and the compile warnings it gave
  defp compile_holder(row, other_forms \\ nil) do
    module = Module.concat(__MODULE__, "Holder#{System.unique_integer([:positive])}")

    warnings =
      capture_io(:stderr, fn ->
        Code.compile_quoted(
          quote do
            defmodule unquote(module) do
              use Brando.Blueprint,
                application: "Brando",
                domain: "LockedEmbedInputsTest",
                schema: "Holder",
                singular: "holder",
                plural: "holders",
                gettext_module: Brando.Gettext

              identifier false
              persist_identifier false

              attributes do
                attribute :title, :string
              end

              relations do
                relation :rows, :embeds_many,
                  module: unquote(row),
                  on_replace: :delete,
                  sort_param: :sort_rows_ids,
                  drop_param: :drop_rows_ids
              end

              forms do
                form do
                  tab "Content" do
                    fieldset do
                      inputs_for :rows do
                        cardinality :many
                        default %{}
                        input :title, :text
                        input :note, :text, readonly: :unless_superuser
                      end
                    end
                  end
                end

                unquote(other_forms)
              end
            end
          end,
          "test/support/holder.ex"
        )
      end)

    {module, warnings}
  end

  test "names a locked input in rows without an id, when it compiles and in the doctor" do
    {holder, warnings} = compile_holder(Row)

    assert warnings =~ "inputs_for :rows locks :note"
    assert LockedEmbedInputs.unmatched([holder]) == [{holder, :rows, [:note]}]

    assert %Result{status: :warning, items: [item]} = LockedEmbedInputs.evaluate(LockedEmbedInputs.unmatched([holder]))
    assert item == "#{inspect(holder)}: relation :rows, :note"
  end

  test "names the inputs every form locks in the same rows" do
    other_form =
      quote do
        form :titles do
          tab "Content" do
            fieldset do
              inputs_for :rows do
                cardinality :many
                default %{}
                input :title, :text, disabled: true
                input :note, :text
              end
            end
          end
        end
      end

    {holder, warnings} = compile_holder(Row, other_form)

    assert warnings =~ "inputs_for :rows locks :note, :title"
    assert LockedEmbedInputs.unmatched([holder]) == [{holder, :rows, [:note, :title]}]
  end

  test "passes rows with an id" do
    {holder, warnings} = compile_holder(IdRow)

    refute warnings =~ "locks :note"
    assert LockedEmbedInputs.unmatched([holder]) == []
    assert %Result{status: :ok} = LockedEmbedInputs.evaluate([])
  end

  test "Brando's and the application's Blueprints pass" do
    assert %Result{status: :ok} = LockedEmbedInputs.run(Context.new([]))
  end
end
