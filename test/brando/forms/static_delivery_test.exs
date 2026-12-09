defmodule Brando.Forms.StaticDeliveryTest do
  # Not async: sets :endpoint_module, :site_key for the node; writes the shared and tenant caches
  use Brando.ConnCase, async: false

  alias Brando.Environments.Environment
  alias Brando.Forms.Delivery
  alias Brando.Sites.Site
  alias Brando.Tenant
  alias Brando.Tenant.Cache
  alias Brando.Tenant.Registry

  setup do
    put_test_env(:tenancy_mode, :multi)
    Cache.clear()

    on_exit(fn ->
      Tenant.put_prefix(nil)
      Cache.clear()
    end)

    static = insert_site!("acme", :static)
    insert_environment!(static, "production", "www.acme.test")
    dynamic = insert_site!("other", :dynamic)
    insert_environment!(dynamic, "production", "www.other.test")
    Cache.warm()
    :ok
  end

  defp insert_site!(key, mode) do
    %Site{}
    |> Site.changeset(%{
      name: String.capitalize(key),
      key: key,
      languages: ["en"],
      default_language: "en",
      status: :active,
      delivery_mode: mode
    })
    |> Repo.insert!()
  end

  defp insert_environment!(site, key, domain) do
    %Environment{}
    |> Environment.changeset(%{site_id: site.id, name: key, key: key, live: true, domain: domain})
    |> Repo.insert!()
  end

  @stored ~s(<form id="form-contact" action="/__brando/forms/contact" method="post"><input type="hidden" name="_csrf_token" value="$csrftoken"></form>)

  test "a static site posts to the backend, without a token" do
    Tenant.put_prefix("tenant_acme_production")
    action = Brando.endpoint().url() <> "/__brando/forms/static/acme/production/contact"

    assert Delivery.action("contact") == action
    assert Delivery.csrf_token() == nil
    assert Delivery.finalize(@stored) == ~s(<form id="form-contact" action="#{action}" method="post"></form>)
  end

  test "a static site posts to the configured submit URL" do
    put_test_env(Brando.Forms, submit_url: "https://admin.example.com/")
    Tenant.put_prefix("tenant_acme_production")

    assert Delivery.action("contact") == "https://admin.example.com/__brando/forms/static/acme/production/contact"
  end

  test "a static site drops only the form's token input" do
    Tenant.put_prefix("tenant_acme_production")
    action = Brando.endpoint().url() <> "/__brando/forms/static/acme/production/contact"
    image = ~s(<img src="https://images.example.net/pixel.gif?t=$csrftoken">)

    reordered =
      ~s(<form action="/__brando/forms/contact"><input name="_csrf_token" value="$csrftoken" type="hidden" /></form>)

    assert Delivery.finalize(image <> reordered) == image <> ~s(<form action="#{action}"></form>)
  end

  test "a dynamic site keeps its own route and gets the token" do
    Tenant.put_prefix("tenant_other_production")

    assert Delivery.action("contact") == "/__brando/forms/contact"
    assert Delivery.finalize(@stored) =~ ~s(action="/__brando/forms/contact")
    refute Delivery.finalize(@stored) =~ "$csrftoken"
  end

  describe "the static route" do
    defp post_static(conn, path, origin) do
      conn
      |> put_req_header("accept", "application/json, text/html;q=0.1")
      |> put_req_header("origin", origin)
      |> post(path, %{"fields" => %{}})
    end

    test "refuses a post from another domain", %{conn: conn} do
      conn = post_static(conn, "/__brando/forms/static/acme/production/contact", "https://www.other.test")
      assert json_response(conn, 403) == %{"ok" => false}
    end

    test "refuses a site that is not delivered statically", %{conn: conn} do
      conn = post_static(conn, "/__brando/forms/static/other/production/contact", "https://www.other.test")
      assert json_response(conn, 403) == %{"ok" => false}
    end

    test "refuses an unknown site or environment", %{conn: conn} do
      assert conn
             |> post_static("/__brando/forms/static/nope/production/contact", "https://www.acme.test")
             |> json_response(403)

      assert build_conn()
             |> post_static("/__brando/forms/static/acme/staging/contact", "https://www.acme.test")
             |> json_response(403)
    end
  end

  # The published build answers the public domain whichever environment holds
  # it: after a live switch, and after a rollback to a build made before one,
  # its forms post to the environment it was built from
  describe "the static route, for a site the installation serves itself" do
    setup do
      {:ok, site} =
        Registry.create_site(%{
          name: "Beta",
          key: "beta",
          languages: ["en"],
          default_language: "en",
          status: :active,
          delivery_mode: :static,
          deploy_config: %{strategy: :local}
        })

      {:ok, production} =
        Registry.create_environment(site, %{name: "Production", key: "production", domain: "old.beta.test"},
          actor: :system
        )

      {:ok, _staging} =
        Registry.create_environment(site, %{name: "Staging", key: "staging", domain: "www.beta.test", live: true},
          actor: :system
        )

      prefix = Tenant.prefix(site, production)
      :ok = Brando.Environments.Schema.create(prefix)
      Repo.query!(~s|CREATE TABLE "#{prefix}".forms (LIKE public.forms INCLUDING ALL)|)
      Cache.warm()
      :ok
    end

    # No form under the key: the post got past the origin check
    defp accepted?(conn), do: conn.status == 404 and get_resp_header(conn, "access-control-allow-origin") != []

    test "accepts a post from the public domain after a live switch", %{conn: conn} do
      assert accepted?(post_static(conn, "/__brando/forms/static/beta/production/contact", "https://www.beta.test"))

      assert accepted?(
               post_static(build_conn(), "/__brando/forms/static/beta/production/contact", "https://old.beta.test")
             )
    end

    test "accepts a post from the endpoint's host, the public host with one site", %{conn: conn} do
      put_test_env(:tenancy_mode, :single)
      put_test_env(:site_key, "beta")
      Cache.warm()
      host = URI.parse(Brando.endpoint().url()).host

      assert accepted?(post_static(conn, "/__brando/forms/static/beta/production/contact", "https://#{host}"))

      # Every other host resolves to the site too, and is still refused
      assert build_conn()
             |> post_static("/__brando/forms/static/beta/production/contact", "https://unknown.example.com")
             |> json_response(403)
    end

    test "refuses every origin once the site is suspended", %{conn: conn} do
      put_test_env(:tenancy_mode, :single)
      put_test_env(:site_key, "beta")
      {:ok, _site} = Registry.update_site(Registry.get_site_by_key("beta"), %{status: :suspended})
      Cache.warm()
      host = URI.parse(Brando.endpoint().url()).host

      for origin <- ["https://#{host}", "https://www.beta.test", "https://old.beta.test"] do
        assert conn |> post_static("/__brando/forms/static/beta/production/contact", origin) |> json_response(403),
               origin
      end
    end

    test "accepts the endpoint's host in any case", %{conn: conn} do
      Brando.Test.LocalDeliveryEndpoint.start(Brando.Test.LocalDeliveryEndpoint, "WWW.EXAMPLE.COM")
      put_test_env(:endpoint_module, Brando.Test.LocalDeliveryEndpoint)
      put_test_env(:tenancy_mode, :single)
      put_test_env(:site_key, "beta")
      Cache.warm()

      assert accepted?(post_static(conn, "/__brando/forms/static/beta/production/contact", "https://www.example.com"))
    end

    test "refuses another site's origin and an unknown one", %{conn: conn} do
      assert conn
             |> post_static("/__brando/forms/static/beta/production/contact", "https://www.acme.test")
             |> json_response(403)

      assert build_conn()
             |> post_static("/__brando/forms/static/beta/production/contact", "https://unknown.example.com")
             |> json_response(403)
    end
  end
end
