defmodule Mix.Brando.Igniter.InstallAdminSocketTest do
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh)
  use ExUnit.Case, async: false

  import Brando.IgniterCase.Install, only: [project: 1, install: 2, planned: 0, planned: 1]

  alias Brando.IgniterCase

  test "with several sites the admin socket checks its origin; otherwise it is as before" do
    origin = "check_origin: {BrandoAdmin.AdminHost, :check_origin, []}"

    multi = planned(["--tenancy-mode", "multi"])
    assert multi.issues == []
    # Each site's module definitions in a directory of its own
    assert IgniterCase.source(multi, "config/brando.exs") =~ ~s(release_path: "priv/modules/{site_key}")
    endpoint = IgniterCase.source(multi, "lib/studio_web/endpoint.ex")

    assert endpoint =~
             ~r{socket\(?\s*"/admin/socket",\s*BrandoAdmin.AdminSocket,\s*websocket: \[#{Regex.escape(origin)}\],\s*longpoll: \[#{Regex.escape(origin)}\]}

    refute Enum.any?(multi.notices, &(&1 =~ "admin socket takes connections"))

    for args <- [[], ["--tenancy-mode", "single", "--site-key", "studio"]] do
      endpoint = planned(args) |> IgniterCase.source("lib/studio_web/endpoint.ex")
      assert endpoint =~ ~r{socket\(?\s*"/admin/socket",\s*BrandoAdmin.AdminSocket,\s*websocket: true,\s*longpoll: true}
      refute endpoint =~ "AdminHost"
    end

    # An existing socket line is kept, with a notice saying what it lacks
    applied = planned() |> Igniter.Test.apply_igniter!()
    reloaded = Enum.reduce(Map.keys(applied.assigns.test_files), applied, &Igniter.include_existing_file(&2, &1))
    rerun = install(reloaded, ["--tenancy-mode", "multi"])
    refute IgniterCase.source(rerun, "lib/studio_web/endpoint.ex") =~ "AdminHost"
    assert Enum.any?(rerun.notices, &(&1 =~ "admin socket takes connections from the endpoint's host only"))
  end

  test "an existing admin socket line gets the notice unless every transport it opens checks the origin" do
    check = "[check_origin: {BrandoAdmin.AdminHost, :check_origin, []}]"

    notice? = fn options ->
      endpoint = """
      defmodule StudioWeb.Endpoint do
        use Phoenix.Endpoint, otp_app: :studio
        @session_options [store: :cookie, key: "_studio_key", signing_salt: "preserve-this-salt"]
        socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]
        socket "/admin/socket", BrandoAdmin.AdminSocket#{options}
        plug Plug.Static, at: "/", from: :studio, only: ~w(assets)
        plug Plug.Session, @session_options
        plug StudioWeb.Router
      end
      """

      igniter = %{"lib/studio_web/endpoint.ex" => endpoint} |> project() |> install(["--tenancy-mode", "multi"])
      Enum.any?(igniter.notices, &(&1 =~ "admin socket takes connections from the endpoint's host only"))
    end

    assert notice?.(", websocket: #{check}, longpoll: true")
    assert notice?.(", websocket: true, longpoll: #{check}")
    assert notice?.(", longpoll: #{check}")
    assert notice?.("")
    refute notice?.(", websocket: #{check}, longpoll: #{check}")
    refute notice?.(", websocket: #{check}")
    refute notice?.(", websocket: #{check}, longpoll: false")
  end
end
