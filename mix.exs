defmodule Brando.Mixfile do
  use Mix.Project

  @version "0.55.0-dev"
  @description "Brando CMS"

  def project do
    [
      app: :brando,
      version: @version,
      elixir: "~> 1.18",
      deps: deps(),
      package: package(),
      elixirc_paths: elixirc_paths(Mix.env()),
      # `mix test --cover`. The weekly coverage run in CI exports unit and E2E
      # data separately and merges them with `mix test.coverage`.
      test_coverage: [
        summary: [threshold: 0],
        ignore_modules: [
          Brando.System,
          Brando.Plug.E2ETest,
          Mix.Tasks.Brando.Static.Deploy,
          Brando.ConnCase,
          Brando.Factory,
          ~r/^BrandoIntegration/,
          RouterHelper,
          ~r/^BrandoAdmin\.SyncTest\./
        ]
      ],
      description: @description,
      aliases: aliases(),
      gettext: gettext(),

      # Docs
      name: "Brando",
      docs: [
        main: "overview",
        source_ref: "v#{@version}",
        source_url: "https://github.com/brandocms/brando",
        extras: [
          "guides/overview.md",
          "guides/installation.md",
          "guides/migrating_from_053.md",
          "guides/migrating_from_051.md",
          "guides/tenancy_and_environments.md",
          "guides/blueprints.md",
          "guides/blueprint_fields.md",
          "guides/blueprint_traits.md",
          "guides/blueprint_listings.md",
          "guides/blueprint_forms.md",
          "guides/blueprint_migrations.md",
          "guides/generators.md",
          "guides/block_editor.md",
          "guides/markdown_sources.md",
          "guides/module_definitions.md",
          "guides/content_transfer.md",
          "guides/seeding.md",
          "guides/content_assistant.md",
          "guides/villain_parser.md",
          "guides/villain_text_styles.md",
          "guides/footnotes.md",
          "guides/live_preview.md",
          "guides/frontend_edit.md",
          "guides/pages.md",
          "guides/navigation.md",
          "guides/forms.md",
          "guides/datasources.md",
          "guides/content_lifecycle.md",
          "guides/revisions.md",
          "guides/activity.md",
          "guides/webhooks.md",
          "guides/notifications.md",
          "guides/mcp.md",
          "guides/scheduled_publishing.md",
          "guides/media.md",
          "guides/videos.md",
          "guides/cdn.md",
          "guides/identity_and_seo.md",
          "guides/meta.md",
          "guides/jsonld.md",
          "guides/sitemaps.md",
          "guides/content_seo.md",
          "guides/markdown_alternates.md",
          "guides/users.md",
          "guides/email.md",
          "guides/authorization.md",
          "guides/i18n.md",
          "guides/querying.md",
          "guides/testing.md",
          "guides/deployment.md",
          "guides/doctor.md"
        ],
        groups_for_extras: [
          Introduction: ["guides/overview.md", "guides/installation.md"],
          Upgrading: [
            "guides/migrating_from_053.md",
            "guides/migrating_from_051.md"
          ],
          "Blueprint system": [
            "guides/blueprints.md",
            "guides/blueprint_fields.md",
            "guides/blueprint_traits.md",
            "guides/blueprint_listings.md",
            "guides/blueprint_forms.md",
            "guides/blueprint_migrations.md",
            "guides/generators.md"
          ],
          Content: [
            "guides/block_editor.md",
            "guides/markdown_sources.md",
            "guides/module_definitions.md",
            "guides/content_transfer.md",
            "guides/seeding.md",
            "guides/content_assistant.md",
            "guides/villain_parser.md",
            "guides/villain_text_styles.md",
            "guides/footnotes.md",
            "guides/live_preview.md",
            "guides/frontend_edit.md",
            "guides/pages.md",
            "guides/navigation.md",
            "guides/forms.md",
            "guides/datasources.md",
            "guides/content_lifecycle.md",
            "guides/revisions.md",
            "guides/activity.md",
            "guides/webhooks.md",
            "guides/notifications.md",
            "guides/mcp.md",
            "guides/scheduled_publishing.md"
          ],
          Media: [
            "guides/media.md",
            "guides/videos.md",
            "guides/cdn.md"
          ],
          SEO: [
            "guides/identity_and_seo.md",
            "guides/meta.md",
            "guides/jsonld.md",
            "guides/sitemaps.md",
            "guides/content_seo.md",
            "guides/markdown_alternates.md"
          ],
          Operations: [
            "guides/tenancy_and_environments.md",
            "guides/users.md",
            "guides/email.md",
            "guides/authorization.md",
            "guides/i18n.md",
            "guides/querying.md",
            "guides/testing.md",
            "guides/deployment.md",
            "guides/doctor.md"
          ]
        ]
      ]
    ]
  end

  def cli do
    [
      preferred_envs: [
        "test.db.create": :test,
        # `ex_doc` and `inch_ex` are `only: :docs`, so `mix docs` in the default
        # env could never find the task.
        docs: :docs,
        inch: :docs
      ]
    ]
  end

  # `mix gettext.extract --merge` must change nothing on a clean main; CI checks
  # it in the test env (see TRANSLATIONS.md). The test env also compiles
  # `test/support`, so keep gettext calls out of the fixtures there.
  #
  # - Line numbers in references changed with every edit above a call and made
  #   every PR conflict in the catalogues. File names are enough.
  # - Sorting by msgid places a new message among its neighbours instead of at
  #   the end of the file, where every branch appended and collided.
  # - Gettext serves fuzzy entries at runtime, so a fuzzy match showed the old
  #   Norwegian text for a reworded message ("Replacing…" became "Erstatt").
  #   A threshold of 1.0 turns fuzzy matching off; new messages arrive empty.
  defp gettext do
    [
      write_reference_line_numbers: false,
      sort_by_msgid: :case_sensitive,
      fuzzy_threshold: 1.0
    ]
  end

  # Specifies which paths to compile per environment
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Aliases are shortcut or tasks specific to the current project.
  # For example, to create, migrate and run the seeds file at once:
  #
  #     $ mix ecto.setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    create = if Mix.env() == :test, do: "test.db.create", else: "ecto.create"

    [
      "test.db.create": "run --no-start -e Brando.Test.Database.provision!()",
      "ecto.setup": [create, "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      "ecto.seed": ["run priv/repo/seeds.exs"],
      # ExDoc writes its own llms.txt; ours replaces it with one that describes
      # each guide, and adds llms-full.txt.
      docs: ["docs", "brando.docs.agents --only llms"],
      check: &__MODULE__.check/1
    ]
  end

  # CI's fast gates, each in the MIX_ENV CI uses; see scripts/check. A function
  # rather than `cmd` so a failing gate exits without a Mix stacktrace, and a
  # remote capture because `Brando.Doctor.Checks.Versions` stores the project
  # config in a module attribute, which cannot hold an anonymous function.
  @doc false
  def check(args) do
    script = Path.expand("scripts/check", __DIR__)
    {_, status} = System.cmd(script, args, into: IO.stream(), stderr_to_stdout: true)
    if status != 0, do: exit({:shutdown, status})
  end

  defp package do
    [
      maintainers: ["Univers TM"],
      licenses: ["MIT"],
      # Required by Hex: without it `mix hex.build` stops with "Missing metadata
      # fields: links" and the package cannot be published. Same URL the docs
      # config already uses.
      links: %{"GitHub" => "https://github.com/brandocms/brando"},
      # `config` and `test` are deliberately absent, and nothing in a consuming
      # application can reach them: Mix compiles dependencies in `:prod`, so
      # `elixirc_paths(:test)` never fires for a dep and `test/support` is never
      # compiled (verified against the e2e project's `MIX_ENV=test` build — no
      # `Elixir.Brando.ConnCase.beam`), and Elixir has not loaded dependency
      # config files for many versions. Excluding them also keeps the test
      # fixtures out of the tarball.
      #
      # Not claimed here: that shipping placeholder credentials is itself the
      # risk. `priv/` still ships several on purpose — `brando.install`'s
      # `.envrc.prod` and `.envrc.staging` — because a scaffold has to hand the
      # operator something to fill in.
      # Frontend `assets/` are absent on purpose. The admin frontend reaches consuming
      # applications as the `@brandocms/brandojs` npm package (or through Yalc
      # from a checkout), never through this tarball, and the generator
      # templates a consumer does need live under
      # `priv/templates/`, not here. The one shared rich-text capability registry
      # is included explicitly because Blueprint compilation also reads it.
      #
      # Naming the directory was also actively harmful: Hex globs the
      # filesystem and does not read `.gitignore`, so `"assets"` swept in
      # `assets/node_modules/` — gitignored, 120 MB, and 10_976 of the 11_194
      # `assets/` entries it produced.
      files: [
        "lib",
        "guides",
        "priv",
        "assets/src/components/TipTap/capabilities.json",
        "mix.exs",
        # Applications' `import_deps: [:brando]` reads its `export`.
        ".formatter.exs",
        # Read by coding agents in applications, directly or through the
        # usage_rules package: the rules generated from the guides, and the
        # site-building skills in usage-rules/skills.
        "usage-rules.md",
        "usage-rules",
        "README.md",
        "CHANGELOG.md",
        "UPGRADE.md"
      ],
      # The directories above are globbed from disk, ignored files included.
      # A Yalc copy or a node_modules a working checkout can hold under priv/
      # (the backend template's .yalc is gitignored), and macOS metadata,
      # never ship. Publish from a fresh clone anyway (RELEASE.md): this list
      # only covers the files it names.
      exclude_patterns: [
        ~r{(^|/)(\.yalc|node_modules)(/|$)},
        ~r{(^|/)yalc\.lock$},
        ~r{(^|/)\.DS_Store$}
      ]
    ]
  end

  # `:ssh` reads and writes the keys a static site's rsync deploy uses
  # (`Brando.SSG.SSH`), and must be in a release
  def application, do: [extra_applications: [:ssh]]

  defp deps do
    [
      {:phoenix, "1.8.18"},
      {:phoenix_ecto, "~> 4.0"},
      {:phoenix_view, "~> 2.0", optional: true},
      {:postgrex, "~> 0.20"},
      {:ecto, "~> 3.14"},
      {:ecto_sql, "~> 3.14"},

      # liveview
      {:phoenix_live_view, "1.2.16"},
      {:phoenix_html, "~> 4.4"},
      {:y_ex, "~> 0.15.0"},

      # hashing/passwords
      {:bcrypt_elixir, "~> 3.0 or ~> 4.0"},
      {:base62, "~> 1.2"},

      # two-factor authentication: TOTP codes and the enrollment QR code
      {:nimble_totp, "~> 1.0"},
      {:eqrcode, "~> 0.2"},
      # passkeys (WebAuthn)
      {:wax_, "~> 0.7"},
      # Google Workspace sign-in (OpenID Connect)
      {:assent, "~> 0.4.0"},

      # dsl
      {:spark, "~> 2.4"},

      # monitoring
      {:sentry, "~> 14.0"},

      # cache
      {:cachex, "~> 4.0"},

      # cron & processing
      {:oban, "~> 2.23"},

      # email, sent through the application's own Swoosh mailer
      {:swoosh, "~> 1.17"},

      # sitemaps
      {:sitemapper, "~> 0.10.0"},

      # images
      {:image, "~> 0.64 or ~> 1.2"},

      # AWS
      {:ex_aws, "~> 2.7"},
      {:ex_aws_s3, "~> 2.0"},
      {:sweet_xml, "~> 0.6"},

      # Hashing
      {:hashids, "~> 2.0"},

      # Liquid templates
      {:liquex, "~> 0.15.0"},
      {:html_entities, "~> 0.5"},
      {:html_sanitize_ex, "~> 1.5.0"},

      # Misc
      # AI: optional; a site that uses it adds it to its own deps (Brando.AI)
      {:req_llm, "~> 1.29", optional: true},
      {:req, "~> 0.5 or ~> 1.0"},
      {:gettext, "~> 1.0"},
      {:mdex, "~> 0.15.2"},
      {:mint, "~> 1.7"},
      {:jason, "~> 1.0"},
      {:slugify, "~> 1.3.1"},
      {:ecto_nested_changeset, "~> 1.1"},
      {:nimble_csv, "~> 1.2"},
      {:tz, "~> 0.28"},
      {:polymorphic_embed, "~> 5.0.1"},

      # tracing
      {:opentelemetry_api, "~> 1.4"},
      {:opentelemetry, "~> 1.5", only: :test},

      # Dev dependencies
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_slop, "~> 0.1", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.0", only: :dev, runtime: false},
      {:mix_test_watch, "~> 1.0", only: :dev, runtime: false},
      {:igniter, "~> 0.8.0 or ~> 0.9.0", optional: true, runtime: false},

      # Runtime HTML parsing (footnotes, Markdown export, relinking, search
      # text) — see `Brando.HTML.Tree`. Optional, as in Phoenix LiveView, so it
      # does not diverge from the test-only line `mix phx.new` writes:
      # `mix brando.install` makes the application's line a runtime one, and
      # `Brando.System` stops the boot when it is missing.
      {:lazy_html, "~> 0.1.13", optional: true},

      # Test dependencies
      {:ex_machina, "~> 2.0", only: :test, runtime: false},
      # Brando's own tests parse rendered HTML with it
      {:floki, "~> 0.32", only: :test},
      # Mocks the S3 seam — see `Brando.CDN.Client`
      {:mox, "~> 1.2", only: :test},

      # Documentation dependencies
      {:ex_doc, "~> 0.11", only: :docs, runtime: false},
      {:inch_ex, "~> 2.1.0-rc", only: :docs, runtime: false}
    ]
  end
end
