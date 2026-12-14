defmodule Mix.Tasks.Brando.Migrate55TemplateOutputTest do
  # Igniter's formatter puts the project's configuration in the application environment.
  use ExUnit.Case, async: false

  import Igniter.Test, only: [assert_has_warning: 2, assert_unchanged: 2]

  alias Brando.Migrate55Project

  @row """
  defmodule LegacyApp.Projects.Row do
    use Brando.Blueprint,
      application: "LegacyApp", domain: "Projects", schema: "Row", singular: "row", plural: "rows"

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
  """

  @owner """
  defmodule LegacyApp.Projects.Project do
    use Brando.Blueprint,
      application: "LegacyApp", domain: "Projects", schema: "Project", singular: "project", plural: "projects"

    alias LegacyApp.Projects.Row

    relations do
      relation :lead, :has_one, module: Row
      relation :rows, :has_many, module: LegacyApp.Projects.Row
      relation :featured, :belongs_to, module: Row
      relation :related, :many_to_many, module: Row, join_through: "owner_related"
      relation :custom, :has_many, module: Row
      relation :notes, :has_many, module: :blocks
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

            inputs_for :rows, cardinality: :many do
              input :text, :rich_text
              input :aside, :rich_text
              input :intro, :rich_text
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

            inputs_for :custom, component: LegacyApp.MyComponent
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

    def uncompiled, do: this_function_does_not_exist()
  end
  """

  test "compares literal forms across files by the renderer's rule without compiling the app" do
    igniter = Migrate55Project.migrate(@owner, %{"lib/legacy_app/projects/row.ex" => @row})
    warning = Enum.find(igniter.warnings, &String.contains?(&1, "Project.lead.text"))
    assert warning
    assert warning =~ Migrate55Project.blueprint_path()
    assert warning =~ "Project.lead.aside"
    assert warning =~ "Project.featured.aside"
    assert warning =~ "Project.related.aside"
    assert warning =~ ":rich_text"
    refute warning =~ "Project.lead.intro"
    refute warning =~ "Project.lead.caption"
    refute warning =~ "Project.rows."
    refute warning =~ "Project.custom."
    assert_has_warning(igniter, &(&1 =~ "mix brando.doctor" and &1 =~ "database"))
  end

  test "leaves computed input types to the live check" do
    owner = String.replace(@owner, "input :text, :textarea", "input :text, @editor_type")
    igniter = Migrate55Project.migrate(owner, %{"lib/legacy_app/projects/row.ex" => @row})
    assert_has_warning(igniter, &String.contains?(&1, "Project.lead.aside"))
    refute Enum.any?(igniter.warnings, &String.contains?(&1, "Project.lead.text"))
  end

  test "reads literal definitions, refs and external templates and changes none of them" do
    files = %{
      "priv/modules/site/hero.exs" => """
      defmodule Hero do
        use Brando.Content.Definition
        uid "hero"
        name "Hero"
        template_file :liquid, "hero.liquid"
        refs do
          ref :markup, :html do
            default text: "{{ entry.rendered_blocks | strip | raw }}"
          end
          ref :artwork, :media do
            config available_blocks: ["picture", "svg"], template_svg: %{code: "{{ entry.rendered_blocks | strip | raw }}"}
          end
          ref :photo, :media do
            config available_blocks: ["picture"], template_svg: %{code: "{{ entry.rendered_blocks | strip | raw }}"}
          end
          ref :text, :text do
            default text: "{{ ignored.rendered_blocks | strip | raw }}"
          end
        end
      end
      """,
      "priv/modules/site/hero.liquid" => ~S({{- row.rendered_notes | replace: "|", "x" | strip | raw -}}),
      "priv/modules/frame.exs" => """
      defmodule Frame do
        use Brando.Content.Definition
        kind :container
        uid "frame"
        name "Frame"
        template :liquid, "{{ entry.rendered_blocks | strip | raw }}"
      end
      """,
      "priv/modules/direct.liquid" => "{{ entry.rendered_blocks | raw }}",
      "priv/modules/heading.exs" => """
      defmodule Heading do
        use Brando.Content.Definition
        uid "heading"
        name "Heading"
        template_file :heex, "heading.heex"
      end
      """,
      "priv/modules/heading.heex" => ~S(<pre title={"{{ entry.rendered_blocks | strip | raw }}"} />),
      "lib/legacy_app_web/page_html.ex" => """
      defmodule LegacyAppWeb.PageHTML do
        def show(_assigns), do: "{{ entry.rendered_blocks | strip | raw }}"
      end
      """
    }

    igniter = Migrate55Project.migrate(@owner, files)

    warning = Enum.find(igniter.warnings, &String.contains?(&1, "priv/modules/site/hero.liquid"))
    assert warning
    assert warning =~ "rendered_notes"
    assert warning =~ "priv/modules/frame.exs"
    assert warning =~ "priv/modules/heading.heex"
    assert warning =~ "hero.exs"
    assert warning =~ "markup"
    assert warning =~ "raw alone"
    refute warning =~ "direct.liquid"
    refute warning =~ "page_html"
    assert warning =~ "(artwork)"
    refute warning =~ "(photo)"
    refute warning =~ "(text)"
    for path <- Map.keys(files), do: assert_unchanged(igniter, path)
  end
end
