if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Brando.Migrate55 do
    @doc "Requests recompilation when optional Igniter support is removed."
    def __mix_recompile__?, do: not Code.ensure_loaded?(Igniter)

    use Igniter.Mix.Task

    alias Mix.Brando.Igniter.Assets
    alias Mix.Brando.Igniter.HMRDefault
    alias Mix.Brando.Igniter.LazyHTMLDependency
    alias Mix.Brando.Igniter.Mailer
    alias Mix.Brando.Igniter.PersistIdentifiers
    alias Mix.Brando.Igniter.SoftDeleteRepo
    alias Mix.Brando.Igniter.SourceUpgrade
    alias Mix.Brando.Igniter.SourceUpgrade.BlueprintCompileFixes
    alias Mix.Brando.Igniter.SourceUpgrade.BlueprintGettext
    alias Mix.Brando.Igniter.SourceUpgrade.Dashboard
    alias Mix.Brando.Igniter.SourceUpgrade.EntriesFromIdentifiers
    alias Mix.Brando.Igniter.SourceUpgrade.EntriesReads
    alias Mix.Brando.Igniter.SourceUpgrade.ListOrder
    alias Mix.Brando.Igniter.SourceUpgrade.PoHeaders
    alias Mix.Brando.Igniter.SourceUpgrade.RedundantComponentUse
    alias Mix.Brando.Igniter.SourceUpgrade.ReloadableApps
    alias Mix.Brando.Igniter.SourceUpgrade.SubformControls
    alias Mix.Brando.Igniter.SourceUpgrade.TemplateOutput
    alias Mix.Brando.Igniter.SourceUpgrade.TestEnvironment
    alias Mix.Brando.Igniter.SourceUpgrade.VideoMarkup
    alias Mix.Brando.Igniter.UpgradeOrder

    @shortdoc "Migrates application source from Brando 0.54 to 0.55"
    @moduledoc """
    #{@shortdoc}.

    Run this task from a clean, committed worktree after updating the Brando
    dependency. Applications still on 0.53 syntax must run
    `mix brando.migrate54` first.

    The task points references to the modules renamed in 0.55 at their new
    names, adds the explicit listing component imports, adds
    `use Brando.SoftDelete.Repo` to Brando's Repo (`--repo MyApp.Repo`, else
    `config :brando, repo_module:`, else the application's only one) without
    it, has `Brando.Crypto` read the site's encryption secret from
    `BRANDO_ENCRYPTION_SECRET` when it configures none, makes `lazy_html` a
    dependency for every environment, writes the installer's `hmr: false` to
    `config/config.exs` (and `hmr: true` to `config/dev.exs`) when
    `config.exs` sets no `hmr`, gives Villain parsers
    back the `use Phoenix.Component`, imports and aliases they relied on from
    `use Brando.Villain.Parser`, configures Req as
    Swoosh's API client, points Brando at the application's mailer (creating
    `MyApp.Mailer`, its development and test adapters and a placeholder
    sender when the application has none), adds
    `Brando.Plug.Markdown`, `Brando.Plug.IndexNow` and `Brando.Plug.SiteAssets` to the endpoint, mounts
    the live preview socket in it, removes the
    retired Sharp image processor from config, pins the declared `phoenix_live_view` JavaScript
    dependency, builds Vite source maps `hidden`, converts a legacy Fabric deployment to a reviewable Florist
    configuration, refreshes the gettext recovery helper, copies the
    translations of each Blueprint's 0.53 `_naming`, `_forms` and `_listings`
    Gettext domains into the domain 0.55 extracts to, along with the `default`
    domain's translations of the Blueprint's `t/1` labels, sets
    `persist_identifier false` on Blueprints with no admin editor, completes
    `Plural-Forms` headers Gettext 1.0 warns about (including a rule that ran
    into the next header line for want of its `\\n`), and retires the
    consumer-owned `brando.upgrade` task that 0.54 installed.

    When `assets/backend/package.json` does not build the admin's CSS with
    Brando's native EuropaCSS packages yet (the legacy `@brandocms/europacss`,
    a Yalc copy, other versions), a notice says what differs and to run
    `mix brando.gen.backend --upgrade` and `mix brando.assets.setup
    --backend-only`.

    An endpoint `reloadable_apps` list that names a dependency (`[:my_app,
    :brando]`) is removed, so Phoenix's default reloads the application
    alone: with Brando listed, every development request checks Brando's
    sources.

    Calls to the application's `list_<plural>/1` queries whose options order
    a Sequenced Blueprint only by `sequence` get the admin listing's
    tiebreak, `order: "asc sequence, desc inserted_at"` (`"asc sequence,
    asc id"` without `Brando.Trait.Timestamped`). The 0.55 data
    migrations rewrite rows, and rows with equal `sequence` came back in
    storage order. Calls with no `order:` at all are listed, since adding one
    changes what the site shows, until the application has copies of
    Brando's 0.55 migrations (`brando_131` and later): rerunning the task on a
    0.55 development build does not list them again.

    Blueprint declarations 0.55 no longer compiles are rewritten, each listed
    with file and line: an embedded Blueprint's `identifier` as
    `identifier false`, `default_srcset:` in an asset's `cfg` as `srcset: %{default: …}`, and
    `from:` or `for:` on a slug input as `source:`.

    A many-subform (`inputs_for` with `cardinality :many`) over a `has_many,
    cast: true` or `embeds_many` relation draws its rows' drag handle only
    when the relation sets `sort_param:`, and their remove button only with
    `drop_param:`. The task adds the missing one to the relation's line
    (`sort_param: :sort_<name>_ids, drop_param: :drop_<name>_ids`), and
    lists a relation whose options it cannot read, and a `has_many` whose
    related Blueprint is not Sequenced, which a reorder needs.

    It also lists, without changing them:

      * row fields that a subform prints as escaped text and Liquid
        definitions in `priv/modules` that filter rendered blocks before
        `raw`. After compilation and database migrations, run
        `mix brando.doctor --verbose` for compiled forms and stored templates.
      * front-end scripts under `assets/` that read a video's `data-src`,
        which 0.55 moved from the `<video>` to its `[data-smart-video]`
        wrapper;
      * a Repo `url:` that `config/runtime.exs` reads from the environment
        in `:test` too, so `mix test` would use, and migrate, that database;
      * `test_paths` in `mix.exs` that name missing directories;
      * slug inputs with `from:` or `for:` in the application's copy of the
        generator template, `priv/templates/brando.gen.blueprint/blueprint.ex`.

    The task changes source files only. Review and compile its diff before
    generating or running database migrations. The complete ordered workflow is
    documented in `guides/migrating_from_053.md`; the task's closing notice
    lists its remaining steps in that order, and in the guide's "Legacy
    snapshots" order (Brando's migrations, then the Blueprint migrations with
    `--reconcile`) when the newest copied Brando migration is `brando_102` or
    older, or a Blueprint's latest snapshot still has a Villain field.
    """

    def info(_argv, _source) do
      %Igniter.Mix.Task.Info{group: :brando, schema: [repo: :string]}
    end

    # Loads dependencies and configuration only; the application's source is
    # what this task fixes, so it may not compile yet.
    @impl Mix.Task
    def run(argv), do: Mix.Brando.Igniter.SourceTask.run(__MODULE__, argv)

    def igniter(igniter) do
      igniter
      # First, so it reports the lines as they are in the files.
      |> BlueprintCompileFixes.rewrite()
      |> SourceUpgrade.rewrite_blueprints(&SourceUpgrade.add_listing_component_imports/1)
      |> SourceUpgrade.update_villain_parsers()
      |> SourceUpgrade.rename_moved_modules()
      |> SourceUpgrade.configure_swoosh_client()
      |> Mailer.configure_for_upgrade()
      |> SourceUpgrade.remove_sharp_processor()
      |> SourceUpgrade.pin_live_view_javascript()
      |> SourceUpgrade.hide_source_maps()
      |> SourceUpgrade.create_florist_config()
      |> SourceUpgrade.add_content_plugs()
      |> SourceUpgrade.add_site_assets_plug()
      |> SourceUpgrade.add_live_preview_socket()
      |> SourceUpgrade.refresh_gettext_script()
      |> SourceUpgrade.carry_blueprint_translations()
      |> BlueprintGettext.carry_default_translations()
      |> PoHeaders.split_joined_lines()
      |> SourceUpgrade.complete_plural_forms_headers()
      |> SourceUpgrade.warn_image_text_reads()
      |> EntriesReads.warn()
      |> PersistIdentifiers.update()
      |> SubformControls.add()
      |> TemplateOutput.warn()
      |> VideoMarkup.warn_video_data_src_reads()
      |> ListOrder.order_list_queries()
      |> TestEnvironment.warn_test_hazards()
      |> ReloadableApps.drop_dependencies()
      |> Dashboard.replace_installer_dashboard()
      |> RedundantComponentUse.remove()
      |> EntriesFromIdentifiers.rewrite()
      |> SourceUpgrade.start_endpoint_last()
      |> SoftDeleteRepo.plan(igniter.args.options[:repo])
      |> Mix.Brando.Igniter.EncryptionSecret.upgrade()
      |> LazyHTMLDependency.plan()
      |> HMRDefault.plan(Igniter.Project.Application.app_name(igniter))
      |> Mix.Brando.Igniter.Upgrade.prepare()
      |> add_notices()
      |> Assets.notice_native_europa()
      |> add_warnings()
    end

    defp add_notices(igniter) do
      {igniter, order} = UpgradeOrder.notice(igniter)

      Igniter.add_notice(igniter, """
      Brando 0.55 source migration prepared.

      References to the modules renamed in 0.55 (`Brando.SEOController`,
      `Brando.UserChannel` and the rest; see UPGRADE.md) now
      use the new names. Custom listing rows get the narrow component
      imports they use, and
      Villain parsers get back the `use Phoenix.Component`, `Brando.HTML` and
      `Phoenix.HTML` imports, and aliases they used, which
      `use Brando.Villain.Parser` no longer brings in. The task
      adds Req as Swoosh's API client when none is configured, points Brando at
      the application's `Mailer`, creating one when it has none, and pins the
      declared `phoenix_live_view` JavaScript dependency under `assets/` to the
      loaded server version. Vite configs under `assets/` that set
      `sourcemap: true` now build hidden maps, and `mix brando.digest` deletes
      them before release. See the Docker build section of
      `guides/deployment.md` to upload them to Sentry instead.

      Translations in each Blueprint's 0.53 Gettext domains
      (`<domain>_<schema>_naming`, `_forms`, `_listings`) are copied into
      `<domain>_<schema>.po`, the domain 0.55 extracts to, so
      `mix brando.gettext.reconcile` keeps them. So are the `default` domain's
      translations of the Blueprint's `t/1` labels, which were extracted
      there while they were written with `gettext/1`; a translation the
      schema's catalog has is kept.

      Calls to the application's `list_<plural>/1` queries that order a
      Sequenced Blueprint only by `sequence` now order by
      `"asc sequence, desc inserted_at"`, as the admin listing does (by
      `"asc sequence, asc id"` without timestamps), so
      entries with equal `sequence` no longer come back in storage order,
      which the data migrations change.

      The endpoint gets `plug Brando.Plug.Markdown` (entries as Markdown at
      their URL + `.md`) and `plug Brando.Plug.IndexNow` (the IndexNow key
      file), before the router, and `plug Brando.Plug.SiteAssets` (pinned
      asset sets, and the cross-origin header sandboxed live previews need to
      load the site's scripts and fonts) before `plug Plug.Static`, unless it
      has them. It mounts the live preview socket
      (`BrandoAdmin.LivePreviewSocket`) after `socket "/admin/socket"`.

      When both legacy `deployment.cfg` and `fabfile.py` exist and no Florist
      configuration exists, the task also creates a reviewable
      `florist.config.exs`. It preserves the legacy single-release/nginx model,
      takes domains and ports the legacy `.envrc.<flavor>`, `etc/nginx` and
      `etc/supervisord`/`etc/systemd` files name, does not copy passwords, and
      leaves the legacy files untouched. It adds `plug Brando.Plug.Health` to
      the endpoint, before the router, because Florist checks `/health`.

      Tenancy remains opt-in. Applications adopting named environments can run
      `mix brando.setup.tenancy` after this general source upgrade to prepare
      their configuration, router pipelines, and tenant migration support.

      #{order}
      See `guides/migrating_from_053.md` and `guides/blueprint_migrations.md` in
      Brando for the full recovery and rebaseline instructions.
      """)
    end

    defp sender_step(igniter) do
      if Mailer.sender_to_set?(igniter) do
        """
        Set the address it sends from, which the
            mail provider must accept, in place of the
            `noreply@example.com` placeholder: `config :brando, Brando.Mailer, from: {"My site", "noreply@my-site.com"}`,
            and the mailer's production adapter in `config/runtime.exs`.\
        """
      else
        "Configure the mailer's production adapter in `config/runtime.exs`."
      end
    end

    defp add_warnings(igniter) do
      Igniter.add_warning(igniter, """
      Manual 0.55 decisions remain:

        * After compiling and migrating the database, run `mix brando.doctor
          --verbose` for stored templates and form rules that need the
          compiled application. This task only checks source.
        * Add `persist_identifier false` to every other Blueprint that must not
          create persisted identifiers. Persistence defaults to true. The task
          sets it on Blueprints with no admin editor (no
          `admin_<singular>_form_path` route for `:update` and no admin
          LiveView) and no `absolute_url`, whose entries cannot be opened from
          Search, the command palette or the dashboard; its notice lists them.
        * Table, primary-key, and existing column-level primary-key changes are
          never inferred. Write the Ecto migration, verify the live schema, then
          use the documented Blueprint `--rebaseline` workflow.
        * Update code that reads an `:entries` relation: it holds join rows
          with the picked entries' identifiers, not the identifiers, and the
          generated `*_identifiers` associations are gone. The reads found are
          listed with the fix; which entries to load is the application's call.
        * The task pins declared `phoenix_live_view` dependencies in
          `assets/**/package.json` to the loaded server version. Review any
          nonstandard frontend manifest, refresh the package-manager lockfile,
          and rebuild assets. If application code directly uses Hackney, add it
          explicitly; the Req Swoosh default only replaces Swoosh's client.
        * Custom admin components must repoint form primitives and image, file,
          and video drawer calls from `BrandoAdmin.Components.Form` to
          `Form.Primitives`, `Form.ImageDrawer`, `Form.FileDrawer`, or
          `Form.VideoDrawer` as documented. Markup aliases and local component
          names are application-specific, so the task does not guess them.
        * Review callers of `Brando.Videos.Uploader.initiate_upload/3`, provider
          credential failures, and `Brando.CDN.key_exists?/2`. The CDN replacement
          is `key_available?/2` with inverted and deliberately safer error
          semantics; a mechanical function rename would be unsafe.
        * Move function-based asset `config_target` callbacks from helper modules
          onto their Blueprint schema. The hardened resolver rejects plain helper
          modules and there is no safe target schema the task can choose.
        * Brando now sends email through the application's Swoosh mailer
          (`config :brando, mailer: MyApp.Mailer`; this task creates one when
          the application has none). #{sender_step(igniter)}
        * Fabric deployments must ensure the application database role owns the
          `oban_job_state` enum before `brando_153` upgrades Oban to v14. Follow
          the changelog's updated `grant_db`/`ALTER TYPE ... OWNER TO` procedure.
        * A generated Florist configuration deliberately retains `:single`
          deployment with nginx. Validate domains, Docker/release paths, remote
          directories, systemd or supervisord and nginx behavior, the persistent media symlink, and
          database backups before replacing Fabric. Opt into blue/green only as
          a separately rehearsed deployment change. Legacy rclone credentials
          and bucket paths are never inferred.
      """)
    end
  end
else
  defmodule Mix.Tasks.Brando.Migrate55 do
    use Mix.Task

    @doc "Requests recompilation when optional Igniter support becomes available."
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)

    @shortdoc "Migrates a Brando 0.54 application to 0.55 (requires igniter)"
    @moduledoc """
    #{@shortdoc}.

    This task is built on Igniter, an optional Brando dependency. Add it to your
    application's deps, run `mix deps.get`, then recompile Brando with
    `mix deps.compile brando --force` to enable the task.
    """

    @impl Mix.Task
    def run(_argv), do: Mix.Brando.missing_igniter!("brando.migrate55")
  end
end
