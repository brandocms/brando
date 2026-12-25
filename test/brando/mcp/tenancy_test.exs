defmodule Brando.MCP.TenancyTest do
  # A connection belongs to one site environment: its token works only at
  # that environment's endpoint, whatever ids or paths a client tries. And
  # with group authorization, the Connected AI tools permission decides.
  # Not async: writes the shared and tenant caches
  use Brando.ConnCase, async: false

  import Brando.MCPHelpers

  alias Brando.AgentPresence
  alias Brando.Authorization.{Boundary, Groups, Migration, Scope}
  alias Brando.Content.Proposals.Pending
  alias Brando.Environments.Environment
  alias Brando.Factory
  alias Brando.MCP
  alias Brando.MCP.OAuth
  alias Brando.Pages.Page
  alias Brando.Sites.Site
  alias Brando.Tenant.Cache

  defp insert_site!(key) do
    %Site{}
    |> Site.changeset(%{
      name: String.capitalize(key),
      key: key,
      languages: ["en"],
      default_language: "en",
      status: :active,
      delivery_mode: :dynamic
    })
    |> Repo.insert!()
  end

  defp insert_environment!(site, key) do
    %Environment{}
    |> Environment.changeset(%{site_id: site.id, name: String.capitalize(key), key: key, live: key == "production"})
    |> Repo.insert!()
  end

  describe "with sites" do
    setup do
      put_test_env(:tenancy_mode, :multi)
      Cache.clear()
      on_exit(&Cache.clear/0)
      setup_fetcher()

      acme = insert_site!("acme")
      other = insert_site!("other")
      acme_production = insert_environment!(acme, "production")
      acme_staging = insert_environment!(acme, "staging")
      other_production = insert_environment!(other, "production")
      Cache.warm()

      user = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{}) |> enable_two_factor()

      tenants =
        for {site, environment} <- [{acme, acme_production}, {acme, acme_staging}, {other, other_production}] do
          MCP.tenant(Cache.get_site(site.key), Cache.get_env(site.key, environment.key)) |> switch!()
        end

      %{user: user, tenants: tenants}
    end

    test "each environment has its own endpoint, metadata and issuer", %{tenants: [acme | _]} do
      assert acme.path == "/mcp/acme/production"
      prm = admin_conn() |> get("/.well-known/oauth-protected-resource/mcp/acme/production") |> json_response(200)
      assert prm["resource"] == MCP.base_url() <> "/mcp/acme/production"
      assert prm["resource_name"] =~ "Acme"

      as = admin_conn() |> get("/.well-known/oauth-authorization-server/mcp/acme/production") |> json_response(200)
      assert as["issuer"] == prm["resource"]

      # Without tenancy's path, nothing
      assert_not_found(admin_conn() |> get("/.well-known/oauth-protected-resource/mcp"))
      assert_not_found(rpc(%{path: "/mcp"}, nil, "ping"))
    end

    test "a token works only where it was issued", %{user: user, tenants: [acme, staging, other]} do
      tokens = connect_directly(user, acme)
      assert rpc(acme, tokens["access_token"], "ping").status == 200
      assert rpc(staging, tokens["access_token"], "ping").status == 401
      assert rpc(other, tokens["access_token"], "ping").status == 401

      # Nor does its refresh token, at another environment's token endpoint
      response =
        oauth_post(other, "token", %{
          "grant_type" => "refresh_token",
          "refresh_token" => tokens["refresh_token"],
          "client_id" => client_id()
        })

      assert json_response(response, 400)["error"] == "invalid_grant"

      # Nor can another environment's revocation endpoint end it
      oauth_post(other, "revoke", %{"token" => tokens["access_token"], "client_id" => client_id()})
      assert rpc(acme, tokens["access_token"], "ping").status == 200
    end

    test "a code is exchanged only at its own environment", %{user: user, tenants: [acme, staging, _other]} do
      {verifier, challenge} = pkce()
      {:ok, request} = OAuth.validate(authorize_params(acme, challenge), user)
      {:ok, url} = OAuth.approve(request, user)
      %{"code" => code} = URI.decode_query(URI.parse(url).query)

      assert %{"error" => "invalid_target"} =
               exchange(staging, code, verifier, %{"resource" => MCP.resource(acme)}) |> json_response(400)

      assert %{"error" => "invalid_grant"} =
               exchange(staging, code, verifier, %{"resource" => MCP.resource(staging)}) |> json_response(400)
    end

    test "turning one environment off leaves the others on", %{user: user, tenants: [acme, staging, _other]} do
      tokens = connect_directly(user, staging)
      switch!(acme, false)
      assert_not_found(admin_conn() |> get("/.well-known/oauth-protected-resource/mcp/acme/production"))
      assert rpc(staging, tokens["access_token"], "ping").status == 200
    end

    test "a site the user has no access to cannot be connected", %{tenants: [acme | _]} do
      admin = Factory.insert(:random_user, role: :admin, config: %Brando.Users.UserConfig{}) |> enable_two_factor()
      {_, challenge} = pkce()
      assert {:error, {:refused, :permission, _}} = OAuth.validate(authorize_params(acme, challenge), admin)
    end

    # An upload URL and its upload belong to the site environment it was
    # prepared at, though the endpoint is on at the other too
    test "an upload is neither sent nor finished at another environment's path",
         %{user: user, tenants: [acme, staging, _other]} do
      dir = Path.join(System.tmp_dir!(), "brando-mcp-tenancy-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(dir) end)
      put_test_env(Brando.MCP, Keyword.put(Brando.MCP.config(), :upload_dir, dir))

      token = connect_directly(user, acme)["access_token"]
      staging_token = connect_directly(user, staging)["access_token"]
      args = %{"kind" => "image", "filename" => "a.jpg"}

      %{"result" => %{"structuredContent" => %{"upload_id" => id, "upload_url" => url}}} =
        acme
        |> rpc(token, "tools/call", %{"name" => "brando_media_prepare_upload", "arguments" => args})
        |> json_response(200)

      "/mcp/acme/production" <> rest = URI.parse(url).path
      jpg = File.read!(Path.expand("../../fixtures/sample.jpg", __DIR__))

      put = fn path ->
        conn = %{Plug.Test.conn(:put, path, jpg) | host: BrandoAdmin.AdminHost.endpoint_host()}
        Brando.endpoint().call(conn, Brando.endpoint().init([]))
      end

      assert put.(staging.path <> rest).status == 404
      assert put.(URI.parse(url).path).status == 200

      # Not by the person's connection there, nor by this connection's grant there
      assert %{"result" => %{"isError" => true}} =
               staging
               |> rpc(staging_token, "tools/call", %{
                 "name" => "brando_media_finish_upload",
                 "arguments" => %{"upload_id" => id}
               })
               |> json_response(200)

      grant = Repo.get_by!(MCP.Grant, resource: MCP.resource(acme))
      assert {:error, "There is no such upload" <> _} = MCP.Uploads.take(id, grant.id, staging)
      assert {:ok, %{path: _}} = MCP.Uploads.take(id, grant.id, acme)
    end

    test "a replacement cannot name another environment's images", %{user: user, tenants: [acme, staging, _other]} do
      # Both environments with their own tables, empty
      for %{prefix: prefix} <- [acme, staging] do
        :ok = Brando.Environments.Schema.create(prefix)
        :ok = Brando.TenantCloners.clone_structure("public", prefix)
      end

      [old, new] =
        MCP.in_tenant(staging, fn ->
          for path <- ["images/staging/a.jpg", "images/staging/b.jpg"],
              do: Repo.insert!(Factory.build(:image, path: path, content_hash: path))
        end)

      token = connect_directly(user, acme)["access_token"]

      op = %{
        "op" => "replace_image_file",
        "asset" => %{"kind" => "image", "id" => old.id},
        "with" => %{"kind" => "image", "id" => new.id}
      }

      %{"result" => %{"structuredContent" => review}} =
        call_tool(acme, token, "prepare_proposal", %{"summary" => "Swap", "operations" => [op]})

      refute review["applicable"]
      assert [%{"code" => "missing_asset"}] = review["problems"]

      # Staging's images are as they were
      MCP.in_tenant(staging, fn ->
        assert Repo.get!(Brando.Images.Image, old.id).path == "images/staging/a.jpg"
        assert Repo.get!(Brando.Images.Image, new.id)
      end)
    end

    test "the same page id has its own agent and pending proposals per environment", %{
      user: user,
      tenants: [live, staging, _]
    } do
      id = System.unique_integer([:positive])

      for %{prefix: prefix} <- [live, staging] do
        :ok = Brando.Environments.Schema.create(prefix)
        :ok = Brando.TenantCloners.clone_structure("public", prefix)
        Repo.insert!(Factory.build(:page, creator: user, id: id, status: :draft), prefix: prefix)
      end

      token = connect_directly(user, staging)["access_token"]
      target = %{"content_type" => inspect(Page), "id" => id}
      op = %{"op" => "set_fields", "target" => target, "fields" => %{"title" => "Only in staging"}}

      assert %{"result" => %{"structuredContent" => %{"proposal_id" => proposal}}} =
               call_tool(staging, token, "prepare_proposal", %{"operations" => [op]})

      MCP.in_tenant(staging, fn ->
        Brando.EditSessionEditors.await(fn -> AgentPresence.list(Page, id) != [] end)
        assert [%{id: ^proposal}] = Pending.list(Page, id, user)
      end)

      MCP.in_tenant(live, fn ->
        assert AgentPresence.list(Page, id) == []
        assert Pending.list(Page, id, user) == []
      end)
    end

    test "resources are matched exactly", %{tenants: [acme | _]} do
      base = MCP.base_url()
      assert {:ok, ^acme} = MCP.tenant_for_resource(base <> "/mcp/acme/production")
      assert {:ok, ^acme} = MCP.tenant_for_resource(String.upcase(base) <> "/mcp/acme/production")

      for bad <- [
            base <> "/mcp/acme/production/",
            base <> "/mcp/acme/production?x=1",
            base <> "/mcp/acme/production#x",
            base <> "/mcp/acme",
            base <> "/mcp/acme/nowhere",
            base <> "/mcp//acme/production",
            "https://elsewhere.example/mcp/acme/production",
            nil
          ] do
        assert MCP.tenant_for_resource(bad) == :error, inspect(bad)
      end
    end
  end

  describe "with group authorization" do
    setup do
      put_test_env(:authorization_mode, :groups)
      put_test_env(:tenancy_mode, :none)
      Boundary.put_scope(nil)
      setup_fetcher()
      owner = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
      user = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{}) |> enable_two_factor()
      {:ok, _} = Migration.run()
      %{owner: owner, user: user, scope: Scope.standalone(owner), tenant: MCP.tenant(nil, nil) |> switch!()}
    end

    defp grant(c, keys), do: join_group!(c.scope, c.user, keys)

    test "connecting takes brando.mcp.connect; the assistant does not imply it", c do
      grant(c, ["brando.admin.access", "brando.assistant.use"])
      assert MCP.refusal(c.user, c.tenant) == :permission

      group = grant(c, ["brando.admin.access", "brando.mcp.connect"])
      assert MCP.refusal(c.user, c.tenant) == nil
      refute MCP.can_manage?(c.user, c.tenant)

      tokens = connect_directly(c.user, c.tenant)
      assert rpc(c.tenant, tokens["access_token"], "ping").status == 200

      # Taken away mid-session: the next call is refused.
      {:ok, _} = Groups.remove_member(c.scope, group.id, c.user.id)
      assert rpc(c.tenant, tokens["access_token"], "ping").status == 403
    end

    test "a connected tool refused the page leaves no presence", c do
      grant(c, ~w(brando.admin.access brando.mcp.connect))
      page = Factory.insert(:page, creator: c.owner)
      token = connect_directly(c.user, c.tenant)["access_token"]
      target = %{"content_type" => inspect(Page), "id" => page.id}

      assert %{"result" => %{"isError" => true}} = call_tool(c.tenant, token, "entry_outline", target)
      :sys.get_state(AgentPresence)
      assert AgentPresence.list(Page, page.id) == []
    end

    test "no preset group gets brando.mcp.connect" do
      for preset <- [:admin, :editor], kind <- [:standalone, :site] do
        refute "brando.mcp.connect" in Brando.Authorization.Catalog.preset_permissions(preset, kind)
      end

      assert "brando.mcp.manage" in Brando.Authorization.Catalog.preset_permissions(:admin, :standalone)
    end
  end
end
