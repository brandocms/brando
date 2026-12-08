defmodule BrandoAdmin.AuthorizationToolsLiveTest do
  # Not async: it sets Brando.Doctor in the application environment, which
  # every test reads
  use Brando.LiveCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.{Configuration, Group, Groups, Migration, Scope}

  setup do
    put_test_env(:authorization_mode, :legacy)
    put_test_env(:tenancy_mode, :none)
    # The page also runs the system check, and render_async/2 waits for every
    # async on the page: Brando's own checks take seconds on a loaded runner.
    put_test_env(Brando.Doctor, skip: Brando.Doctor.default_checks())
  end

  test "superusers can report, backfill and review groups before cutover", %{conn: conn} do
    {:ok, view, _} = live(conn, "/admin/config/utils")
    assert has_element?(view, "#authorization-tools", "Legacy roles active")
    assert has_element?(view, "button[phx-click=authorization_backfill][disabled]")
    view |> element("button", "Run migration report") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "#authorization-migration-report", "Application rules")
    assert Repo.all(Group) == []
    view |> element("button", "Prepare groups") |> render_click()
    render_async(view, 5_000)
    assert has_element?(view, "[role=status]", "Groups prepared")
    refute Brando.Authorization.enabled?()
    assert length(Repo.all(Group)) == 4
    {:ok, groups, _} = live(conn, "/admin/groups")
    assert has_element?(groups, ".authorization-legacy-notice", "Legacy roles are still active")
    assert has_element?(groups, "#navigation a[href='/admin/groups']", "Permissions")
    assert has_element?(groups, "button", "New group")
  end

  test "ordinary legacy administrators cannot see tools, forge their events, or enter groups", %{conn: conn} do
    admin = Factory.insert(:random_user, role: :admin, config: %Brando.Users.UserConfig{})
    conn = log_in_user(conn, admin)
    {:ok, view, _} = live(conn, "/admin/config/utils")
    refute has_element?(view, "#authorization-tools")
    refute has_element?(view, "#navigation a[href='/admin/groups']")
    render_click(view, "authorization_backfill")
    assert_redirect(view, "/admin/access-denied")
    assert Repo.all(Group) == []
    assert {:error, {:redirect, %{to: "/admin/access-denied"}}} = live(conn, "/admin/groups")
  end

  test "file import is reviewed before applying and export is private to the live response", %{
    conn: conn,
    current_user: user
  } do
    {:ok, view, _} = live(conn, "/admin/config/utils")

    json =
      Jason.encode!(%{
        format: "brando.authorization",
        version: 1,
        scope: "standalone",
        groups: [
          %{
            key: "campaign",
            name: "Campaign editors",
            description: "Seasonal campaigns",
            preset: nil,
            permissions: ["brando.admin.access", "brando.pages.read"]
          }
        ]
      })

    upload =
      file_input(view, "#authorization-import-form", :authorization_config, [
        %{name: "reviewed.json", content: json, type: "application/json"}
      ])

    assert render_upload(upload, "reviewed.json") =~ "reviewed.json"
    view |> form("#authorization-import-form") |> render_submit()
    assert has_element?(view, "#authorization-import-preview", "Campaign editors")
    assert Repo.all(Group) == []
    view |> element("button", "Apply configuration") |> render_click()
    assert has_element?(view, "[role=status]", "1 groups created")
    assert {:ok, [group]} = Groups.list(Scope.standalone(user))
    assert group.name == "Campaign editors"
    view |> element("button", "Prepare export") |> render_click()
    assert has_element?(view, "a[download='brando-groups-standalone.json'][href^='data:application/json;base64,']")
  end

  test "invalid uploads display a useful error and never write groups", %{conn: conn} do
    {:ok, view, _} = live(conn, "/admin/config/utils")

    upload =
      file_input(view, "#authorization-import-form", :authorization_config, [
        %{name: "invalid.json", content: "not json", type: "application/json"}
      ])

    render_upload(upload, "invalid.json")
    view |> form("#authorization-import-form") |> render_submit()
    assert has_element?(view, "[role=alert]", "not valid JSON")
    refute has_element?(view, "#authorization-import-preview")
    assert Repo.all(Group) == []
  end

  test "group mode utilities permissions alone do not grant migration or import access", %{
    conn: conn,
    current_user: owner
  } do
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Migration.run()
    admin = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})

    {:ok, group} =
      Groups.create(Scope.standalone(owner), %{name: "Utilities manager"}, [
        "brando.admin.access",
        "brando.utilities.read",
        "brando.utilities.update"
      ])

    {:ok, :ok} = Groups.add_member(Scope.standalone(owner), group.id, admin.id)
    {:ok, view, _} = live(log_in_user(conn, admin), "/admin/config/utils")
    refute has_element?(view, "#authorization-tools")
    render_click(view, "authorization_export")
    assert_redirect(view, "/admin/access-denied")
    assert {:error, :forbidden} = Configuration.export(Scope.standalone(admin))
  end

  describe "writing groups from here takes a recent confirmation" do
    setup %{conn: conn} do
      token = get_session(conn, :user_token)
      at = NaiveDateTime.add(NaiveDateTime.utc_now(), -30 * 60, :second)
      Repo.update_all(from(t in Brando.Users.UserToken, where: t.token == ^token), set: [confirmed_at: at])
      :ok
    end

    defp upload_reviewed(view) do
      json =
        Jason.encode!(%{
          format: "brando.authorization",
          version: 1,
          scope: "standalone",
          groups: [
            %{
              key: "campaign",
              name: "Campaign editors",
              description: "Seasonal campaigns",
              preset: nil,
              permissions: ["brando.admin.access", "brando.pages.read"]
            }
          ]
        })

      upload =
        file_input(view, "#authorization-import-form", :authorization_config, [
          %{name: "reviewed.json", content: json, type: "application/json"}
        ])

      render_upload(upload, "reviewed.json")
      view |> form("#authorization-import-form") |> render_submit()
    end

    defp campaign_groups, do: Repo.all(from g in Group, where: g.name == "Campaign editors")

    for mode <- [:legacy, :groups] do
      test "applying an import waits for the password, and the review does not, #{mode} mode", %{conn: conn} do
        if unquote(mode) == :groups do
          put_test_env(:authorization_mode, :groups)
          {:ok, _} = Migration.run()
        end

        {:ok, view, _} = live(conn, "/admin/config/utils")

        refute upload_reviewed(view) =~ "reauth-modal"
        assert has_element?(view, "#authorization-import-preview", "Campaign editors")

        html = view |> element("button", "Apply configuration") |> render_click()
        assert html =~ "reauth-modal"
        assert campaign_groups() == []

        view |> form("#reauth-form", reauth: %{proof: "admin"}) |> render_submit()
        assert [_] = campaign_groups()
      end
    end

    test "preparing groups waits for the password, and the report does not", %{conn: conn} do
      {:ok, view, _} = live(conn, "/admin/config/utils")

      refute view |> element("button", "Run migration report") |> render_click() =~ "reauth-modal"
      render_async(view, 5_000)

      assert view |> element("button", "Prepare groups") |> render_click() =~ "reauth-modal"
      render_async(view, 5_000)
      assert Repo.all(Group) == []

      view |> form("#reauth-form", reauth: %{proof: "admin"}) |> render_submit()
      render_async(view, 5_000)
      assert length(Repo.all(Group)) == 4
    end
  end
end
