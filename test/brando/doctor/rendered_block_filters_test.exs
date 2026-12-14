defmodule Brando.Doctor.RenderedBlockFiltersTest do
  use Brando.ConnCase, async: true

  alias Brando.Content.{Block, Container}
  alias Brando.Doctor.Checks.RenderedBlockFilters
  alias Brando.Doctor.Context
  alias Brando.Factory
  alias Brando.Navigation.Menu
  alias Brando.Villain.Blocks.{HtmlBlock, MediaBlock, SvgBlock, TextBlock}

  @direct "{{ entry.rendered_blocks | raw }}"
  @filtered "{{ entry.rendered_blocks | strip | raw }}"

  test "direct raw, quoted pipes, plain fields, comments and raw sections do not warn" do
    assert RenderedBlockFilters in Brando.Doctor.default_checks()

    Factory.insert(:module,
      code: """
      #{@direct}
      {{ entry.rendered_blocks | replace: "a | raw", "b" }}
      {{ entry.rendered_blocks_at | strip | raw }}
      {{ entry.title | strip | raw }}
      {%- raw -%}#{@filtered}{%- endraw -%}
      {% comment %}#{@filtered}{% endcomment %}
      """
    )

    assert RenderedBlockFilters.run(Context.new()).status == :ok
  end

  test "HEEx expressions produce inert text but literal attributes still run Liquid" do
    Factory.insert(:module, type: :heex, code: ~s(<pre>{@example || "#{@filtered}"}</pre>))
    Factory.insert(:module, type: :heex, code: ~s(<pre title={@example || "#{@filtered}"} />))
    Factory.insert(:module, type: :heex, code: ~s(<.link href="/" title="#{@filtered}">x</.link>))
    literal = Factory.insert(:module, type: :heex, code: ~s(<pre title="#{@filtered}" />))
    binary = Factory.insert(:module, type: :heex, code: ~s(<pre title={"#{@filtered}"} />))
    items = RenderedBlockFilters.run(Context.new()).items
    assert length(items) == 2
    for module <- [literal, binary], do: assert(Enum.any?(items, &(&1 =~ "##{module.id} (rendered_blocks)")))
  end

  test "checks a media ref's SVG template only if SVG is a choice" do
    module = Factory.insert(:module)
    svg = %SvgBlock.Data{code: @filtered}

    for {name, types} <- [{"artwork", ["picture", "svg"]}, {"photo", ["picture"]}] do
      data = %MediaBlock{data: %MediaBlock.Data{available_blocks: types, template_svg: svg}}
      Factory.insert(:ref, module_id: module.id, name: name, data: data)
    end

    assert [item] = RenderedBlockFilters.run(Context.new()).items
    assert item =~ "artwork on module ##{module.id}"
  end

  @tag :tmp_dir
  test "an unreadable template does not hide other templates, including literal Liquid in HEEx", %{tmp_dir: root} do
    Factory.insert(:module, code: "{{ entry.rendered_blocks | strip | raw")
    Factory.insert(:module, type: :heex, code: "<p phx-no-curly-interpolation>#{@filtered}</p>")
    Factory.insert(:module, type: :heex, code: ~s(<%= "#{@filtered}" %>))
    directory = Path.join(root, "priv/modules")
    File.mkdir_p!(directory)
    File.write!(Path.join(directory, "card.tpl"), @filtered)

    File.write!(Path.join(directory, "card.exs"), """
    defmodule Card do
      use Brando.Content.Definition
      uid "card"
      name "Card"
      template_file :liquid, "card.tpl"
      refs do
        ref :logo, :svg do
          config code: "#{@filtered}"
        end
      end
    end
    """)

    result = RenderedBlockFilters.run(Context.new(root: root))
    assert result.status == :warning
    assert length(result.items) == 4
    assert Enum.any?(result.items, &(&1 =~ "could not check" and &1 =~ "module"))
    assert Enum.any?(result.items, &(&1 =~ "module" and &1 =~ "rendered_blocks"))
    assert Enum.any?(result.items, &(&1 =~ "card.exs" and &1 =~ "logo"))
    assert Enum.any?(result.items, &(&1 =~ "card.tpl"))
  end

  test "names active templates and affected fields, including module refs and a fragment's block refs" do
    deleted = DateTime.utc_now(:second)
    gone = Factory.insert(:module, code: @filtered, deleted_at: deleted)
    Factory.insert(:ref, module_id: gone.id, data: %HtmlBlock{data: %HtmlBlock.Data{text: @filtered}})
    Repo.insert!(%Container{name: "Gone", uid: Brando.Utils.generate_uid(), code: @filtered, deleted_at: deleted})
    module = Factory.insert(:module, code: @filtered)
    Factory.insert(:ref, module_id: module.id, name: "markup", data: %HtmlBlock{data: %HtmlBlock.Data{text: @filtered}})
    Factory.insert(:ref, module_id: module.id, name: "plain", data: %TextBlock{data: %TextBlock.Data{text: @filtered}})
    fragment = Factory.insert(:fragment)
    block = Repo.insert!(%Block{type: :module, module_id: module.id, source: Brando.Pages.Fragment.Blocks})
    Repo.insert!(%Brando.Pages.Fragment.Blocks{entry_id: fragment.id, block_id: block.id})
    Factory.insert(:ref, block_id: block.id, name: "icon", data: %SvgBlock{data: %SvgBlock.Data{code: @filtered}})

    Repo.insert!(%Container{
      name: "Frame",
      uid: Brando.Utils.generate_uid(),
      code: """
      {%- if entry -%}
        {{- entry.rendered_notes | replace: "a|b", "|" | strip | raw -}}
        {%- echo entry["rendered_bio_blocks"] | strip | raw -%}
      {%- endif -%}
      """
    })

    Repo.insert!(%Menu{key: "footer", template: @filtered})

    result = RenderedBlockFilters.run(Context.new())
    assert result.status == :warning
    assert result.fix =~ "raw"
    assert result.fix =~ "module"
    assert length(result.items) == 5
    assert Enum.any?(result.items, &(&1 =~ "module" and &1 =~ "##{module.id}" and &1 =~ "rendered_blocks"))
    assert Enum.any?(result.items, &(&1 =~ "Frame" and &1 =~ "rendered_notes" and &1 =~ "rendered_bio_blocks"))
    assert Enum.any?(result.items, &(&1 =~ "footer"))
    assert Enum.any?(result.items, &(&1 =~ "markup" and &1 =~ "module ##{module.id}"))
    assert Enum.any?(result.items, &(&1 =~ "icon" and &1 =~ "block ##{block.id}"))

    fragment |> Ecto.Changeset.change(deleted_at: deleted) |> Repo.update!()
    refute Enum.any?(RenderedBlockFilters.run(Context.new()).items, &(&1 =~ "icon"))
  end
end
