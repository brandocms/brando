defmodule Brando.PagesTest do
  use ExUnit.Case, async: true
  use Brando.ConnCase

  import Ecto.Query
  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.HTML, only: [raw: 1]
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import Brando.Pages, only: [render_fragment: 2]

  alias Brando.Factory
  alias Brando.Pages

  test "get page in various forms" do
    p1 = Factory.insert(:page, uri: "test/path")

    {:ok, page} = Pages.get_page(%{matches: %{path: ["test", "path"]}})
    assert page.id == p1.id
    assert page.uri == "test/path"

    {:ok, page} = Pages.get_page(%{matches: %{path: "test/path"}})
    assert page.id == p1.id
    assert page.uri == "test/path"

    {:ok, page} = Pages.get_page(%{matches: %{path: "test/path", language: "en"}})
    assert page.id == p1.id
    assert page.uri == "test/path"

    assert {:error, {:page, :not_found}} =
             Pages.get_page(%{matches: %{path: "test/path", language: "no"}})
  end

  test "get_var/2 and has_var?/2 read a page's preloaded vars" do
    page = %Pages.Page{vars: [%Brando.Content.Var{key: "heading", type: :string, value: "Våre verdier"}]}

    assert Pages.get_var(page, "heading") == "Våre verdier"
    assert Pages.get_var(page, "missing") == nil
    assert Pages.has_var?(page, "heading")
    refute Pages.has_var?(page, "missing")
    refute Pages.has_var?(%Pages.Page{vars: []}, "heading")
  end

  test "get_var/2 and has_var?/2 name the missing preload when vars are not loaded" do
    page = Factory.insert(:page, uri: "vars/not-loaded")
    {:ok, page} = Pages.get_page(%{matches: %{id: page.id}})

    message = ~r/page vars are not loaded.*preload: \[:alternate_entries, :vars\]/s

    assert_raise ArgumentError, message, fn -> Pages.get_var(page, "heading") end
    assert_raise ArgumentError, message, fn -> Pages.has_var?(page, "heading") end
  end

  test "page parent options load only the matching roots and the fields their identifiers need" do
    section = Factory.insert(:page, title: "News & events", status: :draft, has_url: false)
    norsk = Factory.insert(:page, language: :no, title: "Om oss", status: :pending)
    Factory.insert(:page, parent_id: section.id)
    Factory.insert(:page, deleted_at: DateTime.utc_now(:second))

    capture_page_queries()

    for page <- [section, norsk] do
      assert [%Pages.Page{} = option] = parent_options(%Pages.Page{language: page.language})
      assert_received {:page_query, columns, 1}
      assert Enum.sort(columns) == ~w(has_url id language status title updated_at uri)
      assert Pages.Page.__identifier__(option, skip_cover: true) == Pages.Page.__identifier__(page, skip_cover: true)
    end
  end

  test "page parent options exclude self and match all languages only for nil" do
    page = Factory.insert(:page)
    peer = Factory.insert(:page)
    norsk = Factory.insert(:page, language: :no)

    assert Enum.map(parent_options(page), & &1.id) == [peer.id]
    assert MapSet.new(parent_options(%{page | language: nil}), & &1.id) == MapSet.new([peer.id, norsk.id])
    assert parent_options(%Pages.Page{language: "en"}) == []
    assert parent_options(%Pages.Page{language: :unknown}) == []
  end

  defp parent_options(page) do
    form = page |> Ecto.Changeset.change() |> Phoenix.Component.to_form()
    Pages.Page.get_parents(form, [])
  end

  test "fragment parent options read only the page id, language and title" do
    published = Factory.insert(:page, title: "News & events", language: :en)
    draft = Factory.insert(:page, title: "Om oss", language: :no, status: :draft)
    pending = Factory.insert(:page, title: "Contact", status: :pending)
    disabled = Factory.insert(:page, title: "Archive", status: :disabled)
    Factory.insert(:page, deleted_at: DateTime.utc_now(:second))

    capture_page_queries()

    options = Pages.Fragment.get_pages(nil, [])
    assert_received {:page_query, columns, _}
    assert Enum.sort(columns) == ~w(id language title)

    assert Enum.sort_by(options, & &1.label) == [
             %{value: to_string(disabled.id), label: "[EN] Archive"},
             %{value: to_string(pending.id), label: "[EN] Contact"},
             %{value: to_string(published.id), label: "[EN] News & events"},
             %{value: to_string(draft.id), label: "[NO] Om oss"}
           ]
  end

  defp capture_page_queries do
    handler = make_ref()
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(handler, event, &__MODULE__.capture_page_query/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def capture_page_query(_, _, %{source: "pages", result: {:ok, result}}, test) when self() == test,
    do: send(test, {:page_query, result.columns, result.num_rows})

  def capture_page_query(_, _, _, _), do: :ok

  test "get_fragment" do
    pf1 = Factory.insert(:fragment, key: "frag")
    {:ok, pf2} = Pages.get_fragment(%{matches: %{key: "frag"}})
    assert pf1.id == pf2.id

    {:ok, pf2} = Pages.get_fragment(pf1.id)
    assert pf1.id == pf2.id
  end

  test "get_fragments" do
    _pf1 = Factory.insert(:fragment, key: "frag1", parent_key: "parent")
    _pf2 = Factory.insert(:fragment, key: "frag2", parent_key: "parent")
    _pf3 = Factory.insert(:fragment, key: "frag3", parent_key: "parent")

    {:ok, frag_map} = Pages.get_fragments(%{filter: %{parent_key: "parent"}})

    f1 = Map.get(frag_map, "frag1")
    assert f1.key == "frag1"

    f2 = Map.get(frag_map, "frag2")
    assert f2.key == "frag2"
  end

  test "get_fragment from %Page{}" do
    p = Factory.insert(:page)

    _pf1 = Factory.insert(:fragment, key: "frag1", parent_key: "parent", page_id: p.id)
    _pf2 = Factory.insert(:fragment, key: "frag2", parent_key: "parent", page_id: p.id)
    _pf3 = Factory.insert(:fragment, key: "frag3", parent_key: "parent", page_id: p.id)

    {:ok, page} = Pages.get_page(%{matches: %{id: p.id}})
    frag = Pages.get_fragment(page, "frag1")
    assert frag.key == "frag1"
  end

  test "list_fragments" do
    _pf1 = Factory.insert(:fragment, key: "frag1", parent_key: "parent")

    _pf2 =
      Factory.insert(:fragment,
        key: "frag2",
        parent_key: "parent",
        deleted_at: DateTime.utc_now()
      )

    _pf3 = Factory.insert(:fragment, key: "frag3", parent_key: "parent")

    {:ok, fragments} = Pages.list_fragments(%{filter: %{parent_key: "parent"}})
    assert Enum.count(fragments) == 2

    {:ok, fragments} = Pages.list_fragments(%{filter: %{parent_key: "parent", language: "no"}})

    assert Enum.empty?(fragments)
  end

  test "list_fragments_translations" do
    _pf1 = Factory.insert(:fragment, key: "frag1", parent_key: "parent", sequence: 0)
    _pf2 = Factory.insert(:fragment, key: "frag2", parent_key: "parent", sequence: 3)
    _pf3 = Factory.insert(:fragment, key: "frag3", parent_key: "parent", sequence: 6)

    _pf4 =
      Factory.insert(:fragment,
        key: "frag1",
        parent_key: "parent",
        language: "no",
        sequence: 1
      )

    _pf5 =
      Factory.insert(:fragment,
        key: "frag2",
        parent_key: "parent",
        language: "no",
        sequence: 4
      )

    _pf6 =
      Factory.insert(:fragment,
        key: "frag3",
        parent_key: "parent",
        language: "no",
        sequence: 7
      )

    {:ok, frags} = Pages.list_fragments_translations("parent")

    assert Map.keys(frags) == ["frag1", "frag2", "frag3"]

    frag_tree = Enum.map(frags, fn {k, v} -> {k, Enum.map(v, & &1.language)} end)

    assert frag_tree == [
             {"frag1", [:en, :no]},
             {"frag2", [:en, :no]},
             {"frag3", [:en, :no]}
           ]

    {:ok, frags} = Pages.list_fragments_translations("parent", exclude_language: "en")

    frag_tree = Enum.map(frags, fn {k, v} -> {k, Enum.map(v, & &1.language)} end)

    assert frag_tree == [
             {"frag1", [:no]},
             {"frag2", [:no]},
             {"frag3", [:no]}
           ]
  end

  test "get_fragments/2" do
    _pf1 = Factory.insert(:fragment, key: "frag1", parent_key: "parent", language: "no")
    _pf2 = Factory.insert(:fragment, key: "frag2", parent_key: "parent", language: "no")
    _pf3 = Factory.insert(:fragment, key: "frag3", parent_key: "parent", language: "no")

    {:ok, frags} = Pages.get_fragments(%{filter: %{parent_key: "parent", language: "no"}})
    assert Map.keys(frags) == ["frag1", "frag2", "frag3"]

    {:ok, frags} = Pages.get_fragments(%{filter: %{parent_key: "parent", language: "en"}})
    assert frags == %{}
  end

  test "update_fragment" do
    u1 = Factory.insert(:random_user)
    pf1 = Factory.insert(:fragment, key: "frag1", parent_key: "parent", language: "no")
    {:ok, pf2} = Pages.update_fragment(pf1.id, %{key: "frag2"}, u1)
    assert pf2.key == "frag2"
    refute pf1.key == pf2.key
  end

  test "delete_fragment" do
    pf1 = Factory.insert(:fragment, key: "frag1", parent_key: "parent", language: "no")
    {:ok, pf2} = Pages.delete_fragment(pf1.id)
    refute pf2.deleted_at == nil
  end

  @tag :capture_log
  test "fetch_fragment non existing" do
    assert Pages.fetch_fragment("non_existing") |> Phoenix.HTML.safe_to_string() == ""
  end

  test "fetch_fragment" do
    _pf1 =
      Factory.insert(:fragment,
        key: "frag1",
        parent_key: "parent",
        language: "no",
        rendered_blocks: "hello!"
      )

    assert Pages.fetch_fragment("frag1", "no") |> Phoenix.HTML.safe_to_string() == "hello!"
  end

  test "render_fragment" do
    pf1 =
      Factory.insert(:fragment,
        key: "frag1",
        parent_key: "parent",
        language: "no",
        rendered_blocks: "hello!"
      )

    assert Pages.render_fragment(pf1) |> Phoenix.HTML.safe_to_string() == "hello!"
  end

  test "render_fragment map of fragments" do
    _pf1 =
      Factory.insert(:fragment,
        key: "frag1",
        parent_key: "parent",
        language: "no",
        rendered_blocks: "fragment content!"
      )

    _pf2 =
      Factory.insert(:fragment,
        key: "frag2",
        parent_key: "parent",
        language: "no",
        rendered_blocks: "fragment content! 2"
      )

    _pf3 =
      Factory.insert(:fragment,
        key: "frag3",
        parent_key: "parent",
        language: "no",
        rendered_blocks: "fragment content! 3"
      )

    frags = Pages.get_fragments("parent", "no")

    assert Pages.render_fragment(frags, "non_existing") |> Phoenix.HTML.safe_to_string() == ""

    assert Pages.render_fragment(frags, "frag1") |> Phoenix.HTML.safe_to_string() ==
             "fragment content!"
  end

  @tag :capture_log
  test "render_fragment parent_key + key" do
    _pf1 =
      Factory.insert(:fragment,
        key: "frag1",
        parent_key: "parent",
        language: "no",
        rendered_blocks: "fragment content!"
      )

    _pf2 =
      Factory.insert(:fragment,
        key: "frag2",
        parent_key: "parent",
        language: "no",
        rendered_blocks: "fragment content! 2"
      )

    _pf3 =
      Factory.insert(:fragment,
        key: "frag3",
        parent_key: "parent",
        language: "no",
        rendered_blocks: "fragment content! 3"
      )

    assert Pages.render_fragment("parent", "non_existing") |> Phoenix.HTML.safe_to_string() == ""

    assert Pages.render_fragment("parent", "frag1") |> Phoenix.HTML.safe_to_string() ==
             "fragment content!"
  end

  test "an unpublished fragment keeps its key in get_fragments and renders nothing" do
    for status <- [:draft, :pending, :disabled, nil] do
      Factory.insert(:fragment, parent_key: "partials", key: "footer", status: status, rendered_blocks: "Draft")
      Factory.insert(:fragment, parent_key: "partials", key: "header", rendered_blocks: "Published")

      {:ok, partials} = Pages.get_fragments(%{filter: %{parent_key: "partials", language: "en"}})
      assert Map.keys(partials) |> Enum.sort() == ["footer", "header"]
      assert partials["header"].rendered_blocks == "Published"

      by_language = Pages.get_fragments("partials", "en")
      assert Map.keys(by_language) |> Enum.sort() == ["footer", "header"]

      # Asked for explicitly, as an admin screen might.
      {:ok, all} = Pages.get_fragments(%{filter: %{parent_key: "partials", language: "en"}, status: :all})
      assert all["footer"].rendered_blocks == "Draft"

      # The old guide's explicit status: :published is the default.
      {:ok, published} = Pages.get_fragments(%{filter: %{parent_key: "partials", language: "en"}, status: :published})
      assert Map.keys(published) |> Enum.sort() == ["footer", "header"]
      assert published["footer"].rendered_blocks == nil
      assert published["header"].rendered_blocks == "Published"

      # Each way a template reads a partial, from either map.
      for map <- [partials, by_language] do
        assigns = %{partials: map}

        html =
          rendered_to_string(~H"""
          <footer>
            {raw(@partials["footer"].rendered_blocks)}{@partials["footer"].rendered_blocks}<Brando.HTML.fragment fragment={
              @partials["footer"]
            } />{@partials["footer"]}{render_fragment(@partials, "footer")}
          </footer>
          """)

        assert String.replace(html, ~r/\s/, "") == "<footer></footer>"
      end

      draft = Brando.Repo.get_by!(Pages.Fragment, key: "footer")

      for rendered <- [
            Pages.render_fragment(draft),
            Pages.render_fragment("partials", "footer", "en"),
            Pages.fetch_fragment("footer", "en"),
            Phoenix.HTML.html_escape(draft)
          ] do
        assert Phoenix.HTML.safe_to_string(rendered) == ""
      end

      Brando.Repo.delete_all(Brando.Pages.Fragment)
    end
  end

  test "get_fragments with a :select blanks an unpublished fragment whichever form the select takes" do
    Factory.insert(:fragment, parent_key: "partials", key: "footer", status: :draft, rendered_blocks: "Draft")
    Factory.insert(:fragment, parent_key: "partials", key: "header", rendered_blocks: "Published")

    for select <- [
          {:map, [:key, :rendered_blocks]},
          [:key, :rendered_blocks],
          {:struct, [:id, :key, :rendered_blocks]}
        ] do
      {:ok, partials} =
        Pages.get_fragments(%{filter: %{parent_key: "partials", language: "en"}, select: select})

      assert Map.keys(partials) |> Enum.sort() == ["footer", "header"]
      assert partials["footer"].rendered_blocks == nil
      assert partials["header"].rendered_blocks == "Published"
    end
  end

  test "the fragment component renders nothing for an unpublished fragment, in frontend edit mode too" do
    page = Factory.insert(:page)
    draft = Factory.insert(:fragment, page_id: page.id, key: "footer", status: :draft, rendered_blocks: "Draft")
    published = Factory.insert(:fragment, page_id: page.id, key: "header", rendered_blocks: "Published")

    # A template rendering a fragment it fetched from the page.
    for fragment <- [Pages.get_fragment(page, "footer"), draft] do
      assigns = %{fragment: fragment}
      assert rendered_to_string(~H"<Brando.HTML.fragment fragment={@fragment} />") == ""

      assert Brando.FrontendEdit.with_active(fn ->
               rendered_to_string(~H"<Brando.HTML.fragment fragment={@fragment} />")
             end) == ""
    end

    assigns = %{fragment: published}
    assert rendered_to_string(~H"<Brando.HTML.fragment fragment={@fragment} />") == "Published"

    # A key missing from a partials map renders nothing, as an absent fragment.
    assigns = %{partials: %{}}
    assert rendered_to_string(~H'<Brando.HTML.fragment fragment={@partials["footer"]} />') == ""
  end

  describe "as :system" do
    test "creates a page and a fragment with the creator named separately" do
      user = Factory.insert(:random_user)
      params = %{title: "Setup", uri: "setup", language: "en", template: "default.html", status: :published}

      assert {:ok, page} = Pages.create_page(params, :system, creator: user)
      assert page.creator_id == user.id
      # Written as the system, so nobody edited it
      assert is_nil(page.updated_by_id)

      assert {:ok, fragment} =
               Pages.create_fragment(
                 %{title: "Footer", key: "footer", parent_key: "setup", language: "en", status: :published},
                 :system,
                 creator: user.id
               )

      assert fragment.creator_id == user.id
    end

    test "without a creator, a page is refused on its creator" do
      params = %{title: "Setup", uri: "setup", language: "en", template: "default.html", status: :published}

      assert {:error, changeset} = Pages.create_page(params, :system)
      assert {"can't be blank", _} = changeset.errors[:creator_id]
    end

    test "updates and duplicates a page, keeping its creator" do
      user = Factory.insert(:random_user)
      params = %{title: "Setup", uri: "setup", language: "en", template: "default.html", status: :published}
      {:ok, page} = Pages.create_page(params, :system, creator: user)

      assert {:ok, updated} = Pages.update_page(page.id, %{title: "Set up"}, :system)
      assert {updated.title, updated.creator_id, updated.updated_by_id} == {"Set up", user.id, nil}

      assert {:ok, copy} = Pages.duplicate_page(page.id, :system)
      refute copy.id == page.id
      assert copy.creator_id == user.id
    end
  end

  test "breadcrumbs are computed on create and update" do
    user = Factory.insert(:random_user)

    {:ok, homepage} =
      Pages.create_page(
        %{
          title: "Home",
          uri: "home-#{System.unique_integer([:positive])}",
          language: "en",
          template: "default.html",
          is_homepage: true,
          status: :published
        },
        user
      )

    # Homepage gets empty breadcrumbs (no useful single-item breadcrumb)
    assert homepage.breadcrumbs == []

    app_name = Brando.config(:app_name)
    about = "about-#{System.unique_integer([:positive])}"

    {:ok, parent} =
      Pages.create_page(
        %{title: "About", uri: about, language: "en", template: "default.html", status: :published},
        user
      )

    assert parent.breadcrumbs == [
             %{"title" => app_name, "uri" => "/"},
             %{"title" => "About", "uri" => "/#{about}"}
           ]

    {:ok, child} =
      Pages.create_page(
        %{
          title: "Team",
          uri: "#{about}/team",
          language: "en",
          template: "default.html",
          parent_id: parent.id,
          status: :published
        },
        user
      )

    assert child.breadcrumbs == [
             %{"title" => app_name, "uri" => "/"},
             %{"title" => "About", "uri" => "/#{about}"},
             %{"title" => "Team", "uri" => "/#{about}/team"}
           ]

    # Update parent title — child breadcrumbs should cascade
    {:ok, updated_parent} = Pages.update_page(parent, %{title: "About Us"}, user)

    assert updated_parent.breadcrumbs == [
             %{"title" => app_name, "uri" => "/"},
             %{"title" => "About Us", "uri" => "/#{about}"}
           ]

    {:ok, updated_child} = Pages.get_page(%{matches: %{id: child.id}})

    assert updated_child.breadcrumbs == [
             %{"title" => app_name, "uri" => "/"},
             %{"title" => "About Us", "uri" => "/#{about}"},
             %{"title" => "Team", "uri" => "/#{about}/team"}
           ]
  end

  test "duplicate_page duplicates fragments and child pages with their blocks and vars" do
    user = Factory.insert(:random_user)

    module_params =
      Factory.params_for(:module, %{
        name: "test_module",
        namespace: "test",
        code: "<div>{{ test_var }}</div>",
        refs: [],
        vars: []
      })

    {:ok, module} = Brando.Content.create_module(module_params, user)

    # Helper to create a block with vars and refs
    create_page_block_with_vars = fn ->
      %Brando.Pages.Page.Blocks{
        block: %Brando.Content.Block{
          type: :module,
          source: "Elixir.Brando.Pages.Page.Blocks",
          module_id: module.id,
          uid: Brando.Utils.generate_uid(),
          refs: [
            %Brando.Content.Ref{
              name: "test_ref",
              description: "A test ref",
              uid: Brando.Utils.generate_uid(),
              data: %Brando.Villain.Blocks.TextBlock{
                type: "text",
                data: %Brando.Villain.Blocks.TextBlock.Data{text: "Hello from ref"}
              },
              sequence: 0
            }
          ],
          vars: [
            %Brando.Content.Var{
              type: :text,
              label: "Test Var",
              key: "test_var",
              value: "test value",
              creator: user
            }
          ]
        }
      }
      |> Ecto.Changeset.change()
      |> Map.put(:action, :insert)
    end

    create_fragment_block_with_vars = fn ->
      %Brando.Pages.Fragment.Blocks{
        block: %Brando.Content.Block{
          type: :module,
          source: "Elixir.Brando.Pages.Fragment.Blocks",
          module_id: module.id,
          uid: Brando.Utils.generate_uid(),
          refs: [
            %Brando.Content.Ref{
              name: "fragment_ref",
              description: "A fragment ref",
              uid: Brando.Utils.generate_uid(),
              data: %Brando.Villain.Blocks.TextBlock{
                type: "text",
                data: %Brando.Villain.Blocks.TextBlock.Data{text: "Hello from fragment ref"}
              },
              sequence: 0
            }
          ],
          vars: [
            %Brando.Content.Var{
              type: :text,
              label: "Test Var",
              key: "test_var",
              value: "test value",
              creator: user
            }
          ]
        }
      }
      |> Ecto.Changeset.change()
      |> Map.put(:action, :insert)
    end

    # Create parent page with blocks
    page_params = Factory.params_for(:page, %{title: "Parent Page", uri: "parent-page"})

    page_cs =
      %Brando.Pages.Page{}
      |> Brando.Pages.Page.changeset(page_params, user)
      |> Ecto.Changeset.put_assoc(:entry_blocks, [
        create_page_block_with_vars.()
      ])
      |> Ecto.Changeset.put_assoc(:vars, [
        %Brando.Content.Var{
          type: :text,
          label: "Page Var",
          key: "page_var",
          value: "page var value",
          creator: user
        }
      ])
      |> Map.put(:action, :insert)

    {:ok, parent_page} = Pages.create_page(page_cs, user)

    # Create fragments for the parent page
    fragment_params =
      Factory.params_for(:fragment, %{
        parent_key: "parent_page",
        key: "header",
        page_id: parent_page.id
      })

    fragment_cs =
      %Brando.Pages.Fragment{}
      |> Brando.Pages.Fragment.changeset(fragment_params, user)
      |> Ecto.Changeset.put_assoc(:entry_blocks, [
        create_fragment_block_with_vars.()
      ])
      |> Map.put(:action, :insert)

    {:ok, _fragment} = Pages.create_fragment(fragment_cs, user)

    # Create child page with blocks
    child_page_params =
      Factory.params_for(:page, %{
        title: "Child Page",
        uri: "child-page",
        parent_id: parent_page.id
      })

    child_page_cs =
      %Brando.Pages.Page{}
      |> Brando.Pages.Page.changeset(child_page_params, user)
      |> Ecto.Changeset.put_assoc(:entry_blocks, [
        create_page_block_with_vars.()
      ])
      |> Ecto.Changeset.put_assoc(:vars, [
        %Brando.Content.Var{
          type: :text,
          label: "Child Var",
          key: "child_var",
          value: "child var value",
          creator: user
        }
      ])
      |> Map.put(:action, :insert)

    {:ok, _child_page} = Pages.create_page(child_page_cs, user)

    # Duplicate the parent page
    {:ok, duplicated_page} = Pages.duplicate_page(parent_page.id, user)

    # Reload the duplicated page with all associations
    {:ok, duplicated_page} =
      Pages.get_page(%{
        matches: %{id: duplicated_page.id},
        preload: [
          :vars,
          entry_blocks: [block: [:vars, :refs]],
          fragments:
            from(f in Brando.Pages.Fragment,
              where: is_nil(f.deleted_at),
              order_by: [asc: f.sequence, asc: f.key],
              preload: [entry_blocks: [block: [:vars, :refs]]]
            ),
          children: [:vars, entry_blocks: [block: [:vars, :refs]]]
        ]
      })

    # Reload original page to ensure it still has its associations
    {:ok, original_page} =
      Pages.get_page(%{
        matches: %{id: parent_page.id},
        preload: [
          :vars,
          entry_blocks: [block: [:vars, :refs]],
          fragments:
            from(f in Brando.Pages.Fragment,
              where: is_nil(f.deleted_at),
              order_by: [asc: f.sequence, asc: f.key],
              preload: [entry_blocks: [block: [:vars, :refs]]]
            ),
          children: [:vars, entry_blocks: [block: [:vars, :refs]]]
        ]
      })

    # Assert duplicated page has different ID
    refute duplicated_page.id == parent_page.id

    # Assert page blocks are duplicated
    assert length(duplicated_page.entry_blocks) == 1
    duplicated_page_block = hd(duplicated_page.entry_blocks)
    original_page_block = hd(original_page.entry_blocks)
    refute duplicated_page_block.id == original_page_block.id
    refute duplicated_page_block.block.id == original_page_block.block.id

    # Assert page block vars are duplicated
    assert length(duplicated_page_block.block.vars) == 1
    duplicated_page_block_var = hd(duplicated_page_block.block.vars)
    original_page_block_var = hd(original_page_block.block.vars)
    refute duplicated_page_block_var.id == original_page_block_var.id
    assert duplicated_page_block_var.value == original_page_block_var.value

    # Assert page block refs are duplicated
    assert length(duplicated_page_block.block.refs) == 1
    duplicated_page_block_ref = hd(duplicated_page_block.block.refs)
    original_page_block_ref = hd(original_page_block.block.refs)
    refute duplicated_page_block_ref.id == original_page_block_ref.id
    refute duplicated_page_block_ref.uid == original_page_block_ref.uid
    assert duplicated_page_block_ref.name == original_page_block_ref.name

    # Assert page vars are duplicated
    assert length(duplicated_page.vars) == 1
    duplicated_page_var = hd(duplicated_page.vars)
    original_page_var = hd(original_page.vars)
    refute duplicated_page_var.id == original_page_var.id
    assert duplicated_page_var.value == original_page_var.value

    # Debug: Check if fragments were created correctly
    {:ok, all_fragments} = Pages.list_fragments(%{})

    fragments_for_original = Enum.filter(all_fragments, &(&1.page_id == original_page.id))
    _fragments_for_duplicated = Enum.filter(all_fragments, &(&1.page_id == duplicated_page.id))

    # Assert fragments are duplicated (not moved!)
    # Currently this will fail because fragments are being MOVED, not duplicated
    assert length(fragments_for_original) == 1,
           "Original page should still have its fragment, but fragment was moved. Fragment page_id: #{inspect(hd(all_fragments).page_id)}, Expected: #{original_page.id}"

    assert length(duplicated_page.fragments) == 1
    assert length(original_page.fragments) == 1

    duplicated_fragment = hd(duplicated_page.fragments)
    original_fragment = hd(original_page.fragments)

    refute duplicated_fragment.id == original_fragment.id
    assert duplicated_fragment.page_id == duplicated_page.id
    assert original_fragment.page_id == original_page.id
    assert duplicated_fragment.key == original_fragment.key

    # Assert fragment blocks are duplicated
    assert length(duplicated_fragment.entry_blocks) == 1
    duplicated_fragment_block = hd(duplicated_fragment.entry_blocks)
    original_fragment_block = hd(original_fragment.entry_blocks)
    refute duplicated_fragment_block.id == original_fragment_block.id
    refute duplicated_fragment_block.block.id == original_fragment_block.block.id

    # Assert fragment block vars are duplicated
    assert length(duplicated_fragment_block.block.vars) == 1

    # Assert child pages are duplicated
    assert length(duplicated_page.children) == 1
    assert length(original_page.children) == 1

    duplicated_child = hd(duplicated_page.children)
    original_child = hd(original_page.children)

    refute duplicated_child.id == original_child.id
    assert duplicated_child.parent_id == duplicated_page.id
    assert original_child.parent_id == original_page.id
    # Child title is marked as a copy to distinguish it
    assert duplicated_child.title == "#{original_child.title} (copy)"

    # Assert child page blocks are duplicated
    assert length(duplicated_child.entry_blocks) == 1
    duplicated_child_block = hd(duplicated_child.entry_blocks)
    original_child_block = hd(original_child.entry_blocks)
    refute duplicated_child_block.id == original_child_block.id
    refute duplicated_child_block.block.id == original_child_block.block.id

    # Assert child page block vars are duplicated
    assert length(duplicated_child_block.block.vars) == 1

    # Assert child page vars are duplicated
    assert length(duplicated_child.vars) == 1
    duplicated_child_var = hd(duplicated_child.vars)
    original_child_var = hd(original_child.vars)
    refute duplicated_child_var.id == original_child_var.id
    assert duplicated_child_var.value == original_child_var.value
  end

  test "duplicate_page gives the copy's fragments and child pages galleries of their own" do
    user = Factory.insert(:random_user)
    {:ok, module} = Brando.Content.create_module(Factory.params_for(:module, %{code: "gallery"}), user)
    image = Factory.insert(:image)

    new_gallery = fn ->
      gallery = Factory.insert(:gallery, config_target: "ref:gallery")
      Factory.insert(:gallery_object, gallery_id: gallery.id, image_id: image.id, sequence: 0, creator_id: user.id)
      gallery
    end

    gallery_ref = fn name, gallery ->
      %Brando.Content.Ref{
        name: name,
        uid: Brando.Utils.generate_uid(),
        gallery_id: gallery.id,
        data: %Brando.Villain.Blocks.GalleryBlock{type: "gallery", data: %Brando.Villain.Blocks.GalleryBlock.Data{}}
      }
    end

    gallery_var = fn gallery ->
      %Brando.Content.Var{type: :gallery, label: "Gallery", key: "gallery", gallery_id: gallery.id, creator_id: user.id}
    end

    # A container whose child module block holds the galleries
    container = fn source, refs, vars ->
      %Brando.Content.Block{
        type: :container,
        source: source,
        uid: Brando.Utils.generate_uid(),
        creator_id: user.id,
        children: [
          %Brando.Content.Block{
            type: :module,
            source: source,
            module_id: module.id,
            uid: Brando.Utils.generate_uid(),
            creator_id: user.id,
            refs: refs,
            vars: vars
          }
        ]
      }
    end

    page = Factory.insert(:page, title: "Parent", uri: "gallery-parent", creator: user)
    child = Factory.insert(:page, title: "Child", uri: "gallery-child", parent_id: page.id, creator: user)
    fragment = Factory.insert(:fragment, parent_key: "gallery-parent", key: "header", page_id: page.id)

    shared = new_gallery.()
    fragment_var_gallery = new_gallery.()
    child_ref_gallery = new_gallery.()
    child_var_gallery = new_gallery.()

    # Two refs in the original's fragment share one gallery
    Brando.Repo.insert!(%Brando.Pages.Fragment.Blocks{
      entry_id: fragment.id,
      sequence: 0,
      block:
        container.(
          "Elixir.Brando.Pages.Fragment.Blocks",
          [gallery_ref.("one", shared), gallery_ref.("two", shared)],
          [gallery_var.(fragment_var_gallery)]
        )
    })

    Brando.Repo.insert!(%Brando.Pages.Page.Blocks{
      entry_id: child.id,
      sequence: 0,
      block:
        container.(
          "Elixir.Brando.Pages.Page.Blocks",
          [gallery_ref.("one", child_ref_gallery)],
          [gallery_var.(child_var_gallery)]
        )
    })

    originals = [shared.id, fragment_var_gallery.id, child_ref_gallery.id, child_var_gallery.id]

    assert {:ok, copy} = Pages.duplicate_page(page.id, user)

    copy =
      Brando.Repo.preload(copy,
        fragments: [entry_blocks: [block: [children: [:refs, :vars]]]],
        children: [entry_blocks: [block: [children: [:refs, :vars]]]]
      )

    [%{entry_blocks: [%{block: %{children: [fragment_block]}}]}] = copy.fragments
    [%{entry_blocks: [%{block: %{children: [child_block]}}]}] = copy.children

    [ref_one, ref_two] = Enum.sort_by(fragment_block.refs, & &1.name)
    [fragment_var] = fragment_block.vars
    [child_ref] = child_block.refs
    [child_var] = child_block.vars

    copied = [ref_one.gallery_id, fragment_var.gallery_id, child_ref.gallery_id, child_var.gallery_id]

    assert Enum.all?(copied, & &1)
    assert MapSet.disjoint?(MapSet.new(copied), MapSet.new(originals))
    # Four galleries in the original are four in the copy
    assert copied |> Enum.uniq() |> length() == 4
    # The copy's two refs keep sharing one gallery, as the original's do
    assert ref_two.gallery_id == ref_one.gallery_id

    # Each copy has the original's pictures
    for id <- copied do
      assert [%{image_id: image_id}] =
               Brando.Repo.all(from(o in Brando.Galleries.GalleryObject, where: o.gallery_id == ^id))

      assert image_id == image.id
    end

    # Changing a copy's gallery leaves the original's alone
    Brando.Repo.delete_all(from(o in Brando.Galleries.GalleryObject, where: o.gallery_id in ^copied))

    assert Brando.Repo.aggregate(
             from(o in Brando.Galleries.GalleryObject, where: o.gallery_id in ^originals),
             :count
           ) == 4
  end
end
