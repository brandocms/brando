defmodule E2eProjectWeb.PageMetaTest do
  # A page's meta overrides on its public page: meta title and description,
  # the canonical URL in place of its own, and the Open Graph and X tags. This
  # was the second half of a browser test in
  # e2e/playwright/tests/pages/pages.spec.js. Not async: it renders through
  # the app's endpoint, which reads the cached identity and SEO.
  use E2eProjectWeb.ConnCase, async: false

  alias E2eProject.Repo

  test "a page's meta overrides are its meta, canonical, Open Graph and X tags", %{conn: conn} do
    user = insert_user(role: :superuser)

    image =
      Repo.insert!(%Brando.Images.Image{
        path: "images/site/meta/hello.jpg",
        sizes:
          Map.new(
            ~w(micro thumb small medium large xlarge),
            &{&1, "images/site/meta/#{&1}/hello.jpg"}
          ),
        width: 1200,
        height: 630,
        status: :processed,
        config_target: "default",
        creator_id: user.id
      })

    Repo.insert!(%Brando.Pages.Page{
      title: "Hello",
      uri: "hello-meta",
      language: :en,
      status: :published,
      template: "default.html",
      meta_title: "Overridden title",
      meta_description: "Overridden description",
      meta_canonical_url: "https://example.com/original-hello",
      meta_image_id: image.id,
      creator_id: user.id
    })

    html = conn |> get("/hello-meta") |> html_response(200)

    # The content of the <meta> whose `attribute` is `name`
    content = fn attribute, name ->
      [tag] = Regex.run(~r/<meta [^>]*#{attribute}="#{Regex.escape(name)}"[^>]*>/, html)
      [value] = Regex.run(~r/content="([^"]*)"/, tag, capture: :all_but_first)
      value
    end

    assert content.("name", "title") == "Overridden title"
    assert content.("name", "description") == "Overridden description"
    assert html =~ ~s(<link rel="canonical" href="https://example.com/original-hello")
    assert content.("property", "og:url") == "https://example.com/original-hello"
    assert content.("name", "twitter:card") == "summary_large_image"
    assert content.("name", "twitter:title") == "Overridden title"
    assert content.("name", "twitter:description") == "Overridden description"
    assert content.("property", "og:image") =~ "hello.jpg"
    assert content.("name", "twitter:image") == content.("property", "og:image")
  end
end
