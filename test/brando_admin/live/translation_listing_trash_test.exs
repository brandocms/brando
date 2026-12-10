defmodule BrandoAdmin.TranslationListingTrashTest do
  # A synchronized translation in the trash, as the listing and the form show
  # it: not a language version, and creating its language again without the
  # dialog's confirmation is refused (#3752). The listing's row menu and the
  # form's translation panel ask first, and the confirmed event deletes the
  # version in the trash for good and creates the new one (#3762). Cancelling
  # the dialog sends nothing; the E2E spec covers it.
  #
  # Grouped, one at a time: it inserts pages with fixed URIs, unique rows
  # another test inserting the same one waits on, and a test runs the groups
  # migration, which takes the authorization lock
  # (`Brando.Authorization.Groups.lock!/0`); both are held until the test ends.
  use Brando.LiveCase, async: true, group: :shared_locks

  import ExUnit.CaptureLog

  alias Brando.Authorization.{Groups, Migration, Scope}
  alias Brando.Pages.Page
  alias Brando.Translations
  alias BrandoIntegration.Repo

  setup %{current_user: user} do
    put_test_env(Page, translatable: [mode: :synchronized])
    # The listing shows the content language, English
    source = Factory.insert(:page, title: "About", uri: "about", language: :en, creator: user)
    {:ok, target} = Translations.create_target(Page, source.id, :no, user)
    {:ok, _} = Brando.Pages.delete_page(target.id, user)
    %{source: source, target: target}
  end

  test "leaves a version in the trash out, and refuses to create its language again unconfirmed", %{conn: conn} = c do
    {:ok, view, _html} = live(conn, "/admin/pages")
    await_selector(view, ".listing-translations")

    assert has_element?(view, "a.listing-translation.is-source[href='/admin/pages/update/#{c.source.id}']")
    refute has_element?(view, "a.listing-translation[href='/admin/pages/update/#{c.target.id}']")

    log =
      capture_log(fn ->
        # The event the row's button sends for a free language, as a listing
        # that has not caught up with the trash would send it
        render_click(view, "create_entry_translation", %{"id" => to_string(c.source.id), "language" => "no"})
      end)

    # An expected refusal, told to the editor and not logged as an error
    refute log =~ ":language_in_trash"
    # The version in the trash keeps its place, and no other was created
    %{group_id: group_id} = Translations.get_member(Page, c.source.id)
    assert [c.source.id, c.target.id] == Enum.map(Translations.list_members(group_id), & &1.entry_id)
  end

  # The listing's toast, from the user's channel
  defp delete_toast(view, id) do
    render_click(view, "delete_entry", %{"id" => to_string(id)})
    assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{payload: message} = payload}
    {message, payload[:level]}
  end

  # The row's dialog asks what becomes of a translation in the trash as of
  # one outside it (#3926), so a delete without its choice sends the editor
  # there in both cases, with one refusal
  test "a delete of the source without the dialog's choice is refused alike, a translation in the trash or not",
       %{conn: conn} = c do
    Brando.endpoint().subscribe("user:#{c.current_user.id}")
    {:ok, view, _html} = live(conn, "/admin/pages")

    render_hook(view, "describe_delete", %{"id" => to_string(c.source.id)})
    assert_reply(view, %{choice: %{name: "translations"}})

    assert {in_trash, :error} = delete_toast(view, c.source.id)
    {:ok, _} = Brando.Authorization.Boundary.restore(c.current_user, Repo.get!(Page, c.target.id))
    assert {synchronized, :error} = delete_toast(view, c.source.id)

    refute Repo.get!(Page, c.source.id).deleted_at
    assert in_trash == synchronized
  end

  defp replaced_by(c) do
    %{group_id: group_id} = Translations.get_member(Page, c.source.id)

    assert [%{entry_id: source_id}, %{entry_id: new_id, language: "no", role: :target}] =
             Translations.list_members(group_id)

    assert source_id == c.source.id
    refute Repo.get(Page, c.target.id)
    new_id
  end

  defp still_in_trash(c) do
    assert %{deleted_at: %DateTime{}} = Repo.get!(Page, c.target.id)
    assert %{role: :target} = Translations.get_member(Page, c.target.id)
  end

  describe "listing" do
    test "Create translation asks before replacing a version in the trash, and a free language does not",
         %{conn: conn} = c do
      alone = Factory.insert(:page, title: "Alone", uri: "alone", language: :en, creator: c.current_user)
      {:ok, view, _html} = live(conn, "/admin/pages")
      await_selector(view, ".listing-translations")

      assert has_element?(
               view,
               "[id$='_create_translation_#{c.source.id}_lang_no_replace'][phx-hook='Brando.ConfirmClick'][phx-confirm-click-destructive]"
             )

      assert has_element?(view, "[id$='_create_translation_#{alone.id}_lang_no'][phx-click='create_entry_translation']")
      refute has_element?(view, "[id$='_create_translation_#{alone.id}_lang_no'][phx-hook='Brando.ConfirmClick']")
    end

    test "confirmed, the version in the trash is deleted and the new one opens", %{conn: conn} = c do
      {:ok, view, _html} = live(conn, "/admin/pages")

      render_click(view, "create_entry_translation", %{
        "id" => to_string(c.source.id),
        "language" => "no",
        "replace" => "true"
      })

      new_id = replaced_by(c)
      assert_redirect(view, "/admin/pages/update/#{new_id}")
    end

    test "Create and translate, confirmed, opens the new one with Translate with AI", %{conn: conn} = c do
      {:ok, view, _html} = live(conn, "/admin/pages")

      render_click(view, "create_entry_translation_with_ai", %{
        "id" => to_string(c.source.id),
        "language" => "no",
        "replace" => "true"
      })

      new_id = replaced_by(c)
      assert_redirect(view, "/admin/pages/update/#{new_id}?translate=ai")
    end

    test "without the confirmation, the language in the trash is refused as before", %{conn: conn} = c do
      {:ok, view, _html} = live(conn, "/admin/pages")

      render_click(view, "create_entry_translation", %{"id" => to_string(c.source.id), "language" => "no"})

      still_in_trash(c)
    end
  end

  describe "with groups authorization" do
    setup %{current_user: owner} do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Migration.run()
      editor = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
      scope = Scope.standalone(owner)

      {:ok, group} =
        Groups.create(
          scope,
          %{name: "Page writers"},
          ~w(brando.admin.access brando.pages.read brando.pages.update brando.pages.create brando.pages.duplicate)
        )

      {:ok, :ok} = Groups.add_member(scope, group.id, editor.id)
      %{editor_conn: Brando.Test.log_in_user(Brando.Test.Support.admin_conn(), editor)}
    end

    test "an editor who may not delete pages is told the version is in the trash", c do
      {:ok, view, _html} = live(c.editor_conn, "/admin/pages")

      render_click(view, "create_entry_translation", %{
        "id" => to_string(c.source.id),
        "language" => "no",
        "replace" => "true"
      })

      still_in_trash(c)
    end
  end

  describe "form" do
    defp open(conn, id) do
      {view, _html} = live_form(conn, "/admin/pages/update/#{id}")
      await_selector(view, ".translation-panel.is-source")
      view
    end

    defp create_button, do: ".translation-create button[phx-value-language='no']"

    test "the panel offers the language in the trash, and asks first", %{conn: conn} = c do
      view = open(conn, c.source.id)

      assert has_element?(view, create_button() <> "[phx-hook='Brando.ConfirmClick'][phx-confirm-click-destructive]")
    end

    test "confirmed, the version in the trash is deleted and the new one opens", %{conn: conn} = c do
      view = open(conn, c.source.id)
      [cid] = view |> render() |> Floki.parse_document!() |> Floki.attribute(create_button(), "phx-target")

      view
      |> with_target("[data-phx-component='#{cid}']")
      |> render_click("create_translation", %{"language" => "no", "replace" => "true"})

      new_id = replaced_by(c)
      assert_redirect(view, "/admin/pages/update/#{new_id}")
    end

    test "without the confirmation, the language in the trash is refused", %{conn: conn} = c do
      view = open(conn, c.source.id)
      [cid] = view |> render() |> Floki.parse_document!() |> Floki.attribute(create_button(), "phx-target")

      view
      |> with_target("[data-phx-component='#{cid}']")
      |> render_click("create_translation", %{"language" => "no"})

      still_in_trash(c)
    end
  end
end
