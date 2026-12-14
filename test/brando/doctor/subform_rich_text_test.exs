defmodule Brando.Doctor.SubformRichTextTest do
  use ExUnit.Case, async: true

  alias Brando.Doctor.Checks.SubformRichText

  defmodule Row do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "Doctor",
      schema: "Row",
      singular: "row",
      plural: "rows",
      gettext_module: Brando.Gettext

    identifier false
    persist_identifier false

    attributes do
      attribute :owner_id, :integer
      attribute :text, :text
      attribute :caption, :text
      attribute :intro, :text
      attribute :aside, :text
    end

    forms do
      form do
        tab "Main" do
          fieldset do
            input :text, :rich_text
            input :caption, :textarea
            input :intro, :rich_text
          end
        end
      end

      form :other do
        tab "Main" do
          fieldset do
            input :text, :textarea
            input :caption, :rich_text
            input :aside, :rich_text
          end
        end
      end
    end
  end

  defmodule Owner do
    @moduledoc false
    use Brando.Blueprint,
      application: "Brando",
      domain: "Doctor",
      schema: "Owner",
      singular: "owner",
      plural: "owners",
      gettext_module: Brando.Gettext

    identifier false
    persist_identifier false

    relations do
      relation :lead, :has_one, module: Row
      relation :rows, :has_many, module: Row
      relation :featured, :belongs_to, module: Row
      relation :related, :many_to_many, module: Row, join_through: "owner_related"
      relation :custom, :has_many, module: Row
    end

    forms do
      form do
        tab "Main" do
          fieldset do
            inputs_for :lead do
              cardinality :one
              input :text, :textarea
              input :intro, :rich_text
            end

            inputs_for :rows do
              cardinality :many
              default %{}
              input :text, :textarea
              input :intro, :rich_text
              input :aside, :rich_text
            end

            inputs_for :featured do
              cardinality :one
              input :text, :rich_text
              input :intro, :rich_text
            end

            inputs_for :related do
              cardinality :many
              input :text, :rich_text
              input :intro, :rich_text
            end

            inputs_for :custom do
              component MyApp.CustomRows
            end
          end
        end
      end

      form :other do
        tab "Main" do
          fieldset do
            inputs_for :lead do
              cardinality :one
              input :text, :rich_text
              input :intro, :textarea
            end
          end
        end
      end
    end
  end

  test "reports only rich fields the owner escapes, including an omitted named-only field" do
    assert SubformRichText in Brando.Doctor.default_checks()
    result = SubformRichText.evaluate([Owner])
    assert result.status == :warning
    assert result.fix =~ ":rich_text"

    assert Enum.sort(result.items) == [
             "#{inspect(Owner)}.featured.aside",
             "#{inspect(Owner)}.lead.aside",
             "#{inspect(Owner)}.lead.text",
             "#{inspect(Owner)}.related.aside",
             "#{inspect(Owner)}.rows.text"
           ]
  end

  test "a rich input on both the row and owner prints as rich text" do
    assert SubformRichText.evaluate([Brando.RichTextRows.Entry]).status == :ok
  end
end
