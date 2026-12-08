defmodule Mix.Brando.Igniter.InstallHostsOptionsTest do
  # The hosts brando.install serves and trusts, from its options or its
  # questions.
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando, :phoenix, :swoosh); sets Mix.shell/1
  use ExUnit.Case, async: false

  import Brando.IgniterCase.InstallHosts, only: [project: 0, project: 1, install: 2, check_origin: 1, host: 2]

  alias Brando.IgniterCase
  alias Mix.Brando.Install.Hosts

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  test "--domain, --staging-domain and repeated --origin fill check_origin and the environment files" do
    igniter =
      install(project(), [
        "--yes",
        "--domain",
        "Example.com",
        "--staging-domain",
        "preview.example.net",
        "--origin",
        "//*.agency.example",
        "--origin",
        "https://admin.example.org:8443"
      ])

    assert igniter.issues == []
    refute_received {:mix_shell, :prompt, _}

    assert check_origin(igniter) == [
             "//example.com",
             "//www.example.com",
             "//preview.example.net",
             "//*.agency.example",
             "https://admin.example.org:8443"
           ]

    prod = IgniterCase.source(igniter, "config/prod.exs")
    assert prod =~ ~s(cache_static_manifest: "priv/static/cache_manifest.json")

    assert host(igniter, ".envrc.prod") == "example.com"
    assert host(igniter, ".envrc.staging") == "preview.example.net"

    # One database role per target, as FLORIST_DB_PASSWORD_<TARGET> has one password per target.
    prod_env = IgniterCase.source(igniter, ".envrc.prod")
    staging_env = IgniterCase.source(igniter, ".envrc.staging")
    assert prod_env =~ ~s(DATABASE_URL="postgres://studio:__BRANDO_DATABASE_PASSWORD__@localhost/studio_prod")

    assert staging_env =~
             ~s(DATABASE_URL="postgres://studio_staging:__BRANDO_DATABASE_PASSWORD__@localhost/studio_staging")

    assert prod_env =~ ~s(SECRET_KEY_BASE="__BRANDO_SECRET_KEY_BASE__")
    assert prod_env =~ ~s(export RELEASE_NODE="${RELEASE_NODE:-studio_prod@127.0.0.1}")
    assert staging_env =~ ~s(export RELEASE_NODE="${RELEASE_NODE:-studio_staging@127.0.0.1}")
    refute prod_env =~ ~r/^export PORT=/m

    assert Mix.Tasks.Brando.Install.Secrets.task([".envrc.prod", ".envrc.staging", "config/dev.secret.exs"]) in igniter.tasks

    release_env = IgniterCase.source(igniter, "rel/env.sh.eex")
    assert release_env =~ ~s(. "$RELEASE_ROOT/.envrc.runtime")
    assert release_env =~ "export RELEASE_NODE=${RELEASE_NODE:-<%= @release.name %>@127.0.0.1}"
    # After .envrc.runtime is sourced, so the environment file can choose embedded.
    assert release_env =~ ~r/\.envrc\.runtime".*export RELEASE_MODE=\$\{RELEASE_MODE:-interactive\}/s

    gitignore = IgniterCase.source(igniter, ".gitignore")
    assert gitignore =~ "/_build/"
    assert gitignore =~ "\n/.envrc.prod\n/.envrc.staging\n"

    refute Enum.any?(igniter.notices, &(&1 =~ "placeholder"))
  end

  test "the staging host defaults to staging.<domain>" do
    igniter = install(project(), ["--domain", "example.com"])

    assert check_origin(igniter) == ["//example.com", "//www.example.com", "//staging.example.com"]
    assert host(igniter, ".envrc.staging") == "staging.example.com"
  end

  test "check_origin names hosts, not every subdomain, and says to add the others" do
    igniter = install(project(), ["--domain", "example.com"])

    refute Enum.any?(check_origin(igniter), &String.contains?(&1, "*"))
    assert Enum.any?(igniter.notices, &(&1 =~ "--origin '//*.example.com'"))
  end

  test "a www. domain trusts the name without www., not www.www." do
    igniter = install(project(), ["--domain", "www.example.com"])

    assert check_origin(igniter) == ["//www.example.com", "//example.com", "//staging.www.example.com"]
    assert Enum.any?(igniter.notices, &(&1 =~ "<site>.example.com"))
  end

  test "without --domain, --yes writes no check_origin, uses placeholder hosts and asks nothing" do
    igniter = install(project(), ["--yes"])

    assert igniter.issues == []
    refute_received {:mix_shell, :prompt, _}
    Igniter.Test.assert_unchanged(igniter, "config/prod.exs")
    assert host(igniter, ".envrc.prod") == "studio.com"
    assert host(igniter, ".envrc.staging") == "staging.studio.com"
    assert Enum.any?(igniter.notices, &(&1 =~ "placeholder studio.com"))
    assert Enum.any?(igniter.notices, &(&1 =~ "check_origin was not written"))
    assert Enum.any?(igniter.notices, &(&1 =~ "mix brando.doctor warns"))
  end

  @tag :tmp_dir
  test "mix brando.doctor warns about the environment files written without --domain, and not with it", %{
    tmp_dir: root
  } do
    write_envrc = fn igniter ->
      for path <- [".envrc.prod", ".envrc.staging"],
          do: File.write!(Path.join(root, path), IgniterCase.source(igniter, path))
    end

    write_envrc.(install(project(), ["--yes"]))

    assert %Brando.Doctor.Result{status: :warning, items: [".envrc.prod: " <> _, ".envrc.staging: " <> _]} =
             Brando.Doctor.Checks.DeployHosts.evaluate(root, :studio)

    write_envrc.(install(project(), ["--yes", "--domain", "studio.no"]))
    assert %Brando.Doctor.Result{status: :ok} = Brando.Doctor.Checks.DeployHosts.evaluate(root, :studio)
  end

  describe "a multi-site installation" do
    test "checks origins with Brando.Tenant.Origins, which knows the sites added later" do
      igniter = install(project(), ["--yes", "--tenancy-mode", "multi", "--domain", "example.com"])

      assert igniter.issues == []
      assert check_origin(igniter) == {Brando.Tenant.Origins, :allowed?, []}
      assert Enum.any?(igniter.notices, &(&1 =~ "is Brando.Tenant.Origins"))
    end

    test "passes --origin on as its argument, and needs no --domain" do
      igniter = install(project(), ["--yes", "--tenancy-mode", "multi", "--origin", "//*.agency.example"])

      assert igniter.issues == []
      assert check_origin(igniter) == {Brando.Tenant.Origins, :allowed?, [["//*.agency.example"]]}
      refute Enum.any?(igniter.notices, &(&1 =~ "check_origin was not written"))
    end

    test "an application's own check_origin is kept, with a notice naming the function" do
      files = %{
        "config/prod.exs" => """
        import Config
        config :studio, StudioWeb.Endpoint, check_origin: ["//live.example.com"]
        config :brando, media_path: "./media", log_dir: "./log"
        """
      }

      igniter = install(project(files), ["--yes", "--tenancy-mode", "multi", "--domain", "example.com"])

      assert check_origin(igniter) == ["//live.example.com"]
      assert Enum.any?(igniter.notices, &(&1 =~ "{Brando.Tenant.Origins, :allowed?, []}"))
    end

    test ":single keeps the fixed list" do
      igniter =
        install(project(), ["--yes", "--tenancy-mode", "single", "--site-key", "studio", "--domain", "example.com"])

      assert check_origin(igniter) == ["//example.com", "//www.example.com", "//staging.example.com"]
    end
  end

  test "--interactive asks for the domain, staging host and origins, and asks again after an invalid answer" do
    send(self(), {:mix_shell_input, :prompt, "https://example.org/"})
    send(self(), {:mix_shell_input, :prompt, "example.org"})
    send(self(), {:mix_shell_input, :prompt, ""})
    send(self(), {:mix_shell_input, :prompt, "//*.agency.example, https://cms.example.net"})

    igniter = install(project(), ["--interactive", "--tenancy-mode", "none"])

    assert igniter.issues == []
    assert_received {:mix_shell, :prompt, ["+ Production domain [studio.com]"]}
    assert_received {:mix_shell, :error, [error]}
    assert error =~ "must be a host name"
    assert_received {:mix_shell, :prompt, ["+ Production domain [studio.com]"]}
    assert_received {:mix_shell, :prompt, ["+ Staging host [staging.example.org]"]}
    assert_received {:mix_shell, :prompt, ["+ Extra trusted origins, comma-separated []"]}
    refute_received {:mix_shell, :prompt, _}

    assert check_origin(igniter) == [
             "//example.org",
             "//www.example.org",
             "//staging.example.org",
             "//*.agency.example",
             "https://cms.example.net"
           ]

    assert host(igniter, ".envrc.staging") == "staging.example.org"
  end

  test "--interactive keeps the placeholder, and writes no check_origin, on an empty domain answer" do
    for _ <- 1..3, do: send(self(), {:mix_shell_input, :prompt, ""})

    igniter = install(project(), ["--interactive", "--tenancy-mode", "none"])

    assert igniter.issues == []
    Igniter.Test.assert_unchanged(igniter, "config/prod.exs")
    assert host(igniter, ".envrc.prod") == "studio.com"
    assert host(igniter, ".envrc.staging") == "staging.studio.com"
  end

  test "--interactive asks no extra origins when check_origin exists and only environment files are missing" do
    send(self(), {:mix_shell_input, :prompt, "example.org"})
    send(self(), {:mix_shell_input, :prompt, ""})

    igniter =
      project(%{
        "config/prod.exs" =>
          "import Config\nconfig :studio, StudioWeb.Endpoint, check_origin: [\"//example.org\"]\n" <>
            "config :brando, media_path: \"./media\", log_dir: \"./log\"\n"
      })
      |> install(["--interactive", "--tenancy-mode", "none"])

    assert igniter.issues == []
    assert_received {:mix_shell, :prompt, ["+ Production domain [studio.com]"]}
    assert_received {:mix_shell, :prompt, ["+ Staging host [staging.example.org]"]}
    refute_received {:mix_shell, :prompt, _}
    Igniter.Test.assert_unchanged(igniter, "config/prod.exs")
    assert host(igniter, ".envrc.staging") == "staging.example.org"
  end

  test "--interactive skips the host questions that options answer" do
    send(self(), {:mix_shell_input, :prompt, "example.org"})

    igniter =
      install(project(), [
        "--interactive",
        "--tenancy-mode",
        "none",
        "--staging-domain",
        "qa.example.org",
        "--origin",
        "//cms.example.net"
      ])

    assert_received {:mix_shell, :prompt, ["+ Production domain [studio.com]"]}
    refute_received {:mix_shell, :prompt, _}
    assert check_origin(igniter) == ["//example.org", "//www.example.org", "//qa.example.org", "//cms.example.net"]
  end

  describe "validation" do
    test "accepts host names and normalises case" do
      assert Hosts.domain(" Example.COM ") == {:ok, "example.com"}
      assert Hosts.domain("a-b.c.example.co.uk") == {:ok, "a-b.c.example.co.uk"}
      assert {:error, _} = Hosts.domain("-bad.example.com")
      assert {:error, _} = Hosts.domain("example.com:443")
      assert {:error, _} = Hosts.domain("exa mple.com")
      assert {:error, _} = Hosts.domain("127.0.0.1")
      assert {:error, _} = Hosts.domain("example.123")
      assert Hosts.domain("123.example.com") == {:ok, "123.example.com"}
    end

    test "accepts the origin forms Phoenix's check_origin parses" do
      for origin <- [
            "//example.com",
            "//*.example.com",
            "//*.preview.client.no",
            "https://*.a.b.c:8443",
            "https://example.com",
            "http://localhost:4000",
            "//host.example:8080"
          ] do
        assert Hosts.origin(origin) == {:ok, origin}
      end

      assert Hosts.origin("HTTPS://Example.com") == {:ok, "https://example.com"}

      for origin <- [
            "example.com",
            "//",
            "//*.",
            "wss://example.com",
            "//ex*ample.com",
            "https://example.com/",
            "//example.com:0",
            "//*.com",
            "//*.localhost"
          ] do
        assert {:error, _} = Hosts.origin(origin)
      end
    end

    test "placeholders are valid host names built from the application name" do
      assert Hosts.placeholder(:photo_blog) == "photo-blog.com"
      assert {:ok, _} = Hosts.domain(Hosts.placeholder(:photo_blog))
    end
  end
end
