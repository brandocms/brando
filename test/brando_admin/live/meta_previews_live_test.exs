defmodule BrandoAdmin.MetaPreviewsLiveTest do
  # The Previews tab in an entry's Meta drawer: cards that follow the form,
  # and the Markdown version read from the saved entry when the tab opens.
  # Not async: it updates the seeded identity or SEO rows, which every test's
  # sandbox shares: two tests that update one at once wait on its lock, or deadlock
  use Brando.LiveCase, async: false

  alias Brando.Utils

  setup do
    preserve_cache(:seo)
    Brando.Cache.SEO.set()
    :ok
  end

  defp page_with_text! do
    user = Factory.insert(:random_user)

    {:ok, module} =
      Brando.Content.create_module(
        Factory.params_for(:module, %{
          code: ~s(<div>{% ref refs.text %}</div>),
          refs: [
            %{name: "text", description: nil, uid: Utils.generate_uid(), data: %{type: "text", data: %{text: "x"}}}
          ],
          vars: []
        }),
        user
      )

    text = %Brando.Villain.Blocks.TextBlock{
      data: %Brando.Villain.Blocks.TextBlock.Data{text: "<p>Reopened in <em>2025</em>.</p>", type: :paragraph}
    }

    block = %Brando.Content.Block{
      type: :module,
      active: true,
      source: Brando.Pages.Page.Blocks,
      module_id: module.id,
      uid: Utils.generate_uid(),
      creator_id: user.id,
      refs: [%Brando.Content.Ref{name: "text", uid: Utils.generate_uid(), data: text}]
    }

    Factory.insert(:page,
      title: "Example Hotel",
      uri: "example-hotel",
      meta_description: "A hotel in the old bathhouse.",
      creator: user,
      entry_blocks: [%Brando.Pages.Page.Blocks{sequence: 0, block: block}]
    )
  end

  test "the cards follow the form and the Markdown version follows the save", %{conn: conn} do
    page = page_with_text!()
    {:ok, view, _html} = live(conn, "/admin/pages/update/#{page.id}")
    render_async(view)

    previews = "[id$='-meta-drawer-previews']"
    assert has_element?(view, "[data-testid=meta-tab-previews]")
    assert view |> element("#{previews} [data-testid=meta-preview-search]") |> render() =~ "A hotel in the old bathhouse."

    view
    |> form("#page_form_form", %{"page" => %{"meta_title" => "Example Hotel, reopened"}})
    |> render_change()

    assert view |> element("#{previews} [data-testid=meta-preview-open-graph]") |> render() =~
             "Example Hotel, reopened"

    assert view |> element("#{previews} [data-testid=meta-preview-x]") |> render() =~ "Example Hotel, reopened"

    # Nothing is read until the tab opens.
    assert view |> element("#{previews} [data-testid=meta-preview-markdown]") |> render() =~ "role=\"status\""

    view |> with_target(previews) |> render_hook("load", %{})

    markdown = view |> element("#{previews} [data-testid=meta-preview-markdown]") |> render()
    assert markdown =~ "/example-hotel.md"
    assert markdown =~ "# Example Hotel"
    assert markdown =~ "Reopened in *2025*."
  end

  test "a page without its own image shows the identity's custom og:image", %{conn: conn} do
    preserve_cache(:identity)
    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
    url = "https://cdn.example.com/share.jpg"
    {:ok, _} = Brando.Sites.update_identity(identity, %{metas: [%{key: "og:image", value: url}]}, :system)

    page = Factory.insert(:page, title: "Example Hotel", uri: "example-hotel", language: :en)
    {:ok, view, _html} = live(conn, "/admin/pages/update/#{page.id}")

    previews = "[id$='-meta-drawer-previews']"
    assert has_element?(view, "#{previews} [data-testid=meta-preview-open-graph] img[src='#{url}']")
    assert has_element?(view, "#{previews} [data-testid=meta-preview-x] img[src='#{url}']")
  end

  test "the X card shows the identity's custom twitter:title and twitter:image", %{conn: conn} do
    preserve_cache(:identity)
    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
    og = "https://cdn.example.com/og.jpg"
    x = "https://cdn.example.com/x.jpg"

    metas = [
      %{key: "og:image", value: og},
      %{key: "twitter:title", value: "Example Hotel on X"},
      %{key: "twitter:image", value: x}
    ]

    {:ok, _} = Brando.Sites.update_identity(identity, %{metas: metas}, :system)

    page = Factory.insert(:page, title: "Example Hotel", uri: "example-hotel", language: :en)
    {:ok, view, _html} = live(conn, "/admin/pages/update/#{page.id}")

    previews = "[id$='-meta-drawer-previews']"
    assert has_element?(view, "#{previews} [data-testid=meta-preview-open-graph] img[src='#{og}']")
    assert has_element?(view, "#{previews} [data-testid=meta-preview-x] img[src='#{x}']")
    assert has_element?(view, "#{previews} [data-testid=meta-preview-x]", "Example Hotel on X")
    refute has_element?(view, "#{previews} [data-testid=meta-preview-open-graph]", "Example Hotel on X")
  end

  test "a custom og:image without a scheme is shown from the site's host", %{conn: conn} do
    preserve_cache(:identity)
    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
    {:ok, _} = Brando.Sites.update_identity(identity, %{metas: [%{key: "og:image", value: "/images/share.jpg"}]}, :system)

    page = Factory.insert(:page, title: "Example Hotel", uri: "example-hotel", language: :en)
    {:ok, view, _html} = live(conn, "/admin/pages/update/#{page.id}")

    url = Utils.hostname("/images/share.jpg")
    previews = "[id$='-meta-drawer-previews']"
    assert has_element?(view, "#{previews} [data-testid=meta-preview-open-graph] img[src='#{url}']")
    assert has_element?(view, "#{previews} [data-testid=meta-preview-x] img[src='#{url}']")
  end

  test "the search result shows the description, not the identity's custom og:description", %{conn: conn} do
    preserve_cache(:identity)
    {:ok, identity} = Brando.Sites.get_identity(%{matches: %{language: "en"}})
    metas = [%{key: "og:description", value: "Visit this weekend"}]
    {:ok, _} = Brando.Sites.update_identity(identity, %{metas: metas}, :system)

    page = Factory.insert(:page, title: "Example Hotel", uri: "example-hotel", meta_description: nil, language: :en)
    {:ok, view, _html} = live(conn, "/admin/pages/update/#{page.id}")

    previews = "[id$='-meta-drawer-previews']"
    search = view |> element("#{previews} [data-testid=meta-preview-search]") |> render()
    refute search =~ "Visit this weekend"
    assert search =~ Brando.Cache.SEO.get("en").fallback_meta_description
  end
end
