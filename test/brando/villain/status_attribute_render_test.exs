defmodule Brando.Villain.StatusAttributeRenderTest do
  # An entry type whose Blueprint declares `attribute :status, :status`
  # without `trait :status` has a publication status (#4121): the stored
  # render leaves out its drafts as it does a page's, through a link var and
  # through a table row, and live preview shows them.
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.Factory
  alias Brando.Pages
  alias Brando.Pages.Page
  alias Brando.StatusAttributeTest, as: Notices
  alias Brando.StatusAttributeTest.Notice

  @card ~S"""
  {% assign e = card.identifier | get_entry %}
  {% if e %}<div class="card">{{ e.title }}</div>{% else %}<div class="no-card"></div>{% endif %}
  """

  @rows ~S"""
  {% for row in block.table_rows %}{% assign e = row.card.identifier | get_entry %}{% if e %}<div class="card">{{ e.title }}</div>{% else %}<div class="no-card"></div>{% endif %}{% endfor %}
  """

  setup do
    user = Factory.insert(:random_user)
    {:ok, draft} = Notices.create_notice(%{title: "Draft notice", status: :draft}, user)
    {:ok, published} = Notices.create_notice(%{title: "Live notice", status: :published}, user)
    {:ok, user: user, draft: draft, published: published}
  end

  defp create_module(code, vars) do
    {:ok, module} = Brando.Content.create_module(Factory.params_for(:module, %{code: code, vars: vars}), :system)
    module
  end

  defp identifier_id(notice) do
    {:ok, identifier} = Brando.Content.get_identifier(Notice, notice)
    identifier.id
  end

  defp link_var(user, notice),
    do: %Brando.Content.Var{
      type: :link,
      key: "card",
      label: "Card",
      link_type: :identifier,
      identifier_id: identifier_id(notice),
      creator_id: user.id
    }

  defp create_page(user, block) do
    block =
      %Page.Blocks{block: Map.merge(%Brando.Content.Block{source: "Elixir.Brando.Pages.Page.Blocks", refs: []}, block)}
      |> Ecto.Changeset.change()
      |> Map.put(:action, :insert)

    changeset =
      %Page{}
      |> Page.changeset(Factory.params_for(:page, %{title: "Notices", uri: "notices-#{System.unique_integer()}"}), user)
      |> Ecto.Changeset.put_assoc(:entry_blocks, [block])
      |> Map.put(:action, :insert)

    {:ok, page} = Pages.create_page(changeset, user)
    {:ok, _} = Brando.Content.Blocks.render_entry(Page, page.id)
    page
  end

  # A page whose one module block links to `notice`
  defp linking_page(user, notice) do
    module =
      create_module(@card, [%{type: :link, key: "card", label: "Card", link_type: :identifier, creator_id: user.id}])

    create_page(user, %{
      type: :module,
      module_id: module.id,
      uid: Brando.Utils.generate_uid(),
      vars: [link_var(user, notice)]
    })
  end

  # A page whose one module block lists `notices` in its table rows
  defp listing_page(user, notices) do
    module = create_module(@rows, [])

    create_page(user, %{
      type: :module,
      module_id: module.id,
      uid: Brando.Utils.generate_uid(),
      vars: [],
      table_rows:
        notices
        |> Enum.with_index()
        |> Enum.map(fn {notice, i} -> %Brando.Content.TableRow{sequence: i, vars: [link_var(user, notice)]} end)
    })
  end

  defp stored(page), do: Brando.Repo.get(Page, page.id).rendered_blocks

  test "a link var shows the published notice and not the draft", c do
    assert stored(linking_page(c.user, c.published)) =~ ~s(<div class="card">Live notice</div>)

    page = linking_page(c.user, c.draft)
    assert stored(page) =~ ~s(class="no-card")
    refute stored(page) =~ "Draft notice"
  end

  test "an entry list in table rows shows the published notice and not the draft", c do
    page = listing_page(c.user, [c.draft, c.published])

    assert stored(page) =~ ~s(<div class="no-card"></div><div class="card">Live notice</div>)
    refute stored(page) =~ "Draft notice"
  end

  test "live preview shows the draft", c do
    page = linking_page(c.user, c.draft)
    {:ok, entry} = Brando.Query.get_entry(Page, page.id)
    cache_key = "status-attribute-#{System.unique_integer([:positive])}"
    on_exit(fn -> Brando.LivePreview.cleanup_cache(cache_key) end)

    assert Brando.LivePreview.render(Page, entry, cache_key, target: :blocks) =~ ~s(<div class="card">Draft notice</div>)
  end
end
