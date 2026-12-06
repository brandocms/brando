if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Brando.Igniter.Assets do
    @doc "Requests recompilation when optional Igniter support is removed."
    def __mix_recompile__?, do: not Code.ensure_loaded?(Igniter)

    @moduledoc false

    alias Mix.Brando.BrandoJS
    alias Mix.Brando.Igniter.Files
    alias Mix.Brando.Igniter.Install
    alias Mix.Brando.Igniter.Install.Deployment
    alias Mix.Brando.Igniter.Install.Docker
    alias Mix.Brando.Install.Templates

    @doc """
    Runs an asset generator (`fun`, its Igniter task's `run/1`) without the
    Hex resolution listing. Igniter runs `mix deps.get` before the tasks it
    queued, here the binary asset copies, and Hex prints every locked
    package as "Unchanged:", about 120 lines that bury the generator's own
    output. `MIX_QUIET` reaches only those child `mix` commands; their
    errors still print.
    """
    def without_hex_listing(fun) do
      previous = System.get_env("MIX_QUIET")
      System.put_env("MIX_QUIET", "1")

      try do
        fun.()
      after
        if previous, do: System.put_env("MIX_QUIET", previous), else: System.delete_env("MIX_QUIET")
      end
    end

    def plan(igniter, project, targets \\ [:backend, :frontend]) do
      prefixes = Enum.map(targets, &"assets/#{&1}/")

      Templates.manifest()
      |> Enum.filter(fn {_format, _source, target} -> String.starts_with?(target, prefixes) end)
      |> Enum.reduce(igniter, &plan_asset(&1, &2, project))
    end

    @doc """
    Plans a site's own Vite project in `assets/sites/<key>/` (`mix brando.gen.site
    --site KEY` in `:multi`): the files a new installation's `assets/frontend`
    gets, from the same templates, with the changes `site_contents/4` makes.
    `.gitignore`, and `.dockerignore` when the application has one, get the
    lines for the projects' dependencies and builds they lack. An existing
    `assets/sites/<key>/` is left as it is, with a notice.
    """
    def site_project(igniter, project, key) do
      root = "assets/sites/#{key}"

      if Igniter.exists?(igniter, root) do
        Igniter.add_notice(igniter, """
        #{root}/ already exists, so it was left as it is. To complete a project left
        half-written, or to start it over, delete #{root}/ and run mix brando.gen.site --site #{key} again.
        """)
      else
        key
        |> site_files()
        |> Enum.reduce(igniter, &site_file(&1, &2, project, key))
        |> Deployment.tenancy_gitignore(:multi)
        |> then(&if(Igniter.exists?(&1, ".dockerignore"), do: Docker.dockerignore(&1, :multi), else: &1))
        |> Igniter.add_notice("""
        #{root}/ is the site's own Vite project, from the templates that give assets/frontend,
        and builds into its dist/ folder. Nothing was installed or built. To install its
        dependencies and build it, run:

            cd #{root} && pnpm install && pnpm build
        """)
      end
    end

    defp site_file({format, source, target}, igniter, project, key) do
      cond do
        Path.extname(target) == ".ico" -> binary_asset(igniter, source, target)
        format == :keep -> Files.create(igniter, Path.join(target, ".keep"), "")
        true -> Files.create(igniter, target, site_contents(format, source, project, key))
      end
    end

    @doc "The frontend templates' manifest entries, with their targets in the site's project."
    def site_files(key) do
      for {format, source, "assets/frontend/" <> path} <- Templates.manifest(),
          do: {format, source, "assets/sites/#{key}/#{path}"}
    end

    # Where a site's project differs from assets/frontend: it builds into its
    # own dist/, which is uploaded as the site's asset set and so keeps its
    # source maps until they are deleted by hand, and its package is named
    # for the site.
    defp site_contents(format, source, project, key) do
      contents = Install.render(format, source, project)

      case Path.basename(source) do
        "vite.config.js" ->
          contents
          |> site_replace(
            source,
            "    emptyOutDir: false,\n    outDir: '../../priv/static', // <- Phoenix expects our files here\n",
            "    emptyOutDir: true,\n    outDir: 'dist', // <- the site's asset set, uploaded on its own\n"
          )
          |> site_replace(
            source,
            """
                // Maps are written without a sourceMappingURL comment, so browsers never
                // ask for them. `mix brando.digest` deletes them before release; upload
                // them to Sentry first if you want readable stack traces.
            """,
            """
                // Maps are written without a sourceMappingURL comment, so browsers never
                // ask for them, but a set serves every file it holds. Upload them to
                // Sentry first if you want readable stack traces, then delete them
                // before uploading the set: find dist -name '*.map' -delete
            """
          )

        "package.json" ->
          contents
          |> site_replace(source, ~s("name": "frontend",), ~s("name": "#{key}",))
          |> site_replace(
            source,
            ~s("description": "#{project.otp_app} Frontend",),
            ~s("description": "#{project.otp_app} frontend for the site #{key}",)
          )

        _ ->
          contents
      end
    end

    defp site_replace(contents, source, from, to) do
      if String.contains?(contents, from),
        do: String.replace(contents, from, to),
        else: raise("templates/brando.install/#{source} no longer contains #{inspect(from)}: update site_contents/4")
    end

    # Packages earlier backend templates installed that the current one dropped.
    # The legacy EuropaCSS PostCSS plugin and autoprefixer gave way to the
    # native compiler's Vite plugin and Lightning CSS.
    @retired_backend_packages ~w(svelte-preprocess @brandocms/europacss autoprefixer)
    # Files earlier backend templates installed that nothing reads any more.
    # vite-plugin-svelte 7 loads only svelte.config.{js,ts,mjs,mts}.
    @retired_backend_files ~w(assets/backend/svelte.config.cjs)
    # Every file a backend template has put in assets/backend/public, as
    # `{path under public/, SHA-256}`, from the template's Git history: the
    # generic favicon, an avatar nothing used, and the admin's fonts of each
    # era (Font Awesome, Open Sans, Manrope, the 0.54 Main/Mono fonts), which
    # BrandoJS now ships. The admin builds with `publicDir: false`, as that
    # directory's files landed at the root of priv/static, over the site's own.
    @retired_backend_public [
      {"favicon.ico", "7fd5f60f53b761ac33bfa86dac99083b6d727a421172fdc1579c60b733381b76"},
      {"fonts/Blocks-Bold.woff2", "c63158babcb7902203ed73476ccf901db34825ea524d4a36a52b5e5f97e1abf7"},
      {"fonts/Blocks-Light.woff2", "36b86832422c8b2f8eb7a0de635369c10fcebbeb8d3a0f80edeacf8252bfd6da"},
      {"fonts/Blocks-Medium.woff2", "1b498b959e5b7decbf9185803591d25bc1fbf83e798372ed30d32d5c79d82ff6"},
      {"fonts/Blocks-Regular.woff2", "d612f1212b452af07f1a5defb2b672e76a91f7139e7499fa48bb9b2b985c22d6"},
      {"fonts/Bold.woff2", "c63158babcb7902203ed73476ccf901db34825ea524d4a36a52b5e5f97e1abf7"},
      {"fonts/fa-light-300.eot", "7573b9779a44fd22159a0dce86fa382aef4972d8de0e2a07d946f9e0fd5a503a"},
      {"fonts/fa-light-300.otf", "4df89d35af1f1e3a6252b3dc4dab623d25b045a152f46a6b49d803837b820844"},
      {"fonts/fa-light-300.svg", "549b90c0ac6d49f9f099a5a64c7cf5f45a06d078df1970455b37bcfd5737f7c9"},
      {"fonts/fa-light-300.ttf", "7f2790a7b026255c62f7de341e4a748aa407c80f2cffaedae77109b26052e801"},
      {"fonts/fa-light-300.woff2", "40dabbb5d4b294d8f1ffb165f745885b4d6a0c3cfaef81bd0a3011ef0950016a"},
      {"fonts/fa-light-300.woff", "ec5f73a2fab258c314b4953a7166adb047076dd0351d9fcb537c903d040202d0"},
      {"fonts/fa-solid-900.eot", "8d3ce0ca57318bc8fcdeea4a1de35f5ff3c9b4e2d1d785fd109ef8b7b0e9c80d"},
      {"fonts/fa-solid-900.otf", "3ffd60a86718be1578adecf6fc32d4a42ab4d4219b333d5dc315042b2355d2e4"},
      {"fonts/fa-solid-900.svg", "92449c140306a92d7bb94c6807f8d5a51e37b17d975bfbbf942d37ddc3966cd0"},
      {"fonts/fa-solid-900.ttf", "aa3cd6c84b2259be8c7b1e77513bb601790955bbdb09b4357b2ab293fc6ca43e"},
      {"fonts/fa-solid-900.woff2", "13862fa8d2f3167099462a350c1703fdff863697795f395bfe853cf202f3693c"},
      {"fonts/fa-solid-900.woff", "dfd18e1ff574159a31de6c089769d02f2461cb782a30eb0519e517ab2e60c1c0"},
      {"fonts/fontsplaceholder", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"},
      {"fonts/Light.woff2", "36b86832422c8b2f8eb7a0de635369c10fcebbeb8d3a0f80edeacf8252bfd6da"},
      {"fonts/Main-Bold.woff2", "b6aa9d23eac053c594937da212ff1193477c943622e0a8a874ba806aa44fb115"},
      {"fonts/Main-Bold.woff", "d8abf5f44fb142033bb2fdc60afa9251808073946369fb43047f080d25dff71d"},
      {"fonts/Main-Light.woff2", "c57bb8bc505a2080507c616138d74dd15ac4763ef3a600f1210752f845f77e55"},
      {"fonts/Main-Light.woff2", "df1831d49aa63e03d08065c7c2a837dd7b8519c90b2167b87e5da095e815c28b"},
      {"fonts/Main-Light.woff", "79aeb3775097f22a1fe9c8138514fc5a9798ff80fd1016ef1a7670f0ea270dc1"},
      {"fonts/Main-Medium.woff2", "14de32049b8551895adb408cbe87fe1b440421a71fba2f5d7e3ff27035603689"},
      {"fonts/Main-Medium.woff", "23618abc19b8bceae0aba7d08325ec8673d29452f7e7b442607811e7ac3bf97a"},
      {"fonts/Main-Medium.woff2", "d8f715027b75ccd783b1abdbc2446be931cc15d6cb832da2b5b036fbf47c7aeb"},
      {"fonts/Main-Regular.woff2", "487fd81b0f770e108d22802efef849f55f428b5e467b5113c591b2a3cd2640fc"},
      {"fonts/Main-Regular.woff2", "cb2441ad1ee8aed98415472ee2d0a9c7be1c8bef828582c83028a980fc57607b"},
      {"fonts/Main-Regular.woff", "a03f2b82c461d7438f84423fadc2aee1bae06de415974c7b94b8e75e7f5cb3b4"},
      {"fonts/Manrope-Bold.woff2", "b6aa9d23eac053c594937da212ff1193477c943622e0a8a874ba806aa44fb115"},
      {"fonts/Manrope-Light.woff2", "df1831d49aa63e03d08065c7c2a837dd7b8519c90b2167b87e5da095e815c28b"},
      {"fonts/Manrope-Medium.woff2", "14de32049b8551895adb408cbe87fe1b440421a71fba2f5d7e3ff27035603689"},
      {"fonts/Manrope-Regular.woff2", "cb2441ad1ee8aed98415472ee2d0a9c7be1c8bef828582c83028a980fc57607b"},
      {"fonts/Medium.woff2", "1b498b959e5b7decbf9185803591d25bc1fbf83e798372ed30d32d5c79d82ff6"},
      {"fonts/Mono.woff2", "80a5dc9ee5c98aa278db4d618d253a1a9de8cfd5ff9d43a7a9cf41cbc4b6ce78"},
      {"fonts/osb.woff", "e5105fe1a38e654f05da82f674bedfbb9c7c7246e57441fb5e20be359d0a2317"},
      {"fonts/osr.woff2", "be9cff1da958624fe2f11815f22f2d7bcb49a295307b5712db68f701886c6752"},
      {"fonts/osr.woff", "efb1e1154608d09765a35bfdedc9ec596e3d51b7df2fcf1ffeaddddbe12aa12f"},
      {"fonts/Regular.woff2", "d612f1212b452af07f1a5defb2b672e76a91f7139e7499fa48bb9b2b985c22d6"},
      {"images/admin/avatar.png", "d9f8d2deb81c38c839c6a3d523dae979c6a23c042d7a4424fe1d5899206e17ed"},
      {"images/admin/avatar.svg", "130cde3c107807855da2140e08d8df24f303bd72a83aa3bd6857d0982f584d1c"}
    ]
    # Lockfiles of the package managers earlier templates used.
    @legacy_backend_lockfiles ~w(assets/backend/yarn.lock assets/backend/package-lock.json)
    @backend_package "assets/backend/package.json"
    @backend_vite_config "assets/backend/vite.config.js"
    @backend_workspace "assets/backend/pnpm-workspace.yaml"
    @backend_lockfile "assets/backend/pnpm-lock.yaml"
    # Packages the code editor loads once: with two copies of
    # @codemirror/language its code shows unhighlighted
    @single_editor_packages ~w(@codemirror/language @codemirror/state @codemirror/view @lezer/common @lezer/highlight)

    # The legacy EuropaCSS build's config files as earlier templates wrote
    # them, compared without whitespace. The native build reads neither: one
    # still like this is removed, a site's own is kept with a notice.
    @legacy_postcss_configs [
      "module.exports={plugins:[require('@brandocms/europacss'),require('autoprefixer')()]}",
      ~S"""
      // Europa's at-rules write rules and declarations with no source file of their
      // own: the base styles it parses from normalize.css, the output of @space,
      // @font and the like. Vite resolves a declaration's url() from its file, and
      // warns that "a PostCSS plugin did not pass the `from` option" when there is
      // none. They belong to the file whose at-rule wrote them, so each takes the
      // source of the nearest node around it that has one.
      const sourceFromFile = () => ({
        postcssPlugin: 'brando-source-from-file',
        OnceExit(root) {
          root.walk(node => {
            if (node.source?.input?.file) return
            let parent = node.parent
            while (parent && !parent.source?.input?.file) parent = parent.parent
            if (parent) node.source = parent.source
          })
        }
      })
      sourceFromFile.postcss = true

      module.exports = {
        plugins: [
          require('@brandocms/europacss'),
          require('autoprefixer')(),
          sourceFromFile()
        ]
      }
      """
    ]
    @legacy_europa_configs [
      "module.exports=require('@brandocms/brandojs/europa.config.js')",
      "module.exports=require('brandojs/europa.config.js')",
      "module.exports=require('../../../../brando/assets/europa.config.js')"
    ]
    @legacy_europa_files [
      {"assets/backend/postcss.config.cjs", @legacy_postcss_configs},
      {"assets/backend/europa.config.cjs", @legacy_europa_configs},
      {"assets/backend/europa.config.js", @legacy_europa_configs}
    ]

    @doc """
    Brings an existing `assets/backend` up to the current template.

    The template's package versions, `engines` and `packageManager` replace
    the application's (its own extra packages, scripts and BrandoJS source
    stay), `vite.config.js` is replaced, files the template retired and
    yarn/npm lockfiles are removed (the files earlier templates put in
    `assets/backend/public`, which the admin build no longer copies, among
    them: the favicon, an avatar and the admin's fonts), the settings of `package.json`'s `pnpm`
    field, which pnpm 11 stopped reading, move to `pnpm-workspace.yaml` beside
    what it sets (a setting it has no place for stays, with a notice), and the Dockerfile's `assets_backend`
    stage becomes the template's pnpm stage, with an older or missing
    `# syntax=` directive moved to the template's; an older `twined/fehn` image
    in its `deps` stage is named in a notice, not changed. The legacy
    EuropaCSS build's `postcss.config.cjs` and `europa.config.cjs` are removed
    when they are an earlier template's, unchanged. CSS and every other existing file are kept,
    with a notice for legacy at-rules they use; missing template files,
    `europa.json5` among them, are created. A notice names the code editor's
    packages that `pnpm-lock.yaml` holds in more than one version.
    """
    def upgrade(igniter, project) do
      Templates.manifest()
      |> Enum.filter(fn {_format, _source, target} -> String.starts_with?(target, "assets/backend/") end)
      |> Enum.reduce(igniter, &upgrade_asset(&1, &2, project))
      |> move_pnpm_settings(not Igniter.exists?(igniter, @backend_workspace))
      |> notice_workspace_gaps(@backend_workspace)
      |> notice_legacy_build_lists()
      |> remove_files(@retired_backend_files ++ @legacy_backend_lockfiles)
      |> retire_backend_public()
      |> retire_legacy_europa_files()
      |> notice_legacy_css()
      |> notice_editor_copies()
      |> upgrade_dockerfile()
      |> Igniter.add_notice("""
      Review the assets/backend diff, then install and build the admin with pnpm:

          mix brando.assets.setup --backend-only

      The admin's CSS now builds with the native EuropaCSS compiler, which pnpm installs from npm
      (@brandocms/europacss-cli and @brandocms/vite-plugin-europacss; "Native EuropaCSS" in Brando's
      guides/migrating_from_053.md). Check the application's own admin CSS with

          cd assets/backend && pnpm exec europa migrate css/app.css --from 1.0.0-beta.6 --config europa.json5 --check

      Commit the assets/backend/pnpm-lock.yaml it writes; the Docker build installs from it.
      """)
    end

    defp upgrade_asset({_format, _source, target} = file, igniter, project) do
      cond do
        not Igniter.exists?(igniter, target) ->
          plan_asset(file, igniter, project)

        target == @backend_package ->
          upgrade_package(igniter, file, project)

        target == @backend_vite_config ->
          replace_file(igniter, target, template_contents(file, project, brando_version(igniter)))

        true ->
          igniter
      end
    end

    # The template's vite.config.js, which the upgrade writes, no longer copies
    # assets/backend/public: an earlier template's files there go, and a
    # site's own are named, as the admin build stops shipping them.
    defp retire_backend_public(igniter) do
      igniter = Igniter.include_glob(igniter, "assets/backend/public/**/*")

      {retired, own} =
        igniter.rewrite
        |> Rewrite.sources()
        |> Enum.filter(&String.starts_with?(&1.path, "assets/backend/public/"))
        |> Enum.sort_by(& &1.path)
        |> Enum.split_with(fn source ->
          path = String.replace_prefix(source.path, "assets/backend/public/", "")
          {path, sha256(Rewrite.Source.get(source, :content))} in @retired_backend_public
        end)

      igniter = Enum.reduce(retired, igniter, &Igniter.rm(&2, &1.path))

      case own do
        [] ->
          igniter

        own ->
          Igniter.add_notice(igniter, """
          The admin's vite.config.js now sets `publicDir: false`, so its build no longer copies
          assets/backend/public into priv/static, where those files landed at the root, over the site's own.
          These are not files Brando's templates wrote, so they were kept:

          #{Enum.map_join(own, "\n", &"  #{&1.path}")}

          Move any the site serves to assets/frontend/public, which the frontend build copies to priv/static,
          and delete the rest.
          """)
      end
    end

    defp sha256(contents), do: :sha256 |> :crypto.hash(contents) |> Base.encode16(case: :lower)

    defp retire_legacy_europa_files(igniter) do
      Enum.reduce(@legacy_europa_files, igniter, &retire_legacy_europa_file/2)
    end

    defp retire_legacy_europa_file({path, previous}, igniter) do
      if Igniter.exists?(igniter, path) do
        {igniter, contents} = read_file(igniter, path)

        if without_whitespace(contents) in Enum.map(previous, &without_whitespace/1),
          do: Igniter.rm(igniter, path),
          else: Igniter.add_notice(igniter, own_legacy_file_notice(path))
      else
        igniter
      end
    end

    defp without_whitespace(contents), do: String.replace(contents, ~r/\s/, "")

    defp own_legacy_file_notice("assets/backend/postcss.config.cjs" = path) do
      """
      #{path} is not one Brando's templates wrote, so it is kept. The admin's vite.config.js no longer \
      loads a PostCSS config: EuropaCSS runs as a Vite plugin and Lightning CSS adds vendor prefixes. Move \
      any plugin it still needs into vite.config.js's `css.postcss`, then delete it.
      """
    end

    defp own_legacy_file_notice(path) do
      """
      #{path} is not one Brando's templates wrote, so it is kept, but the admin now builds with \
      assets/backend/europa.json5, which extends Brando's preset. Move its settings there \
      (`pnpm exec europa migrate-config #{Path.basename(path)} -o converted.json5` converts static ones), then delete it.
      """
    end

    defp backend_stylesheets(igniter) do
      igniter = Igniter.include_glob(igniter, "assets/backend/css/**/*.css")

      sources =
        igniter.rewrite
        |> Rewrite.sources()
        |> Enum.filter(&String.starts_with?(&1.path, "assets/backend/css/"))
        |> Enum.sort_by(& &1.path)
        |> Enum.map(&{&1.path, Rewrite.Source.get(&1, :content)})

      {igniter, sources}
    end

    # Legacy EuropaCSS at-rules the native compiler rejects, in the
    # application's admin stylesheets outside comments (`/* */`: the compiler
    # takes no `//` comments).
    @removed_at_rules [
      {~r/@row\b/,
       "`@row`, which EuropaCSS no longer has: write out its 0.13 expansion (flex-wrap, child margin-left " <>
         "gutters and the nth-child resets) as \"Native EuropaCSS\" in Brando's guides/migrating_from_053.md " <>
         "shows; `gap` is not equivalent"},
      {~r/@container\s*;/, "`@container;`, which is now a CSS container query: use `@space container;`"}
    ]

    defp notice_legacy_css(igniter) do
      {igniter, sources} = backend_stylesheets(igniter)

      for {path, contents} <- sources, {pattern, advice} <- @removed_at_rules, reduce: igniter do
        igniter ->
          case contents |> without_comments() |> line_numbers(pattern) do
            [] -> igniter
            lines -> Igniter.add_notice(igniter, "#{path} (lines #{Enum.join(lines, ", ")}) uses #{advice}.")
          end
      end
    end

    # Each comment's characters become spaces, its line breaks kept. A string
    # (to its closing quote or the end of its line) is matched first, so a
    # `/*` in it starts no comment.
    defp without_comments(css) do
      Regex.replace(~r{"(?:\\.|[^"\\\n])*"?|'(?:\\.|[^'\\\n])*'?|/\*(?:.*?\*/|.*)}s, css, fn
        "/*" <> _ = comment -> String.replace(comment, ~r/[^\n]/, " ")
        string -> string
      end)
    end

    defp line_numbers(contents, pattern) do
      contents
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.filter(fn {line, _number} -> Regex.match?(pattern, line) end)
      |> Enum.map(&elem(&1, 1))
    end

    @doc """
    For `mix brando.migrate55`: a notice when `assets/backend/package.json`
    does not build the admin's CSS with Brando's native EuropaCSS packages
    (`Brando.EuropaCSS`), naming what differs and the two tasks that bring it
    to the template.
    """
    def notice_native_europa(igniter) do
      with true <- Igniter.exists?(igniter, @backend_package),
           {igniter, contents} = read_file(igniter, @backend_package),
           {:ok, %{} = package} <- Jason.decode(contents),
           [_ | _] = problems <- Brando.EuropaCSS.package_problems(package) do
        Igniter.add_notice(igniter, """
        assets/backend does not build the admin's CSS with Brando's native EuropaCSS packages yet:

        #{Enum.map_join(problems, "\n", &("  * " <> Brando.EuropaCSS.describe(&1)))}

        Bring it to the current template, then install and build the admin:

            mix brando.gen.backend --upgrade
            mix brando.assets.setup --backend-only

        "Admin assets" in Brando's guides/migrating_from_053.md describes both and the CSS changes the
        native compiler needs.
        """)
      else
        _ -> igniter
      end
    end

    defp read_file(igniter, path) do
      igniter = Igniter.include_existing_file(igniter, path)
      {igniter, igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)}
    end

    defp template_contents({format, source, target}, project, version) do
      template = Templates.contents(format, source)
      contents = if format == :eex, do: EEx.eval_string(template, Install.template_binding(project)), else: template

      # The template pins Brando's own version; a development version has no
      # npm release, so its admin takes BrandoJS from a checkout through Yalc.
      if target == @backend_package, do: BrandoJS.put_spec(contents, BrandoJS.spec(version)), else: contents
    end

    # The Brando version generated files pair with; tests assign another.
    defp brando_version(igniter), do: igniter.assigns[:brando_version] || Brando.version()

    defp replace_file(igniter, path, contents) do
      Igniter.update_file(igniter, path, &Rewrite.Source.update(&1, :content, contents))
    end

    defp remove_files(igniter, paths) do
      Enum.reduce(paths, igniter, fn path, igniter ->
        if Igniter.exists?(igniter, path), do: Igniter.rm(igniter, path), else: igniter
      end)
    end

    defp upgrade_package(igniter, file, project) do
      version = brando_version(igniter)
      template_json = template_contents(file, project, version)
      template = Jason.decode!(template_json)
      igniter = Igniter.include_existing_file(igniter, @backend_package)
      contents = igniter.rewrite |> Rewrite.source!(@backend_package) |> Rewrite.Source.get(:content)

      case Jason.decode(contents) do
        {:ok, current} when is_map(current) ->
          upgraded = upgrade_package_json(current, template)

          igniter =
            if upgraded == current,
              do: igniter,
              else: replace_file(igniter, @backend_package, encode_package(upgraded, [contents, template_json]))

          local_source_notice(igniter, BrandoJS.local_dependency(current), version)

        _ ->
          Igniter.add_issue(igniter, "#{@backend_package} must be a JSON object.")
      end
    end

    # A released Brando has a matching npm release of BrandoJS. An admin that
    # still takes it from a checkout keeps doing so until told otherwise.
    defp local_source_notice(igniter, spec, version) do
      if spec && not BrandoJS.development?(version) do
        Igniter.add_notice(igniter, """
        #{@backend_package} takes #{BrandoJS.package()} from a local source (#{spec}). Brando #{version}
        is published to npm with a matching BrandoJS; to install that instead, run

            mix brando.assets.setup --npm

        Keep the local source while you work on Brando itself.
        """)
      else
        igniter
      end
    end

    defp upgrade_package_json(current, template) do
      current
      |> merge_defaults(Map.take(template, ~w(name version type scripts)))
      |> Map.merge(Map.take(template, ~w(engines packageManager)))
      |> upgrade_dependencies(template)
    end

    # The template's versions win, BrandoJS's included, except when BrandoJS
    # comes from a local source (a Yalc copy, a link to a checkout) in either
    # section: that is the application's choice. BrandoJS stays in the section
    # that declares it.
    defp upgrade_dependencies(package, template) do
      brandojs = BrandoJS.package()
      local? = BrandoJS.local_dependency(package) != nil

      package =
        Enum.reduce(~w(dependencies devDependencies), package, fn key, package ->
          current = Map.drop(package[key] || %{}, @retired_backend_packages)
          Map.put(package, key, Map.merge(current, Map.delete(template[key] || %{}, brandojs)))
        end)

      case {local?, BrandoJS.sections(package)} do
        {true, _sections} -> package
        {false, []} -> put_in(package, ["dependencies", brandojs], BrandoJS.dependency(template))
        {false, sections} -> Enum.reduce(sections, package, &put_in(&2, [&1, brandojs], BrandoJS.dependency(template)))
      end
    end

    # pnpm 11 reads its settings from pnpm-workspace.yaml only. The settings
    # of package.json's `pnpm` field that have a place there move into it,
    # beside what the file already sets; the rest stay, named in a notice.
    # `created?`: this run wrote pnpm-workspace.yaml from the template.
    defp move_pnpm_settings(igniter, created?) do
      {igniter, contents} = read_file(igniter, @backend_package)

      with {:ok, %{"pnpm" => pnpm} = package} when is_map(pnpm) <- Jason.decode(contents),
           {[_ | _] = moved, settings, conflicts, unmapped} <- workspace_settings(pnpm) do
        package = if unmapped == %{}, do: Map.delete(package, "pnpm"), else: Map.put(package, "pnpm", unmapped)
        {igniter, workspace} = read_file(igniter, @backend_workspace)
        {workspace, kept} = merge_workspace(workspace, settings, created?)

        igniter
        |> replace_file(@backend_package, encode_package(package, [contents]))
        |> replace_file(@backend_workspace, workspace)
        |> Igniter.add_notice("""
        pnpm no longer reads package.json's `pnpm` field, so these settings moved from
        #{@backend_package} to #{@backend_workspace}:

        #{Enum.map_join(moved, "\n", fn {from, to} -> "    #{from} → #{to}" end)}
        """)
        |> notice_build_conflicts(conflicts)
        |> notice_kept_workspace_settings(kept)
        |> notice_unmapped_pnpm_settings(unmapped)
      else
        {[], _settings, _conflicts, unmapped} -> notice_unmapped_pnpm_settings(igniter, unmapped)
        _ -> igniter
      end
    end

    # Where pnpm-workspace.yaml takes each setting of package.json's `pnpm`
    # field (https://pnpm.io/settings): `allowBuilds` and the build-script
    # lists become `allowBuilds` entries, two settings are renamed, these keep
    # their name.
    @same_pnpm_settings ~w(overrides packageExtensions peerDependencyRules allowedDeprecatedVersions
                           patchedDependencies allowUnusedPatches requiredScripts supportedArchitectures
                           ignoredOptionalDependencies)
    # Each list with the `allowBuilds` value its packages take, in the order
    # a package in several is settled: not building wins.
    @build_lists [{"neverBuiltDependencies", false}, {"ignoredBuiltDependencies", false}, {"onlyBuiltDependencies", true}]

    # The moved keys, each with where it went; the workspace settings, as
    # `{key, value}`; the packages with contradicting build choices; and the
    # field's settings with no place there.
    defp workspace_settings(pnpm) do
      explicit = if entries?(pnpm["allowBuilds"]), do: [{"allowBuilds", pnpm["allowBuilds"]}], else: []
      build_lists = for {key, allowed} <- @build_lists, names?(pnpm[key]), do: {key, allowed}
      lists = Enum.map(build_lists, fn {key, allowed} -> {key, Map.new(pnpm[key], &{&1, allowed})} end)
      {builds, conflicts} = build_choices(explicit ++ lists)

      renamed = for {key, value} <- Enum.sort(pnpm), setting = workspace_setting(key, value), do: {key, setting}

      moved =
        Enum.map(explicit, fn {key, _builds} -> {key, "allowBuilds"} end) ++
          Enum.map(build_lists, fn {key, allowed} -> {key, "allowBuilds (#{allowed})"} end) ++
          Enum.map(renamed, fn {key, {to, _value}} -> {key, to} end)

      settings = if(builds == %{}, do: [], else: [{"allowBuilds", builds}]) ++ Enum.map(renamed, &elem(&1, 1))

      {moved, settings, conflicts, Map.drop(pnpm, Enum.map(moved, &elem(&1, 0)))}
    end

    # One `allowBuilds` value per package from `{source, %{name => value}}`
    # pairs: the first source's. A package a later source gives another value
    # is a conflict, `{name, value, source, [{dropped value, its source}]}`.
    defp build_choices(sources) do
      groups =
        Enum.group_by(
          for({source, entries} <- sources, {name, value} <- entries, do: {name, value, source}),
          &elem(&1, 0)
        )

      conflicts =
        for {name, [{_name, value, source} | rest]} <- Enum.sort(groups),
            dropped = for({_name, other, from} <- rest, other != value, do: {other, from}),
            dropped != [],
            do: {name, value, source, dropped}

      {Map.new(groups, fn {name, [{_name, value, _source} | _rest]} -> {name, value} end), conflicts}
    end

    defp names?(value), do: is_list(value) and Enum.all?(value, &is_binary/1)

    defp workspace_setting(key, value) when key in @same_pnpm_settings, do: {key, value}

    defp workspace_setting("updateConfig", %{"ignoreDependencies" => names} = config) when map_size(config) == 1,
      do: {"update", %{"ignoreDeps" => names}}

    defp workspace_setting("auditConfig", %{"ignoreGhsas" => ids} = config) when map_size(config) == 1,
      do: {"audit", %{"ignore" => ids}}

    defp workspace_setting(_key, _value), do: nil

    # Each setting the file lacks is added at its end. One it has as a block
    # of `name: value` entries gains the entries it lacks; an entry it has
    # takes the site's value when this run wrote the file from the template
    # (`created?`), and is the file's own otherwise. A setting written another
    # way is the file's own too. Returns the file and the settings it kept,
    # with the values that were not written.
    defp merge_workspace(contents, settings, created?) do
      {lines, added, kept} =
        Enum.reduce(settings, {String.split(contents, "\n"), [], []}, &merge_setting(&1, &2, created?))

      {lines |> Enum.join("\n") |> append_settings(added), kept}
    end

    # A `name: value` line in a block, not a list item or a comment
    @mapping_entry ~r/^\s+(?:'[^']*'|"[^"]*"|[^\s'"#-][^:#]*?)\s*:(\s|$)/

    # A top-level key's line, the key bare or quoted, then `rest`
    defp key_line(key, rest \\ ""), do: Regex.compile!(~S{^(['"]?)} <> Regex.escape(key) <> ~S"\1\s*:" <> rest)

    defp merge_setting({key, value} = setting, {lines, added, kept}, created?) do
      index = Enum.find_index(lines, &Regex.match?(key_line(key), &1))

      cond do
        is_nil(index) ->
          {lines, added ++ [setting], kept}

        entries?(value) and Regex.match?(key_line(key, ~S"\s*(#.*)?$"), Enum.at(lines, index)) and
            Enum.all?(block_entries(lines, index), fn {line, _offset} -> Regex.match?(@mapping_entry, line) end) ->
          {lines, own} = Enum.reduce(Enum.sort(value), {lines, %{}}, &merge_entry(&1, &2, index, created?))
          {lines, added, if(own == %{}, do: kept, else: kept ++ [{key, own}])}

        true ->
          {lines, added, kept ++ [setting]}
      end
    end

    defp append_settings(contents, []), do: contents

    defp append_settings(contents, added) do
      contents = if String.ends_with?(contents, "\n") or contents == "", do: contents, else: contents <> "\n"

      contents <>
        "\n# Moved from package.json's `pnpm` field\n" <>
        Enum.map_join(added, &(&1 |> yaml_lines() |> Enum.map_join(fn line -> line <> "\n" end)))
    end

    defp entries?(value), do: is_map(value) and Enum.all?(value, fn {_name, value} -> scalar?(value) end)

    defp scalar?(value), do: not is_map(value) and not is_list(value)

    # One `name: value` entry into the block of the setting on line `index`
    defp merge_entry({name, value}, {lines, own}, index, created?) do
      entries = block_entries(lines, index)
      line = entry_indent(entries) <> yaml_string(name) <> ": " <> yaml_scalar(value)
      pattern = ~r/^\s+(['"]?)#{Regex.escape(name)}\1\s*:\s*(.*?)\s*(?:\s#.*)?$/

      case Enum.find(entries, fn {entry, _offset} -> Regex.match?(pattern, entry) end) do
        nil ->
          {_entry, last} = List.last(entries, {nil, index})
          {List.insert_at(lines, last + 1, line), own}

        {entry, offset} ->
          [_, _, text] = Regex.run(pattern, entry)

          cond do
            unquote_yaml(text) == to_string(value) -> {lines, own}
            created? -> {List.replace_at(lines, offset, line), own}
            true -> {lines, Map.put(own, name, value)}
          end
      end
    end

    # The entry lines of the setting on line `index`, with their line indices
    defp block_entries(lines, index) do
      lines
      |> Enum.drop(index + 1)
      |> Enum.take_while(&(&1 == "" or String.match?(&1, ~r/^\s|^#/)))
      |> Enum.with_index(index + 1)
      |> Enum.filter(fn {line, _offset} -> String.match?(line, ~r/^\s+[^\s#]/) end)
    end

    defp entry_indent([{line, _offset} | _]), do: hd(Regex.run(~r/^\s+/, line))
    defp entry_indent([]), do: "  "

    defp unquote_yaml("'" <> rest), do: rest |> String.trim_trailing("'") |> String.replace("''", "'")
    defp unquote_yaml("\"" <> rest), do: String.trim_trailing(rest, "\"")
    defp unquote_yaml(text), do: text

    # A setting as block YAML. Strings are single-quoted; anything else nested
    # in a list is written as JSON, which YAML reads as a flow collection.
    defp yaml_lines({key, value}), do: yaml_lines(key, value, "")

    defp yaml_lines(key, value, indent) when is_map(value) and map_size(value) > 0 do
      [
        "#{indent}#{key}:"
        | value |> Enum.sort() |> Enum.flat_map(fn {name, v} -> yaml_lines(yaml_string(name), v, indent <> "  ") end)
      ]
    end

    defp yaml_lines(key, [_ | _] = value, indent),
      do: ["#{indent}#{key}:" | Enum.map(value, &"#{indent}  - #{yaml_scalar(&1)}")]

    defp yaml_lines(key, value, indent), do: ["#{indent}#{key}: #{yaml_scalar(value)}"]

    defp yaml_scalar(value) when is_binary(value), do: yaml_string(value)
    defp yaml_scalar(value), do: Jason.encode!(value)

    defp yaml_string(value), do: "'" <> String.replace(value, "'", "''") <> "'"

    defp notice_kept_workspace_settings(igniter, []), do: igniter

    defp notice_kept_workspace_settings(igniter, kept) do
      Igniter.add_notice(igniter, """
      #{@backend_workspace} already sets these, so it keeps its own values. These from package.json's
      `pnpm` field were not written; add any it should still have by hand:

      #{kept |> Enum.flat_map(&yaml_lines/1) |> Enum.map_join("\n", &("    " <> &1))}
      """)
    end

    defp notice_build_conflicts(igniter, []), do: igniter

    defp notice_build_conflicts(igniter, conflicts) do
      Igniter.add_notice(igniter, """
      package.json's `pnpm` field made contradicting build choices for these packages. allowBuilds
      takes one each: an allowBuilds entry wins over the build lists, and not building wins over
      building. Check that each is the one you want:

      #{Enum.map_join(conflicts, "\n", &("    " <> describe_build_conflict(&1)))}
      """)
    end

    defp describe_build_conflict({name, value, source, dropped}) do
      dropped = Enum.map_join(dropped, ", ", fn {other, from} -> "#{yaml_scalar(other)} from #{from}" end)
      "#{yaml_string(name)}: #{yaml_scalar(value)} (#{source}; dropped #{dropped})"
    end

    defp notice_unmapped_pnpm_settings(igniter, unmapped) when unmapped == %{}, do: igniter

    defp notice_unmapped_pnpm_settings(igniter, unmapped) do
      Igniter.add_notice(igniter, """
      pnpm no longer reads package.json's `pnpm` field, and this task knows no place in
      #{@backend_workspace} for these settings in it, so they stay in #{@backend_package}:

      #{unmapped |> Enum.sort() |> Enum.map_join("\n", fn {key, value} -> "    #{key}: #{Jason.encode!(value)}" end)}

      Write each in #{@backend_workspace} by hand in the form https://pnpm.io/settings gives it,
      then delete it from the field in #{@backend_package}.
      """)
    end

    # What an application's own pnpm-workspace.yaml needs and Brando's
    # template sets: a choice about each install script the template's
    # packages have (pnpm stops at one without), and the exemption that lets
    # Brando's packages install the day they are published
    @workspace_builds %{
      @backend_workspace => [{"esbuild", "true"}],
      "assets/frontend/pnpm-workspace.yaml" => [{"core-js", "false"}]
    }

    defp notice_workspace_gaps(igniter, path) do
      template = Templates.contents(:copy, path)
      {igniter, contents} = read_file(igniter, path)

      builds = setting(contents, "allowBuilds")
      exemptions = setting(contents, "minimumReleaseAgeExclude")

      missing_builds = Enum.reject(@workspace_builds[path], fn {name, _choice} -> build_choice?(builds, name) end)

      exempt? = exemptions =~ ~r/(^|[\s\[,-])['"]?@brandocms\/\*['"]?\s*([,\]]|$)/m

      lines =
        if(missing_builds == [],
          do: [],
          else: ["allowBuilds:" | Enum.map(missing_builds, fn {name, choice} -> "  #{yaml_string(name)}: #{choice}" end)]
        ) ++ if(exempt?, do: [], else: ["minimumReleaseAgeExclude:", "  - '@brandocms/*'"])

      if contents == template or lines == [] do
        igniter
      else
        Igniter.add_notice(igniter, """
        #{path} is your own, and lacks what Brando's template sets: a choice about each install script
        Brando's packages run (pnpm stops at one it has none for), and the exemption from pnpm's one-day
        wait that lets Brando's packages install the day they are published. Add:

        #{Enum.map_join(lines, "\n", &("    " <> &1))}
        """)
      end
    end

    # A lockfile that resolved the editor's packages at different times can
    # hold two versions of one; every dependent's range takes the newer. Package
    # keys are quoted (`'@codemirror/language@6.12.2':`), or start with a slash
    # in a lockfile from pnpm 8.
    defp notice_editor_copies(igniter) do
      if Igniter.exists?(igniter, @backend_lockfile) do
        {igniter, lockfile} = read_file(igniter, @backend_lockfile)

        case Enum.flat_map(@single_editor_packages, &locked_copies(lockfile, &1)) do
          [] ->
            igniter

          copies ->
            Igniter.add_notice(igniter, """
            #{@backend_lockfile} holds more than one version of #{Enum.join(copies, ", ")}, and the admin's
            code editor then shows code unhighlighted. After mix brando.assets.setup, dedupe the lockfile
            and build the admin again, since the setup built it with both copies:

                cd assets/backend && pnpm dedupe && pnpm build
            """)
        end
      else
        igniter
      end
    end

    defp locked_copies(lockfile, package) do
      versions =
        ~r/^  ['\/]#{Regex.escape(package)}@([^':(]+)/m
        |> Regex.scan(lockfile, capture: :all_but_first)
        |> List.flatten()
        |> Enum.uniq()

      if length(versions) > 1, do: ["#{package} (#{Enum.join(versions, ", ")})"], else: []
    end

    defp build_choice?(builds, name),
      do: builds =~ ~r/(^|[\s{,])['"]?#{Regex.escape(name)}['"]?\s*:\s*(true|false)\b/

    # pnpm reads `allowBuilds` and ignores the build-script lists before it. A
    # site's own file that still sets one is not rewritten: the notice names
    # each, with the `allowBuilds` entries that replace it and that the file
    # lacks.
    defp notice_legacy_build_lists(igniter) do
      {igniter, contents} = read_file(igniter, @backend_workspace)
      lines = String.split(contents, "\n")
      lists = for {key, allowed} <- @build_lists, Enum.any?(lines, &Regex.match?(key_line(key), &1)), do: {key, allowed}
      builds = setting(contents, "allowBuilds")

      missing =
        for {key, allowed} <- Enum.reverse(lists),
            name <- list_names(setting(contents, key)),
            not build_choice?(builds, name),
            into: %{},
            do: {name, allowed}

      keys = Enum.map_join(lists, ", ", &elem(&1, 0))

      cond do
        lists == [] ->
          igniter

        missing == %{} ->
          Igniter.add_notice(igniter, """
          #{@backend_workspace} sets #{keys}, which pnpm no longer reads: it reads allowBuilds, which has
          an entry for each package already. Delete #{keys}.
          """)

        true ->
          Igniter.add_notice(igniter, """
          #{@backend_workspace} sets #{keys}, which pnpm no longer reads: it reads allowBuilds. Delete
          #{keys}, and add the allowBuilds entries the file lacks in their place:

          #{{"allowBuilds", missing} |> yaml_lines() |> Enum.map_join("\n", &("    " <> &1))}
          """)
      end
    end

    # The names of a list setting's value as `setting/2` gives it, in block or
    # flow style
    defp list_names(text) do
      text
      |> String.split(["\n", ","])
      |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("[") |> String.trim_trailing("]") |> String.trim()))
      |> Enum.map(&(&1 |> String.replace_prefix("-", "") |> String.trim() |> unquote_yaml()))
      |> Enum.reject(&(&1 == ""))
    end

    # A top-level setting's value as text, without comments: the rest of its
    # line (a flow collection, `{esbuild: true}`) and the indented lines under
    # it. Enough to find an entry; not a YAML parser.
    defp setting(contents, key) do
      contents
      |> String.split("\n")
      |> Enum.map(&String.replace(&1, ~r/\s+#.*$|^#.*$/, ""))
      |> Enum.drop_while(&(not Regex.match?(key_line(key), &1)))
      |> case do
        [] ->
          ""

        [first | rest] ->
          block = Enum.take_while(rest, &(&1 == "" or String.match?(&1, ~r/^\s/)))
          Enum.join([String.replace(first, key_line(key), "") | block], "\n")
      end
    end

    @doc false
    # The Dockerfile's `assets_backend` stage, from its FROM line up to the
    # comment block before the next stage.
    def dockerfile_stage(contents, stage) do
      lines = String.split(contents, "\n")
      start = Enum.find_index(lines, &Regex.match?(~r/^FROM\s.*\sAS\s+#{stage}\s*$/i, &1))

      if start do
        next =
          Enum.find_index(Enum.drop(lines, start + 1), &String.starts_with?(&1, "FROM ")) || length(lines) - start - 1

        stop = start + 1 + next

        stop =
          lines
          |> Enum.slice(start..(stop - 1)//1)
          |> Enum.reverse()
          |> Enum.take_while(&(String.trim(&1) == "" or String.starts_with?(String.trim(&1), "#")))
          |> length()
          |> then(&(stop - &1))

        {Enum.take(lines, start), Enum.slice(lines, start..(stop - 1)//1), Enum.drop(lines, stop)}
      end
    end

    defp upgrade_dockerfile(igniter) do
      if Igniter.exists?(igniter, "Dockerfile") do
        igniter = Igniter.include_existing_file(igniter, "Dockerfile")
        current = igniter.rewrite |> Rewrite.source!("Dockerfile") |> Rewrite.Source.get(:content)
        template = Templates.contents(:copy, "Dockerfile")
        {_, stage, _} = dockerfile_stage(template, "assets_backend")

        {igniter, contents} =
          case dockerfile_stage(current, "assets_backend") do
            {_before, ^stage, _rest} ->
              upgrade_dockerfile_syntax(igniter, current)

            {before, _old, rest} ->
              upgrade_dockerfile_syntax(igniter, Enum.join(before ++ stage ++ rest, "\n"))

            nil ->
              {Igniter.add_warning(
                 igniter,
                 "The Dockerfile has no assets_backend stage; build the admin with pnpm as Brando's Dockerfile template does."
               ), current}
          end

        {igniter, contents} = upgrade_frontend_image(igniter, contents, stage_image(template, "assets_backend"))
        igniter = notice_build_image(igniter, stage_image(contents, "deps"), stage_image(template, "deps"))
        if contents == current, do: igniter, else: replace_file(igniter, "Dockerfile", contents)
      else
        igniter
      end
    end

    @dockerfile_syntax "docker/dockerfile:1"

    # The template's assets_backend stage copies .yalc only when it exists
    # (`COPY assets/backend/.yal[c] ./.yalc/`). Old Dockerfile frontends
    # (1.0, the 1.1 releases, the experimental tags) fail or may fail a COPY
    # wildcard that matches nothing, so such a `# syntax=` directive, or a
    # missing one, moves to the template's. A leading byte order mark would
    # hide the first line's directive, and BuildKit strips it only there.
    defp upgrade_dockerfile_syntax(igniter, contents) do
      lines = contents |> String.trim_leading("\uFEFF") |> String.split("\n")
      directives = Enum.take_while(lines, &Regex.match?(~r/^#\s*\w+\s*=/, &1))
      syntax = Enum.find_index(directives, &Regex.match?(~r/^#\s*syntax\s*=/i, &1))

      frontend = syntax && directives |> Enum.at(syntax) |> String.split("=", parts: 2) |> List.last() |> String.trim()

      cond do
        is_nil(frontend) ->
          # Directives end at the first other line, a blank one included, so
          # the blank line separating them goes only before other content.
          separator = if directives == [] and hd(lines) != "", do: [""], else: []
          head = ["# syntax=#{@dockerfile_syntax}" | separator]
          {syntax_notice(igniter, "had no syntax directive"), Enum.join(head ++ lines, "\n")}

        old_dockerfile_frontend?(frontend) ->
          lines = List.replace_at(lines, syntax, "# syntax=#{@dockerfile_syntax}")
          {syntax_notice(igniter, "declared #{frontend}"), Enum.join(lines, "\n")}

        Regex.match?(~r{^(docker\.io/)?docker/dockerfile:}, frontend) ->
          {igniter, contents}

        true ->
          {Igniter.add_notice(igniter, """
           The Dockerfile builds with the Dockerfile frontend #{frontend}, which this task keeps. Its assets_backend stage copies \
           assets/backend/.yalc only when it exists (`COPY assets/backend/.yal[c] ./.yalc/`), which needs a frontend \
           that skips a COPY wildcard matching nothing, as # syntax=#{@dockerfile_syntax} does.
           """), contents}
      end
    end

    # docker/dockerfile 1.0 and the experimental channel's early tags.
    defp old_dockerfile_frontend?(frontend) do
      case Regex.run(~r{^(?:docker\.io/)?docker/dockerfile:([^@\s]+)}, frontend) do
        [_, tag] -> Regex.match?(~r/^(1\.[01]([.-].*)?|.*experimental.*)$/, tag)
        nil -> false
      end
    end

    defp syntax_notice(igniter, was) do
      Igniter.add_notice(
        igniter,
        "The Dockerfile now builds with # syntax=#{@dockerfile_syntax} (it #{was}): the assets_backend stage's optional .yalc COPY needs it."
      )
    end

    # The deps stage's fehn image decides the Elixir the release compiles on and
    # the Ubuntu release, so the glibc and OpenSSL, it runs on. The right image
    # depends on the server's Ubuntu, so this only reports an older tag.
    defp notice_build_image(igniter, current, wanted) do
      with {:ok, have} <- fehn_version(current),
           {:ok, want} <- fehn_version(wanted),
           true <- have < want do
        Igniter.add_notice(igniter, """
        The Dockerfile's deps stage builds on #{current}, older than the #{wanted} of Brando's Dockerfile, and this task does not change FROM lines. \
        An image with Elixir older than 1.18 cannot compile Brando: change the line to the variant for the server's Ubuntu release, \
        #{wanted} (or #{wanted}-noble) for Ubuntu 24.04, #{wanted}-jammy for Ubuntu 22.04 or #{wanted}-focal for Ubuntu 20.04, \
        whose Elixir and OTP are older than Brando's toolchain.#{server_notice(have, want, current, wanted)} \
        See "The Docker build" in Brando's guides/deployment.md.
        """)
      else
        _ -> igniter
      end
    end

    defp server_notice({have_major, _}, {want_major, _}, current, wanted) when have_major < want_major do
      " #{current} is Ubuntu 20.04 or older: on a 20.04 server use #{wanted}-focal and pin its Elixir and OTP, " <>
        "or better, upgrade the server to Ubuntu 22.04 or 24.04."
    end

    defp server_notice(_have, _want, _current, _wanted), do: ""

    defp fehn_version(image) when is_binary(image) do
      case Regex.run(~r{^(?:docker\.io/)?twined/fehn:(\d+)\.(\d+)(?:-[a-z]+)?$}, image) do
        [_, major, minor] -> {:ok, {String.to_integer(major), String.to_integer(minor)}}
        nil -> :error
      end
    end

    defp fehn_version(_image), do: :error

    @movable_node ~r/^node:(\d+(?:\.\d+)*)(-(?:alpine|slim|bookworm|bullseye|bookworm-slim|bullseye-slim))?$/

    # The frontend is the site's own build. Its stage moves up to the admin's
    # Node major when the frontend's `engines.node` allows it (or has none),
    # for the image variants published for every major.
    defp upgrade_frontend_image(igniter, contents, wanted) do
      with image when is_binary(image) <- stage_image(contents, "assets_frontend"),
           {:ok, major} <- node_major(wanted),
           true <- older_node?(image, major) do
        range =
          case Regex.run(@movable_node, image) do
            [_, _version | _variant] -> frontend_node_range(igniter, major)
            nil -> {igniter, :kept, unmovable_reason(image)}
          end

        frontend_image(range, contents, image, wanted, major)
      else
        _ -> {igniter, contents}
      end
    end

    # A `node:<version>` image below `major`, or an image that is not one.
    defp older_node?(image, major) do
      case node_major(image) do
        {:ok, current} -> current < major
        :error -> true
      end
    end

    defp unmovable_reason("node:" <> _ = image) do
      if String.contains?(image, "@"),
        do: "It is pinned to a digest, which names one Node release.",
        else: "Its variant may not be published for newer Node majors."
    end

    defp unmovable_reason(_image), do: "It does not build on a `node:<version>` image this task can move."

    defp frontend_image({igniter, :allowed, reason}, contents, image, _wanted, major) do
      variant =
        case Regex.run(@movable_node, image) do
          [_, _version, variant] -> variant
          _no_variant -> ""
        end

      upgraded =
        Regex.replace(frontend_from(), contents, fn _line, from, _image, rest ->
          "#{from}node:#{major}#{variant}#{rest}"
        end)

      frontend_image_notice(igniter, upgraded, image, stage_image(upgraded, "assets_frontend"), reason)
    end

    defp frontend_image({igniter, :kept, reason}, contents, image, wanted, _major) do
      {Igniter.add_notice(igniter, """
       The Dockerfile's assets_frontend stage still builds on #{image}: this task updates only the assets_backend stage, which builds on #{wanted}.
       #{reason} Update that stage's FROM line once the frontend builds on #{wanted}.
       """), contents}
    end

    defp frontend_image_notice(igniter, contents, image, image, _reason), do: {igniter, contents}

    defp frontend_image_notice(igniter, contents, old, new, reason) do
      {Igniter.add_notice(igniter, """
       The Dockerfile's assets_frontend stage now builds on #{new} (was #{old}), the Node the admin builds on: #{reason}.
       Build the frontend with that Node before deploying.
       """), contents}
    end

    defp frontend_from, do: ~r/^(FROM\s+(?:--platform=\S+\s+)?)(\S+)(\s+AS\s+assets_frontend\s*)$/im

    defp node_major(image) do
      case Regex.run(~r/^node:(\d+)/, image || "") do
        [_, major] -> {:ok, String.to_integer(major)}
        nil -> :error
      end
    end

    @frontend_package "assets/frontend/package.json"

    defp frontend_node_range(igniter, major) do
      if Igniter.exists?(igniter, @frontend_package) do
        igniter = Igniter.include_existing_file(igniter, @frontend_package)
        package = igniter.rewrite |> Rewrite.source!(@frontend_package) |> Rewrite.Source.get(:content)
        node_range_status(igniter, Jason.decode(package), major)
      else
        {igniter, :kept, "There is no #{@frontend_package} to check its Node versions against."}
      end
    end

    defp node_range_status(igniter, {:ok, %{"engines" => %{"node" => range}}}, major) when is_binary(range) do
      case Mix.Brando.Igniter.NodeRange.allows_major?(range, major) do
        {:ok, true} ->
          {igniter, :allowed, "#{@frontend_package} allows it (engines.node #{inspect(range)})"}

        {:ok, false} ->
          {igniter, :kept,
           "#{@frontend_package} requires Node #{inspect(range)} (engines.node), which excludes Node #{major}."}

        :error ->
          {igniter, :kept, "This task cannot read #{@frontend_package}'s engines.node #{inspect(range)}."}
      end
    end

    defp node_range_status(igniter, {:ok, package}, _major) when is_map(package),
      do: {igniter, :allowed, "#{@frontend_package} sets no engines.node"}

    defp node_range_status(igniter, _package, _major),
      do: {igniter, :kept, "This task cannot read #{@frontend_package}."}

    defp stage_image(contents, stage) do
      contents
      |> String.split("\n")
      |> Enum.find_value(fn line ->
        case Regex.run(~r/^FROM\s+(?:--platform=\S+\s+)?(\S+)\s+AS\s+#{stage}\s*$/i, line) do
          [_, image] -> image
          _ -> nil
        end
      end)
    end

    defp plan_asset({_format, source, target} = file, igniter, project) do
      cond do
        Path.extname(target) == ".ico" ->
          binary_asset(igniter, source, target)

        kept_when_present?(target) && Igniter.exists?(igniter, target) ->
          plan_present_asset(file, igniter, project)

        target == @backend_package ->
          Files.create(igniter, target, template_contents(file, project, brando_version(igniter)))

        true ->
          Install.copy(igniter, file, project)
      end
    end

    @kept_when_present ["package.json", "pnpm-workspace.yaml"]

    defp kept_when_present?(target),
      do: Path.basename(target) in @kept_when_present or target == "assets/frontend/europa.json5"

    defp plan_present_asset({_format, _source, target} = file, igniter, project) do
      case Path.basename(target) do
        "package.json" ->
          merge_package(igniter, target, template_contents(file, project, brando_version(igniter)))

        # pnpm edits it too (the exemptions `minimumReleaseAge` asks for), and
        # the application may have its own: an existing one is kept
        "pnpm-workspace.yaml" ->
          notice_workspace_gaps(igniter, target)

        # The site's theme (assets/frontend/europa.json5): every site edits
        # it, and a later template's starting set is no reason to replace it
        _theme ->
          igniter
      end
    end

    defp binary_asset(igniter, source, target) do
      contents = Templates.contents(:copy, source)

      if Igniter.exists?(igniter, target) do
        igniter = Igniter.include_existing_file(igniter, target)
        existing = igniter.rewrite |> Rewrite.source!(target) |> Rewrite.Source.get(:content)

        if existing == contents do
          igniter
        else
          Igniter.add_issue(
            igniter,
            "#{target} already contains a different binary asset. Review or move it before generating."
          )
        end
      else
        digest = :crypto.hash(:sha256, contents) |> Base.encode16(case: :lower)
        task = {"brando.assets.copy", [target, digest]}
        if task in igniter.tasks, do: igniter, else: Igniter.add_task(igniter, elem(task, 0), elem(task, 1))
      end
    end

    defp merge_package(igniter, path, defaults_json) do
      defaults = Jason.decode!(defaults_json)
      igniter = Igniter.include_existing_file(igniter, path)
      contents = igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)

      with {:ok, current} when is_map(current) <- Jason.decode(contents),
           true <-
             Enum.all?(
               ~w(dependencies devDependencies scripts pnpm),
               &(not Map.has_key?(current, &1) || is_map(current[&1]))
             ) do
        merged = merge_defaults(current, without_second_brandojs(defaults, current))

        igniter =
          if merged == current do
            igniter
          else
            Igniter.update_file(
              igniter,
              path,
              &Rewrite.Source.update(&1, :content, encode_package(merged, [contents, defaults_json]))
            )
          end

        notice_pnpm_field(igniter, path, current)
      else
        _ ->
          Igniter.add_issue(
            igniter,
            "#{path} must be a JSON object with object-valued dependency, script and pnpm settings."
          )
      end
    end

    defp notice_pnpm_field(igniter, path, %{"pnpm" => pnpm}) when map_size(pnpm) > 0 do
      Igniter.add_notice(igniter, """
      pnpm 11 no longer reads package.json's `pnpm` field, so pnpm ignores what #{path} sets there
      (#{pnpm |> Map.keys() |> Enum.sort() |> Enum.join(", ")}). Move it to #{Path.join(Path.dirname(path), "pnpm-workspace.yaml")}
      (`onlyBuiltDependencies` and `ignoredBuiltDependencies` become `allowBuilds`, true and false;
      https://pnpm.io/settings names the rest).
      """)
    end

    defp notice_pnpm_field(igniter, _path, _package), do: igniter

    # A package.json that declares BrandoJS in either section keeps that entry
    # alone, rather than gaining the template's in `dependencies` as well.
    defp without_second_brandojs(defaults, current) do
      if BrandoJS.dependency(current), do: without_brandojs(defaults), else: defaults
    end

    defp without_brandojs(package) do
      Enum.reduce(~w(dependencies devDependencies), package, fn key, package ->
        if is_map(package[key]), do: Map.update!(package, key, &Map.delete(&1, BrandoJS.package())), else: package
      end)
    end

    # Keys keep the order of the JSON documents they came from (the
    # application's file first), at every level; Jason would sort them. Keys in
    # neither document follow, sorted.
    defp encode_package(package, sources) do
      package
      |> order_like(Enum.map(sources, &Jason.decode!(&1, objects: :ordered_objects)))
      |> Jason.encode!(pretty: true)
      |> Kernel.<>("\n")
    end

    defp order_like(map, sources) when is_map(map) do
      known =
        sources
        |> Enum.flat_map(fn
          %Jason.OrderedObject{values: values} -> Enum.map(values, &elem(&1, 0))
          _other -> []
        end)
        |> Enum.uniq()
        |> Enum.filter(&Map.has_key?(map, &1))

      rest = map |> Map.keys() |> Enum.reject(&(&1 in known)) |> Enum.sort()

      (known ++ rest)
      |> Enum.map(fn key -> {key, order_like(map[key], Enum.map(sources, &child(&1, key)))} end)
      |> Jason.OrderedObject.new()
    end

    defp order_like(value, _sources), do: value

    defp child(%Jason.OrderedObject{} = object, key), do: object[key]
    defp child(_other, _key), do: nil

    defp merge_defaults(current, defaults) do
      Map.merge(defaults, current, fn _key, default, existing ->
        if is_map(default) && is_map(existing), do: merge_defaults(existing, default), else: existing
      end)
    end
  end
else
  defmodule Mix.Brando.Igniter.Assets do
    @moduledoc false
    # Revisit this source when the optional dependency becomes available.
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
