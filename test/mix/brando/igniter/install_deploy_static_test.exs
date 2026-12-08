defmodule Mix.Brando.Igniter.InstallDeployStaticTest do
  # What brando.install leaves in priv/static for a Florist deploy's release
  # build.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); sets Mix.shell/1
  use ExUnit.Case, async: false

  import Brando.IgniterCase.InstallDeploy, only: [project: 1, install: 1, install: 2, notice?: 2]

  alias Brando.IgniterCase
  alias Mix.Brando.Install.Templates

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  @phx_static Map.new(
                ~w(favicon.ico logo.svg robots.txt),
                &{&1, File.read!(Path.expand("../../../fixtures/phx_new/#{&1}", __DIR__))}
              )

  defp phx_static(overrides \\ %{}) do
    Map.merge(
      %{
        "priv/static/favicon.ico" => @phx_static["favicon.ico"],
        "priv/static/images/logo.svg" => @phx_static["logo.svg"],
        "priv/static/robots.txt" => @phx_static["robots.txt"]
      },
      overrides
    )
  end

  test "phx.new's favicon and logo leave priv/static, which the release build does not copy, once" do
    igniter = install(project(phx_static()), ["--yes", "--no-public-site"])
    assert igniter.issues == []

    assert "priv/static/favicon.ico" in igniter.rms
    # Without the public site Plug.Static answers /robots.txt, from the frontend build's copy.
    assert igniter.moves == %{
             "priv/static/images/logo.svg" => "assets/frontend/public/images/logo.svg",
             "priv/static/robots.txt" => "assets/frontend/public/robots.txt"
           }

    refute notice?(igniter, "is not the file mix phx.new writes")

    applied = IgniterCase.apply_and_reload(igniter)
    refute Igniter.exists?(applied, "priv/static/favicon.ico")
    refute Igniter.exists?(applied, "priv/static/images/logo.svg")
    refute Igniter.exists?(applied, "priv/static/robots.txt")
    assert IgniterCase.source(applied, "assets/frontend/public/images/logo.svg") == @phx_static["logo.svg"]
    assert IgniterCase.source(applied, "assets/frontend/public/robots.txt") == @phx_static["robots.txt"]

    rerun = install(applied)
    assert rerun.issues == []
    assert rerun.rms == []
    assert rerun.moves == %{}

    Igniter.Test.assert_unchanged(rerun, [
      "assets/frontend/public/images/logo.svg",
      "assets/frontend/public/robots.txt"
    ])

    refute notice?(rerun, "is not the file mix phx.new writes")
  end

  test "with the public site robots.txt is left to the SEO settings, also on a rerun" do
    custom = "User-agent: *\nDisallow: /private/\n"
    igniter = install(project(phx_static(%{"priv/static/robots.txt" => custom})))
    assert igniter.issues == []
    refute Map.has_key?(igniter.moves, "priv/static/robots.txt")
    assert notice?(igniter, "BrandoWeb.SEOController answers")

    rerun = igniter |> IgniterCase.apply_and_reload() |> install()
    refute Map.has_key?(rerun.moves, "priv/static/robots.txt")
    Igniter.Test.assert_unchanged(rerun, "priv/static/robots.txt")
    refute notice?(rerun, "move it to assets/frontend/public/robots.txt")
  end

  test "changed priv/static files are kept with a notice, and the frontend build's copies are left alone" do
    changed =
      install(
        project(
          phx_static(%{
            "priv/static/favicon.ico" => "site favicon",
            "priv/static/images/logo.svg" => "<svg>site logo</svg>\n",
            "priv/static/robots.txt" => "User-agent: *\nDisallow: /private/\n"
          })
        ),
        ["--yes", "--no-public-site"]
      )

    assert changed.rms == []
    assert changed.moves == %{}

    Igniter.Test.assert_unchanged(changed, [
      "priv/static/favicon.ico",
      "priv/static/images/logo.svg",
      "priv/static/robots.txt"
    ])

    # Each named as ignored by the .gitignore lines for what the builds write.
    for {path, public} <- [
          {"priv/static/favicon.ico", "assets/frontend/public/favicon.ico"},
          {"priv/static/images/logo.svg", "assets/frontend/public/images/logo.svg"},
          {"priv/static/robots.txt", "assets/frontend/public/robots.txt"}
        ] do
      assert Enum.any?(
               changed.notices,
               &(&1 =~ "#{path} is not the file mix phx.new writes" and &1 =~ "Git ignores it unless it is committed" and
                   &1 =~ "To ship and track it, move it to #{public}")
             ),
             path
    end

    # What the frontend build copies from assets/frontend/public: Brando's favicon and the site's logo.
    built =
      install(
        project(%{
          "priv/static/favicon.ico" => Templates.contents(:copy, "assets/frontend/public/favicon.ico"),
          "priv/static/images/logo.svg" => "<svg>site logo</svg>\n",
          "assets/frontend/public/images/logo.svg" => "<svg>site logo</svg>\n"
        })
      )

    assert built.rms == []
    Igniter.Test.assert_unchanged(built, ["priv/static/favicon.ico", "priv/static/images/logo.svg"])
    refute notice?(built, "is not the file mix phx.new writes")

    # phx.new's logo goes when the site has its own, which the build copies over it.
    own = install(project(phx_static(%{"assets/frontend/public/images/logo.svg" => "<svg>site logo</svg>\n"})))
    assert "priv/static/images/logo.svg" in own.rms
    Igniter.Test.assert_unchanged(own, "assets/frontend/public/images/logo.svg")

    # A changed logo beside the site's own.
    both =
      install(
        project(%{
          "priv/static/images/logo.svg" => "<svg>old logo</svg>\n",
          "assets/frontend/public/images/logo.svg" => "<svg>site logo</svg>\n"
        })
      )

    assert both.rms == []
    assert notice?(both, "Compare it with assets/frontend/public/images/logo.svg")
  end
end
