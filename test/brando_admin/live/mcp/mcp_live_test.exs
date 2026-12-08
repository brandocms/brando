defmodule BrandoAdmin.MCP.MCPLiveTest do
  # The admin side of connected AI tools: the switch and everyone's
  # connections under Configuration, the person's own Connected apps on the
  # security page, and what Activity shows.
  # Not async: it sets Brando.Figma and Brando.MCP's client metadata fetcher
  # in the application environment, which every test reads
  use Brando.LiveCase, async: false

  import Brando.MCPHelpers
  import Brando.Test.Support, only: [put_test_env: 2]
  import Ecto.Query, only: [from: 2]

  alias Brando.AI.Agent.Guidance
  alias Brando.MCP
  alias Brando.MCP.Grant
  alias Brando.MCP.Setting

  setup %{current_user: user} do
    setup_fetcher()
    enable_two_factor(user)
    %{tenant: MCP.tenant(nil, nil)}
  end

  # Figma's GET /v1/me (a Req.Test stub in the test config)
  defp stub_me(status, body) do
    test = self()

    Req.Test.stub(Brando.Figma, fn conn ->
      send(test, {:figma, conn.request_path})
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  defp check_state(view) do
    render_async(view)

    view
    |> element("[data-testid=mcp-figma-check]")
    |> render()
    |> then(&Regex.run(~r/data-state="([^"]+)"/, &1))
    |> List.last()
  end

  describe "Configuration → Connected AI tools" do
    test "is off at first, and turning it on and off is recorded", %{conn: conn, tenant: tenant, current_user: user} do
      {:ok, view, html} = live(conn, "/admin/config/mcp")
      assert html =~ ~s(data-enabled="false")
      refute MCP.enabled?(tenant)

      view |> element("[data-testid=mcp-enable]") |> render_click()
      assert MCP.enabled?(tenant)
      assert render(view) =~ MCP.resource(tenant)
      assert %Setting{enabled: true, changed_by_id: user_id} = Repo.one!(Setting)
      assert user_id == user.id

      view |> element("[data-testid=mcp-disable]") |> render_click()
      refute MCP.enabled?(tenant)

      details =
        Repo.all(
          from e in Brando.Activity.Event,
            where: e.schema == "Elixir.Brando.MCP.Setting",
            order_by: e.id,
            select: e.details
        )

      assert [%{"mcp" => "enabled"}, %{"mcp" => "disabled"}] = details
    end

    test "asks to confirm before turning it on when the session has not lately", %{conn: conn, tenant: tenant} do
      token = get_session(conn, :user_token)
      hour_ago = NaiveDateTime.add(NaiveDateTime.utc_now(), -3600, :second)
      Repo.update_all(from(t in Brando.Users.UserToken, where: t.token == ^token), set: [confirmed_at: hour_ago])

      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      assert view |> element("[data-testid=mcp-enable]") |> render_click() =~ "reauth-modal"
      refute MCP.enabled?(tenant)
    end

    test "lists everyone's connections and revokes one", %{conn: conn, tenant: tenant} do
      switch!(tenant)
      tokens = connect!(conn, tenant)

      {:ok, view, html} = live(conn, "/admin/config/mcp")
      assert html =~ "Test Client"
      grant = Repo.one!(Grant)

      view |> element("[data-testid=mcp-grant-revoke][phx-value-id='#{grant.id}']") |> render_click()
      assert %Grant{revoked_reason: "admin"} = Repo.one!(Grant)
      refute render(view) =~ ~s(data-testid="mcp-grant")
      assert rpc(tenant, tokens["access_token"], "ping").status == 401
    end

    test "lets a connection apply unpublished translations without review, and back, saying who set it",
         %{conn: conn, tenant: tenant, current_user: user} do
      switch!(tenant)
      connect!(conn, tenant)
      grant = Repo.one!(Grant)

      {:ok, view, html} = live(conn, "/admin/config/mcp")
      assert html =~ ~s(data-auto-apply="none")

      view |> element("[data-testid=mcp-grant-auto-apply-on]") |> render_click()
      user_id = user.id
      assert %Grant{auto_apply: "unpublished_translations", auto_apply_set_by_id: ^user_id} = Repo.get!(Grant, grant.id)
      assert has_element?(view, "[data-testid=mcp-grant-auto-apply][data-auto-apply=unpublished_translations]", user.name)

      # The person whose name it saves in sees it on their connection
      {:ok, _security, html} = live(conn, "/admin/users/security")
      assert html =~ ~s(data-testid="connected-app-auto-apply")
      assert html =~ user.name

      view |> element("[data-testid=mcp-grant-auto-apply-off]") |> render_click()
      assert %Grant{auto_apply: "none"} = Repo.get!(Grant, grant.id)
      assert has_element?(view, "[data-testid=mcp-grant-auto-apply][data-auto-apply=none]")

      # Set back, the person still sees who did it
      {:ok, security, _html} = live(conn, "/admin/users/security")
      assert has_element?(security, "[data-testid=connected-app-auto-apply]", "Leaves every proposal for review: set by")
      assert has_element?(security, "[data-testid=connected-app-auto-apply]", user.name)

      # Connected again, the client starts over: nothing without review
      :ok = MCP.set_auto_apply(grant.id, "unpublished_translations", user)
      connect!(conn, tenant)
      newest = Repo.one!(from g in Grant, where: g.id != ^grant.id)
      assert %Grant{auto_apply: "none"} = newest
    end

    test "asks to confirm either way when the session has not lately", %{conn: conn, tenant: tenant, current_user: user} do
      switch!(tenant)
      connect!(conn, tenant)
      grant = Repo.one!(Grant)
      token = get_session(conn, :user_token)
      hour_ago = NaiveDateTime.add(NaiveDateTime.utc_now(), -3600, :second)
      Repo.update_all(from(t in Brando.Users.UserToken, where: t.token == ^token), set: [confirmed_at: hour_ago])

      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      assert view |> element("[data-testid=mcp-grant-auto-apply-on]") |> render_click() =~ "reauth-modal"
      assert %Grant{auto_apply: "none"} = Repo.get!(Grant, grant.id)

      :ok = MCP.set_auto_apply(grant.id, "unpublished_translations", user)
      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      assert view |> element("[data-testid=mcp-grant-auto-apply-off]") |> render_click() =~ "reauth-modal"
      assert %Grant{auto_apply: "unpublished_translations"} = Repo.get!(Grant, grant.id)
    end

    test "adds, replaces and removes the Figma token, showing only its last four characters",
         %{conn: conn, tenant: tenant} do
      stub_me(200, %{"handle" => "Ada"})
      {:ok, view, html} = live(conn, "/admin/config/mcp")
      assert html =~ ~s(data-testid="mcp-figma-form")
      refute html =~ ~s(data-testid="mcp-figma-status")

      view |> form("[data-testid=mcp-figma-form]", %{token: "figd_first-token-1111"}) |> render_submit()
      assert {:ok, "figd_first-token-1111"} = MCP.figma_token(tenant)

      html = render(view)
      assert html =~ "1111"
      refute html =~ "figd_first-token"
      refute html =~ ~s(data-testid="mcp-figma-form")
      # Adding a token does not turn the endpoint on
      refute MCP.enabled?(tenant)

      view |> element("[data-testid=mcp-figma-replace]") |> render_click()
      view |> form("[data-testid=mcp-figma-form]", %{token: "not a token"}) |> render_submit()
      assert {:ok, "figd_first-token-1111"} = MCP.figma_token(tenant)

      view |> form("[data-testid=mcp-figma-form]", %{token: "figd_second-token-2222"}) |> render_submit()
      assert {:ok, "figd_second-token-2222"} = MCP.figma_token(tenant)

      view |> element("[data-testid=mcp-figma-remove]") |> render_click()
      assert MCP.figma_token(tenant) == :error
      assert render(view) =~ ~s(data-testid="mcp-figma-form")

      details =
        Repo.all(
          from e in Brando.Activity.Event,
            where: e.schema == "Elixir.Brando.MCP.Setting",
            order_by: e.id,
            select: e.details
        )

      assert [%{"figma_token" => "added"}, %{"figma_token" => "added"}, %{"figma_token" => "removed"}] = details
      refute inspect(details) =~ "figd_"

      {:ok, _view, html} = live(conn, "/admin/config/activity")
      assert html =~ "Added the Figma access token"
      assert html =~ "Removed the Figma access token"
    end

    test "checks the token with Figma once the page is up, beside its hint, and Test asks again",
         %{conn: conn, tenant: tenant, current_user: user} do
      :ok = MCP.put_figma_token(tenant, "figd_first-token-1111", user)
      stub_me(200, %{"id" => "1", "handle" => "Ada Designer", "email" => "ada@example.com"})

      {:ok, view, html} = live(conn, "/admin/config/mcp")
      # The page does not wait for Figma
      assert html =~ ~s(data-state="checking")
      assert check_state(view) == "valid"
      assert has_element?(view, "[data-testid=mcp-figma-check]", "Ada Designer")
      refute render(view) =~ "ada@example.com"
      assert_received {:figma, "/v1/me"}

      for {status, body, state} <- [
            {401, %{"status" => 401, "err" => "Token has expired"}, "expired"},
            {403, %{"status" => 403, "err" => "Invalid token"}, "invalid"},
            {403,
             %{
               "status" => 403,
               "err" => "Invalid scope(s): file_content:read. This endpoint requires the current_user:read scope"
             }, "no_account_scope"},
            {429, %{"status" => 429}, "unreachable"},
            {500, %{"status" => 500}, "unreachable"}
          ] do
        stub_me(status, body)
        view |> element("[data-testid=mcp-figma-test]") |> render_click()
        assert check_state(view) == state, "#{status} #{inspect(body)}"
      end

      # Not invalid: it may still read files
      stub_me(403, %{"status" => 403, "err" => "Invalid scope(s): file_content:read"})
      view |> element("[data-testid=mcp-figma-test]") |> render_click()
      assert check_state(view) == "no_account_scope"
      assert has_element?(view, "[data-testid=mcp-figma-check]", "current_user:read")
      refute has_element?(view, "[data-testid=mcp-figma-check] .badge--error")
    end

    test "Test shows the token stored now, on today's date, as another administrator left it",
         %{conn: conn, tenant: tenant, current_user: user} do
      today = Brando.Figma.today()
      :ok = MCP.put_figma_token(tenant, "figd_first-token-1111", user, expires_on: Date.add(today, 30))
      stub_me(200, %{"handle" => "Ada"})
      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      assert check_state(view) == "valid"

      # Replaced elsewhere while the page is open
      :ok = MCP.put_figma_token(tenant, "figd_second-token-2222", user, expires_on: Date.add(today, 3))
      stub_me(401, %{"status" => 401, "err" => "Invalid token"})
      view |> element("[data-testid=mcp-figma-test]") |> render_click()
      assert check_state(view) == "invalid"
      assert has_element?(view, "[data-testid=mcp-figma-hint]", "2222")
      assert has_element?(view, ~s([data-testid=mcp-figma-expiry][data-expiry="soon"]))
      refute render(view) =~ "1111"

      # A page opened yesterday warns from today: 7 days left, not 8
      Repo.update_all(Setting, set: [figma_token_expires_on: Date.add(today, 7)])

      :sys.replace_state(view.pid, fn state ->
        put_in(state.socket.assigns[:today], Date.add(today, -1))
      end)

      view |> element("[data-testid=mcp-figma-test]") |> render_click()
      assert has_element?(view, ~s([data-testid=mcp-figma-expiry][data-expiry="soon"].is-warning))

      # Removed elsewhere: the page says there is none, and Test goes with it
      :ok = MCP.delete_figma_token(tenant, user)
      view |> element("[data-testid=mcp-figma-test]") |> render_click()
      render_async(view)
      refute has_element?(view, "[data-testid=mcp-figma-hint]")
      refute has_element?(view, "[data-testid=mcp-figma-test]")
      assert has_element?(view, "[data-testid=mcp-figma-form]")
    end

    test "a token that cannot be decrypted is not sent to Figma", %{conn: conn, tenant: tenant, current_user: user} do
      :ok = MCP.put_figma_token(tenant, "figd_first-token-1111", user)
      Repo.update_all(Setting, set: [figma_token: Brando.Crypto.encrypt("figd_first-token-1111", "another context")])
      stub_me(200, %{"handle" => "Ada"})

      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      render_async(view)
      assert has_element?(view, "[data-testid=mcp-figma-unreadable]")
      refute has_element?(view, "[data-testid=mcp-figma-check]")
      refute has_element?(view, "[data-testid=mcp-figma-test]")
      refute_received {:figma, _}
    end

    test "asks for the token's expiry, 90 days ahead unless changed, and warns in its last week and after it",
         %{conn: conn, tenant: tenant} do
      today = Brando.Figma.today()
      stub_me(200, %{"handle" => "Ada"})

      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      field = "[data-testid=mcp-figma-expires-on]"
      assert has_element?(view, ~s(#{field}[value="#{Date.add(today, 90)}"][min="#{today}"]))

      # A date before today is refused, and nothing is saved
      view
      |> form("[data-testid=mcp-figma-form]", %{token: "figd_first-token-1111", expires_on: Date.add(today, -1)})
      |> render_submit()

      assert MCP.figma_token(tenant) == :error

      view
      |> form("[data-testid=mcp-figma-form]", %{token: "figd_first-token-1111", expires_on: Date.add(today, 30)})
      |> render_submit()

      assert %{expires_on: expires_on} = MCP.figma_token_status(tenant)
      assert expires_on == Date.add(today, 30)
      assert has_element?(view, ~s([data-testid=mcp-figma-expiry][data-expiry="later"]))
      refute has_element?(view, "[data-testid=mcp-figma-expiry].is-warning")
      # The new token is checked as it is saved
      assert check_state(view) == "valid"

      for {days, state} <- [{7, "soon"}, {0, "soon"}, {-1, "passed"}] do
        Repo.update_all(Setting, set: [figma_token_expires_on: Date.add(today, days)])
        {:ok, view, _html} = live(conn, "/admin/config/mcp")
        assert has_element?(view, ~s([data-testid=mcp-figma-expiry][data-expiry="#{state}"].is-warning))
      end

      # Replaced without a date: none recorded
      view |> element("[data-testid=mcp-figma-replace]") |> render_click()
      view |> form("[data-testid=mcp-figma-form]", %{token: "figd_second-token-2222", expires_on: ""}) |> render_submit()
      assert %{expires_on: nil} = MCP.figma_token_status(tenant)
      assert has_element?(view, ~s([data-testid=mcp-figma-expiry][data-expiry="not_recorded"]))
    end

    test "edits the guidance for building from Figma, as versions apart from the assistant's",
         %{conn: conn, current_user: user} do
      put_test_env(Brando.Figma, guidance: "Developers: header and footer are page chrome.")
      {:ok, _} = Guidance.save("The assistant's own guidance.", user)

      {:ok, view, html} = live(conn, "/admin/config/mcp")
      assert html =~ ~s(data-testid="mcp-figma-guidance-form")
      assert has_element?(view, "[data-testid=mcp-figma-guidance-code] pre", "page chrome")
      refute html =~ "The assistant&#39;s own guidance."
      refute has_element?(view, "[data-testid=mcp-figma-guidance-history]")

      form = "[data-testid=mcp-figma-guidance-form]"
      view |> form(form, %{text: "The top text is heading and intro."}) |> render_change()
      view |> form(form, %{text: "The top text is heading and intro."}) |> render_submit()
      assert Guidance.current(:figma).text == "The top text is heading and intro."
      assert Guidance.current().text == "The assistant's own guidance."
      assert has_element?(view, "[data-testid=mcp-figma-guidance-saved]")

      view |> form(form, %{text: "Credits go last."}) |> render_submit()
      assert {:ok, [%{text: "Credits go last."}, first]} = Guidance.history(user, kind: :figma)

      # An earlier version loads into the editor, unsaved until saved
      view |> element("[data-testid=mcp-figma-guidance-history] button[phx-value-id='#{first.id}']") |> render_click()
      assert has_element?(view, "#mcp-figma-guidance-text", "The top text is heading and intro.")
      assert Guidance.current(:figma).text == "Credits go last."

      view |> form(form, %{text: "The top text is heading and intro."}) |> render_submit()
      assert Guidance.current(:figma).text == "The top text is heading and intro."
      assert Guidance.current(:figma).note =~ "Restored"
    end

    test "shows the guidance for building from Figma read-only to a manager who may not configure the assistant",
         %{current_user: superuser} do
      {:ok, _} = Guidance.save("Credits go last.", superuser, kind: :figma)
      admin = Brando.Factory.insert(:random_user, role: :admin, config: %Brando.Users.UserConfig{})
      conn = log_in_user(build_conn(), admin)

      {:ok, view, html} = live(conn, "/admin/config/mcp")
      refute html =~ ~s(data-testid="mcp-figma-guidance-form")
      assert has_element?(view, "[data-testid=mcp-figma-guidance-readonly] pre", "Credits go last.")

      # The event alone changes nothing
      render_hook(view, "save_figma_guidance", %{"text" => "Changed"})
      assert Guidance.current(:figma).text == "Credits go last."
    end

    test "is for those who may manage connections", %{tenant: tenant} do
      editor = Brando.Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      conn = log_in_user(build_conn(), editor)
      assert {:error, {:redirect, %{to: "/admin/access-denied"}}} = live(conn, "/admin/config/mcp")
      refute MCP.can_manage?(editor, tenant)
    end

    test "Integrations links to it", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/admin/config/integrations")
      assert html =~ ~s(data-testid="integration-mcp")
      assert html =~ "/admin/config/mcp"
    end
  end

  describe "Configuration → Connected AI tools: Figma through the site's app" do
    alias Brando.Figma.OAuth
    alias Brando.FigmaOAuthHelpers, as: Helpers

    defp credential(view) do
      view
      |> element("[data-testid=mcp-figma-credential]")
      |> render()
      |> then(&Regex.run(~r/data-credential="([^"]+)"/, &1))
      |> List.last()
    end

    defp app_state(view) do
      view
      |> element("[data-testid=mcp-figma-app]")
      |> render()
      |> then(&Regex.run(~r/data-state="([^"]+)"/, &1))
      |> List.last()
    end

    test "without an app: the redirect URL to register it with, and saving it keeps the pasted token in use until connected",
         %{conn: conn, tenant: tenant, current_user: user} do
      :ok = MCP.put_figma_token(tenant, "figd_first-token-1111", user)
      stub_me(200, %{"handle" => "Ada"})

      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      assert app_state(view) == "no_app"
      assert credential(view) == "token"

      assert view |> element("[data-testid=mcp-figma-redirect-url]") |> render() =~
               ~s(value="#{OAuth.redirect_url()}")

      view
      |> form("[data-testid=mcp-figma-app-form]", %{client_id: "short", client_secret: "x"})
      |> render_submit()

      assert OAuth.status(tenant) == nil

      view
      |> form("[data-testid=mcp-figma-app-form]", %{
        client_id: Helpers.client_id(),
        client_secret: Helpers.client_secret()
      })
      |> render_submit()

      assert %{state: :none} = OAuth.status(tenant)
      assert app_state(view) == "none"
      assert credential(view) == "token"
      html = render(view)
      assert html =~ "AB12"
      refute html =~ Helpers.client_secret()
      refute html =~ Helpers.client_id()
      assert has_element?(view, "[data-testid=mcp-figma-connect]", "Connect")
      refute has_element?(view, "[data-testid=mcp-figma-disconnect]")
    end

    test "Connect asks to confirm first when the session has not lately, then leaves for Figma",
         %{conn: conn, tenant: tenant, current_user: user} do
      Helpers.app!(tenant, user)
      token = get_session(conn, :user_token)
      hour_ago = NaiveDateTime.add(NaiveDateTime.utc_now(), -3600, :second)
      Repo.update_all(from(t in Brando.Users.UserToken, where: t.token == ^token), set: [confirmed_at: hour_ago])

      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      assert view |> element("[data-testid=mcp-figma-connect]") |> render_click() =~ "reauth-modal"
      assert Helpers.setting(tenant).figma_oauth_state_hash == nil

      Repo.update_all(from(t in Brando.Users.UserToken, where: t.token == ^token),
        set: [confirmed_at: NaiveDateTime.utc_now()]
      )

      {:ok, view, _html} = live(conn, "/admin/config/mcp")

      assert {:error, {:redirect, %{to: "https://www.figma.com/oauth?" <> query}}} =
               view |> element("[data-testid=mcp-figma-connect]") |> render_click()

      assert %{"client_id" => "figma-client-id-AB12", "state" => state} = URI.decode_query(query)
      assert Helpers.setting(tenant).figma_oauth_state_hash == :crypto.hash(:sha256, state)
    end

    test "connected: which account, checked through the connection, and Disconnect says the pasted token comes back",
         %{conn: conn, tenant: tenant, current_user: user} do
      :ok = MCP.put_figma_token(tenant, "figd_first-token-1111", user)
      tenant |> Helpers.app!(user) |> Helpers.connect!(access: "oauth-access", handle: "Ada Designer")
      Helpers.stub_figma(fn "GET", "/v1/me", _ -> {200, %{"handle" => "Ada Designer", "email" => "ada@example.com"}} end)

      {:ok, view, html} = live(conn, "/admin/config/mcp")
      assert app_state(view) == "connected"
      assert credential(view) == "oauth"
      assert html =~ "As the Figma account Ada Designer."
      assert check_state(view) == "valid"
      assert has_element?(view, "[data-testid=mcp-figma-check][data-kind=oauth]")
      # Only one check: the credential calls use
      refute has_element?(view, "[data-testid=mcp-figma-check][data-kind=token]")
      refute has_element?(view, "[data-testid=mcp-figma-test]")
      assert_received {:figma, "GET", "/v1/me", _, %{"authorization" => "Bearer oauth-access"}}

      html = render(view)
      for secret <- ["oauth-access", "refresh-1", Helpers.client_secret(), "ada@example.com"], do: refute(html =~ secret)

      assert view |> element("[data-testid=mcp-figma-disconnect]") |> render() =~
               "read Figma with the access token ending in 1111 again"

      view |> element("[data-testid=mcp-figma-disconnect]") |> render_click()
      assert %{state: :none} = OAuth.status(tenant)
      assert credential(view) == "token"
      assert has_element?(view, "[data-testid=mcp-figma-connect]", "Connect")
    end

    test "needs reconnecting: said, nothing is used meanwhile, and Reconnect is the main action",
         %{conn: conn, tenant: tenant, current_user: user} do
      :ok = MCP.put_figma_token(tenant, "figd_first-token-1111", user)
      tenant |> Helpers.app!(user) |> Helpers.connect!()
      Repo.update_all(MCP.Setting, set: [figma_oauth_needs_reconnect: true])
      Helpers.stub_figma(fn _, _, _ -> {200, %{}} end)

      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      assert app_state(view) == "needs_reconnect"
      assert credential(view) == "blocked"
      assert has_element?(view, "[data-testid=mcp-figma-needs-reconnect]")
      assert has_element?(view, "[data-testid=mcp-figma-connect].btn--primary", "Reconnect")
      refute has_element?(view, "[data-testid=mcp-figma-check]")
      refute_received {:figma, _, _, _, _}
    end

    test "needs repair when the connection no longer decrypts", %{conn: conn, tenant: tenant, current_user: user} do
      tenant |> Helpers.app!(user) |> Helpers.connect!()
      Repo.update_all(MCP.Setting, set: [figma_oauth_access_token: Brando.Crypto.encrypt("x", "another context")])

      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      assert app_state(view) == "needs_repair"
      assert credential(view) == "blocked"
      assert has_element?(view, "[data-testid=mcp-figma-needs-repair]")
    end

    test "the app's and the token's forms are posted, so a submit without the page's script puts no secret in a URL",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      assert has_element?(view, ~s([data-testid=mcp-figma-app-form][method=post]))
      assert has_element?(view, ~s([data-testid=mcp-figma-form][method=post]))
    end

    test "says how Figma's callback went", %{conn: conn, tenant: tenant, current_user: user} do
      Helpers.app!(tenant, user)

      {:ok, view, _html} = live(conn, "/admin/config/mcp?figma=changed")
      assert has_element?(view, "[data-testid=mcp-figma-outcome][data-outcome=changed]", "nothing was saved")

      {:ok, view, _html} = live(conn, "/admin/config/mcp?figma=something-else")
      refute has_element?(view, "[data-testid=mcp-figma-outcome]")
    end

    test "Change app, then Remove app, which takes the connection with it",
         %{conn: conn, tenant: tenant, current_user: user} do
      tenant |> Helpers.app!(user) |> Helpers.connect!()
      Helpers.stub_figma(fn "GET", "/v1/me", _ -> {200, %{"handle" => "Ada"}} end)

      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      view |> element("[data-testid=mcp-figma-app-edit]") |> render_click()
      assert has_element?(view, "[data-testid=mcp-figma-app-form]")
      assert has_element?(view, "[data-testid=mcp-figma-redirect-url]")

      view |> element("[data-testid=mcp-figma-app-remove]") |> render_click()
      assert OAuth.status(tenant) == nil
      assert Helpers.no_connection?(tenant)
      assert credential(view) == "none"

      details =
        Repo.all(from e in Brando.Activity.Event, where: e.schema == "Elixir.Brando.MCP.Setting", select: e.details)

      assert Enum.any?(details, &(&1["figma_app"] == "removed"))

      :ok = OAuth.put_app(tenant, Helpers.client_id(), Helpers.client_secret(), user)
      tenant |> Helpers.connect!()
      :ok = OAuth.disconnect(tenant, user)

      {:ok, _view, html} = live(conn, "/admin/config/activity")
      assert html =~ "Saved the Figma app"
      assert html =~ "Removed the Figma app"
      assert html =~ "Disconnected Figma"
      refute html =~ Helpers.client_secret()
    end
  end

  describe "Security → Connected apps" do
    test "lists the person's connections and disconnects one", %{conn: conn, tenant: tenant, current_user: user} do
      switch!(tenant)
      tokens = connect!(conn, tenant)

      {:ok, view, html} = live(conn, "/admin/users/security")
      assert html =~ ~s(data-testid="connected-apps")
      assert html =~ "Test Client"
      grant = Repo.one!(Grant)

      view |> element("[data-testid=connected-app-revoke]") |> render_click()
      assert %Grant{revoked_reason: "user", revoked_by_id: by} = Repo.one!(Grant)
      assert by == user.id
      refute render(view) =~ ~s(data-testid="connected-app")
      assert rpc(tenant, tokens["access_token"], "ping").status == 401

      # The security log says so.
      {:ok, _view, html} = live(conn, "/admin/users/security")
      assert html =~ "Disconnected Test Client"
      assert grant
    end

    test "an expired connection is marked in both lists", %{conn: conn, tenant: tenant} do
      switch!(tenant)
      connect!(conn, tenant)
      Repo.update_all(Grant, set: [inserted_at: DateTime.add(DateTime.utc_now(), -91 * 86_400, :second)])

      {:ok, _view, html} = live(conn, "/admin/users/security")
      assert html =~ ~s(data-testid="connected-app-expired")
      {:ok, _view, html} = live(conn, "/admin/config/mcp")
      assert html =~ ~s(data-testid="mcp-grant-expired")
    end

    test "turning the endpoint off says how many apps it disconnects", %{conn: conn, tenant: tenant} do
      switch!(tenant)
      connect!(conn, tenant)
      {:ok, view, _html} = live(conn, "/admin/config/mcp")
      assert has_element?(view, ~s([data-testid=mcp-disable][data-confirm*="1 connected app"]))
      view |> element("[data-testid=mcp-disable]") |> render_click()
      assert %Grant{revoked_reason: "endpoint_off"} = Repo.one!(Grant)
      refute render(view) =~ ~s(data-testid="mcp-grant")
    end

    test "a person cannot revoke someone else's connection", %{conn: conn, tenant: tenant} do
      switch!(tenant)
      connect!(conn, tenant)
      grant = Repo.one!(Grant)
      other = Brando.Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      assert {:error, :not_found} = MCP.revoke(grant.id, other)
      assert %Grant{revoked_at: nil} = Repo.one!(Grant)
    end
  end

  describe "Activity" do
    test "shows connections and tool calls with the client and the person", %{conn: conn, tenant: tenant} do
      switch!(tenant)
      tokens = connect!(conn, tenant)
      call_tool(tenant, tokens["access_token"], "list_content_types")

      {:ok, view, html} = live(conn, "/admin/config/activity")
      assert has_element?(view, ".activity-person-line", "Test Client")
      assert has_element?(view, ".activity-person-line .activity-kind[data-kind=mcp]")
      assert html =~ "list_content_types"
      assert html =~ "Connected over MCP"
    end
  end
end
