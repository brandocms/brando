defmodule Brando.Test.FormsTest do
  use Brando.LiveCase
  use Brando.Test

  alias Brando.Images.Image
  alias Brando.Pages.Page
  alias Brando.SyncTest.Article

  defmodule RequiredCover do
    use Brando.Blueprint,
      application: "Brando",
      domain: "FormsTest",
      schema: "RequiredCover",
      singular: "required_cover",
      plural: "required_covers",
      gettext_module: Brando.Gettext

    assets do
      asset :cover, :image, required: true, cfg: :default
    end
  end

  test "edits and saves an entry", %{conn: conn, current_user: user} do
    article = insert_entry(Article, %{title: "Before"}, user: user)
    {view, html} = open_form(conn, article)
    assert html =~ "Before"

    assert fill_form(view, Article, title: "After") =~ "After"
    assert {:ok, "/admin/articles" <> _} = save_form(view, Article)
    assert Brando.Repo.get!(Article, article.id).title == "After"
  end

  # The failed save is logged.
  @tag :capture_log
  test "returns the validation errors the form shows", %{conn: conn, current_user: user} do
    article = insert_entry(Article, %{title: "Kept"}, user: user)
    {view, _html} = open_form(conn, article)

    assert {:error, %{title: [_ | _]}} = save_form(view, Article, title: "")
    assert %{title: [_ | _]} = form_errors(view, Article)
    assert Brando.Repo.get!(Article, article.id).title == "Kept"
  end

  test "creates an entry from the create form", %{conn: conn} do
    {view, _html} = open_form(conn, Page)

    assert {:ok, _path} = save_form(view, Page, title: "Created in the form", uri: "created-in-the-form")
    assert Brando.Repo.get_by!(Page, uri: "created-in-the-form").title == "Created in the form"
  end

  test "adds a block and saves it with the entry", %{conn: conn, current_user: user} do
    module =
      Brando.ProposalFixtures.module!(user, "Text", "<p>{{ heading }}</p>",
        vars: [%{type: "string", key: "heading", label: "Heading", value: "From the form"}]
      )

    page = insert_entry(Page, %{title: "Blocks"}, user: user)
    {view, _html} = open_form(conn, page)

    uid = add_block(view, Page, module)
    assert render(view) =~ ~s(data-block-uid="#{uid}")
    assert {:ok, _path} = save_form(view, Page)

    assert Brando.Repo.get!(Page, page.id).rendered_blocks =~ "<p>From the form</p>"
  end

  test "names a field the blueprint does not have", %{conn: conn, current_user: user} do
    {view, _html} = open_form(conn, insert_entry(Article, %{}, user: user))
    assert_raise ArgumentError, ~r/has no field :headline/, fn -> fill_form(view, Article, headline: "x") end
  end

  describe "an entry's image" do
    # `:media` shows the article's cover in an image input
    defp open_media_form(conn, article),
      do: open_form(conn, article, path: "/admin/articles/update/#{article.id}/media")

    test "without a focal point shows in the form", %{conn: conn, current_user: user} do
      image =
        Brando.Repo.insert!(%Image{
          path: "images/test/no-focal.jpg",
          width: 1200,
          height: 800,
          formats: [:jpg],
          sizes: %{"thumb" => "images/test/thumb/no-focal.jpg"},
          status: :processed,
          config_target: "default",
          creator_id: user.id
        })

      article = insert_entry(Article, %{cover_id: image.id}, user: user)
      {_view, html} = open_media_form(conn, article)
      assert html =~ "no-focal.jpg"
    end

    # The factory's image has no sizes, which the input warns about
    @tag :capture_log
    test "the factory makes for a required asset shows in the form", %{conn: conn, current_user: user} do
      %{cover_id: cover_id} = params_for(RequiredCover, %{}, user: user)
      article = insert_entry(Article, %{cover_id: cover_id}, user: user)
      {_view, html} = open_media_form(conn, article)

      image = Brando.Repo.get!(Image, cover_id)
      assert html =~ Path.basename(image.path)
      assert image.focal == %Brando.Images.Focal{x: 50, y: 50, mode: :center}
    end
  end
end
