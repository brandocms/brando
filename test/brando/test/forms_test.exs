defmodule Brando.Test.FormsTest do
  use Brando.LiveCase, async: true
  use Brando.Test

  import Brando.BlockFixtures, only: [insert_root!: 4]
  import ExUnit.CaptureIO, only: [with_io: 2]

  alias Brando.Images.Image
  alias Brando.Pages.Page
  alias Brando.SyncTest.Article
  alias Brando.TestForms.Event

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

  test "fill_form returns the fields and errors drawn by validation", %{conn: conn, current_user: user} do
    article = insert_entry(Article, %{title: "Before", featured: false}, user: user)
    {view, html} = open_form(conn, article, path: "/admin/articles/update/#{article.id}/partial")
    refute html =~ ~s(name="article[subtitle]")
    html = fill_form(view, Article, featured: true, title: "")
    assert html =~ ~s(name="article[subtitle]")
    assert %{title: [_ | _]} = form_errors(html, Article)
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

  test "brings the blocks of a long entry, all of them or the ones named", %{conn: conn, current_user: user} do
    module = Brando.ProposalFixtures.module!(user, "Text", "<p>{{ heading }}</p>", [])
    page = insert_entry(Page, %{title: "Long"}, user: user)

    for sequence <- 1..23,
        do: insert_root!(user, page, sequence, %{"uid" => "long-#{sequence}", "module_id" => module.id})

    {view, _html} = open_form(conn, page)
    refute has_element?(view, "#block-long-21")

    show_blocks(view, Page, uids: ["long-22"])
    assert has_element?(view, "#block-long-22")
    refute has_element?(view, "#block-long-21")

    uid = add_block(view, Page, module)
    show_blocks(view, Page)
    for sequence <- 1..23, do: assert(has_element?(view, "#block-long-#{sequence}"))
    assert {:ok, _path} = save_form(view, Page)
    assert page |> Brando.EditSessionEditors.rows() |> List.last() |> then(& &1.block.uid) == uid
  end

  test "names a field the blueprint does not have", %{conn: conn, current_user: user} do
    {view, _html} = open_form(conn, insert_entry(Article, %{}, user: user))
    assert_raise ArgumentError, ~r/has no field :headline/, fn -> fill_form(view, Article, headline: "x") end
    assert_raise ArgumentError, ~r/has no field :parnet_id/, fn -> fill_form(view, Article, parnet_id: 1) end
  end

  describe "a form without a block field" do
    test "saves on the first submit, with a select and a date set", %{conn: conn, current_user: user} do
      parent = insert_entry(Article, %{title: "Parent"}, user: user)
      {view, _html} = open_form(conn, Event)

      assert {:ok, "/admin/events"} =
               save_form(view, Event,
                 status: :draft,
                 title: "Opening",
                 edited_at: "2026-03-19T17:00:00Z",
                 parent: parent.id
               )

      event = Brando.Repo.get_by!(Event, title: "Opening")
      assert event.parent_id == parent.id
      assert event.edited_at == ~U[2026-03-19 17:00:00Z]
    end

    # The failed save is logged.
    @tag :capture_log
    test "returns a required date's error", %{conn: conn} do
      {view, _html} = open_form(conn, Event)

      # A draft needs no date
      assert {:error, %{edited_at: [_]}} =
               save_form(view, Event, status: :published, title: "Opening", edited_at: "")
    end

    test "a picker opened immediately after validation queries the current title", %{conn: conn, current_user: user} do
      kept = insert_entry(Article, %{title: "Other"}, user: user)
      excluded = insert_entry(Article, %{title: "Same"}, user: user)
      {view, _html} = open_form(conn, Event)
      picker = cid_of(view, "#event_parent_id-field-base")

      queue_validation_then(view, ["event", "title"], "Same", fn click ->
        click.(picker, "toggle_modal", %{})
      end)

      assert has_element?(view, ".options-option[value='#{kept.id}']")
      refute has_element?(view, ".options-option[value='#{excluded.id}']")
    end

    test "fills a select", %{conn: conn, current_user: user} do
      parent = insert_entry(Article, %{title: "Parent"}, user: user)
      {view, _html} = open_form(conn, Event)

      for name <- [:parent, :parent_id] do
        html = fill_form(view, Event, [{name, parent.id}])
        assert html =~ ~r/<input[^>]*name="event\[parent_id\]"[^>]*value="#{parent.id}"/
      end
    end
  end

  describe "a create form saved without a status" do
    # The failed save is logged.
    @tag :capture_log
    test "returns the status's error and marks the status until one is chosen", %{conn: conn} do
      {view, _html} = open_form(conn, Event)

      assert {:error, %{status: [_]}} =
               save_form(view, Event, title: "Opening", edited_at: "2026-03-19T17:00:00Z")

      assert has_element?(
               view,
               ~s([data-testid="status-trigger"][aria-invalid="true"][aria-describedby="event_status-error"])
             )

      # Another field's edit leaves it marked
      fill_form(view, Event, title: "Opening night")
      assert has_element?(view, ~s([data-testid="status-trigger"][aria-invalid="true"]))

      fill_form(view, Event, status: :draft)
      refute has_element?(view, ~s([data-testid="status-trigger"][aria-invalid]))
      assert form_errors(view, Event) == %{}
    end

    test "does not mark the status before a save", %{conn: conn} do
      {view, _html} = open_form(conn, Event)

      fill_form(view, Event, title: "Opening")
      refute has_element?(view, ~s([data-testid="status-trigger"][aria-invalid]))
    end
  end

  describe "a status in the form's body" do
    # The failed saves are logged.
    @tag :capture_log
    test "shows its error after a save fails without one, until one is chosen", %{conn: conn} do
      {view, _html} = open_form(conn, Event, path: "/admin/events/create/body-status")
      refute has_element?(view, ~s([role="radiogroup"][aria-invalid]))

      assert {:error, %{status: [_]}} = save_form(view, Event, title: "Opening", edited_at: "2026-03-19T17:00:00Z")

      assert has_element?(
               view,
               ~s([role="radiogroup"][aria-invalid="true"][aria-describedby="event_status-instructions event_status-error"])
             )

      # Another field's edit leaves it marked
      fill_form(view, Event, title: "Opening night")
      assert %{status: [_]} = form_errors(view, Event)

      fill_form(view, Event, status: :draft)
      refute has_element?(view, ~s([role="radiogroup"][aria-invalid]))
      assert form_errors(view, Event) == %{}
    end

    @tag :capture_log
    test "a subform row's compact status shows its error after a save fails without one", %{conn: conn} do
      {view, _html} = open_form(conn, Event, path: "/admin/events/create/body-status")
      view |> element(".add-entry-button") |> render_click()

      refute has_element?(view, ~s(#status-dropdown-event_quotes_0_status-trigger[aria-invalid]))

      assert {:error, %{"quotes_0_status" => [_]}} =
               save_form(view, Event, status: :draft, title: "Opening", edited_at: "2026-03-19T17:00:00Z")

      assert has_element?(
               view,
               ~s(#status-dropdown-event_quotes_0_status-trigger[aria-invalid="true"][aria-describedby="event_quotes_0_status-instructions event_quotes_0_status-error"])
             )
    end
  end

  describe "a required radio group" do
    @tag :capture_log
    test "shows its error after a save fails with nothing chosen, until one is chosen", %{conn: conn} do
      {view, _html} = open_form(conn, Event, path: "/admin/events/create/radio-status")
      refute has_element?(view, ~s([role="radiogroup"][aria-invalid]))

      assert {:error, %{status: [_]}} = save_form(view, Event, title: "Opening", edited_at: "2026-03-19T17:00:00Z")

      assert has_element?(
               view,
               ~s([role="radiogroup"][aria-label="Status"][aria-invalid="true"][aria-describedby="event_status-instructions event_status-error"])
             )

      # Another field's edit leaves it marked
      fill_form(view, Event, title: "Opening night")
      assert %{status: [_]} = form_errors(view, Event)

      fill_form(view, Event, status: :draft)
      refute has_element?(view, ~s([role="radiogroup"][aria-invalid]))
      assert form_errors(view, Event) == %{}
    end

    @tag :capture_log
    test "in a subform row shows its error after a save fails with nothing chosen", %{conn: conn} do
      {view, _html} = open_form(conn, Event, path: "/admin/events/create/radio-status")
      view |> element(".add-entry-button") |> render_click()

      refute has_element?(view, ~s([role="radiogroup"][aria-invalid]))

      assert {:error, %{"quotes_0_status" => [_]}} =
               save_form(view, Event, status: :draft, title: "Opening", edited_at: "2026-03-19T17:00:00Z")

      assert has_element?(
               view,
               ~s([role="radiogroup"][aria-invalid="true"][aria-describedby="event_quotes_0_status-instructions event_quotes_0_status-error"])
             )
    end

    test "posts the choice it has ahead of its radios", %{conn: conn} do
      {view, _html} = open_form(conn, Event, path: "/admin/events/create/radio-status")
      fill_form(view, Event, status: :published)

      assert has_element?(view, ~s(input[type="hidden"][name="event[status]"][value="published"]))
    end
  end

  describe "a field the form does not draw" do
    @tag :capture_log
    test "returns its error from a failed save, by its name", %{conn: conn} do
      {view, _html} = open_form(conn, Event, path: "/admin/events/create/without-date")

      assert {:error, %{edited_at: [_]} = errors} = save_form(view, Event, status: :published, title: "Opening")
      assert map_size(errors) == 1
    end

    test "has no error before a save", %{conn: conn} do
      {view, _html} = open_form(conn, Event, path: "/admin/events/create/without-date")

      fill_form(view, Event, title: "Opening")
      assert form_errors(view, Event) == %{}
    end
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
      # The image has none of the sizes the input shows, which `img_url` warns about
      {{_view, html}, _warning} = with_io(:stderr, fn -> open_media_form(conn, article) end)
      assert html =~ "no-focal.jpg"
    end

    test "the factory makes for a required asset shows in the form", %{conn: conn, current_user: user} do
      %{cover_id: cover_id} = params_for(RequiredCover, %{}, user: user)
      # The factory's image has no sizes, and the entry's identifier and the
      # form ask for one, which `img_url` warns about
      {{_view, html}, _warnings} =
        with_io(:stderr, fn ->
          article = insert_entry(Article, %{cover_id: cover_id}, user: user)
          open_media_form(conn, article)
        end)

      image = Brando.Repo.get!(Image, cover_id)
      assert html =~ Path.basename(image.path)
      assert image.focal == %Brando.Images.Focal{x: 50, y: 50, mode: :center}
    end
  end

  describe "the helpers' wait limit" do
    test "is ExUnit's assert_receive_timeout, but never below 2 seconds" do
      assert Brando.Test.Forms.wait_limit(100) == 2_000
      assert Brando.Test.Forms.wait_limit(5_000) == 5_000
    end

    # Waiting out a limit this long would fail the test on its own timeout:
    # a refused save returns on the form's answer, on the first submit and on
    # the second (a form with block fields).
    @tag :capture_log
    test "does not hold up a refused save", %{conn: conn, current_user: user} do
      {view, _html} = open_form(conn, Event)

      assert {:error, %{edited_at: [_]}} =
               save_form(view, Event, %{status: :published, title: "Opening", edited_at: ""}, timeout: 600_000)

      {view, _html} = open_form(conn, insert_entry(Article, %{title: "Kept"}, user: user))
      assert {:error, %{title: [_ | _]}} = save_form(view, Article, %{title: ""}, timeout: 600_000)
    end

    # The test's own refused submits leave their answers unread: the next
    # save is not taken for refused by them.
    @tag :capture_log
    test "saves after a refused submit the test made itself", %{conn: conn, current_user: user} do
      {view, _html} = open_form(conn, Event)
      params = Brando.Test.Forms.form_params(Event, status: :published, title: "Opening", edited_at: "")
      view |> form("#event_form_form") |> render_submit(params)

      assert {:ok, "/admin/events"} = save_form(view, Event, edited_at: "2026-03-19T17:00:00Z")
      assert Brando.Repo.get_by!(Event, title: "Opening").edited_at == ~U[2026-03-19 17:00:00Z]

      article = insert_entry(Article, %{title: "Kept"}, user: user)
      {view, _html} = open_form(conn, article)
      params = Brando.Test.Forms.form_params(Article, title: "")
      {ref, _topic, _} = view.proxy
      view |> form("#article_form_form") |> render_submit(params)
      # The blocks are collected: the second submit writes
      assert_receive {^ref, {:push_event, "b:submit", _}}, Brando.Test.Forms.wait_limit()
      view |> form("#article_form_form") |> render_submit(params)
      assert %{title: [_ | _]} = form_errors(view, Article)

      assert {:ok, "/admin/articles" <> _} = save_form(view, Article, title: "Corrected")
      assert Brando.Repo.get!(Article, article.id).title == "Corrected"
    end
  end
end
