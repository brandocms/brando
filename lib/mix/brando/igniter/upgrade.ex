if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Brando.Igniter.Upgrade do
    @doc "Requests recompilation when optional Igniter support is removed."
    def __mix_recompile__?, do: not Code.ensure_loaded?(Igniter)

    @moduledoc false

    alias Mix.Brando.Igniter.AgentFiles
    alias Mix.Brando.Igniter.AIDependency
    alias Mix.Brando.Igniter.EncryptionSecret
    alias Mix.Brando.Igniter.Files
    alias Mix.Brando.Igniter.HMRDefault
    alias Mix.Brando.Igniter.Install.Configuration
    alias Mix.Brando.Igniter.Install.Migrations
    alias Mix.Brando.Igniter.Install.PhoenixStatic
    alias Mix.Brando.Igniter.LazyHTMLDependency
    alias Mix.Brando.Igniter.Project
    alias Mix.Brando.Igniter.Release
    alias Mix.Brando.Igniter.SoftDeleteRepo

    @legacy_definition ~r/^\s*defmodule\s+Mix\.Tasks\.Brando\.Upgrade\s+do\b/m
    @archive "priv/brando/legacy_tasks/brando.upgrade.ex.disabled"
    @legacy_templates "priv/templates/brando.migrate/legacy_upgrade_tasks"
    @minimum "0.54.0-dev"

    # Source recipes composed by the versioned hook, keyed by the target minor
    # version. 0.54 has no recipe here because pre-0.54 source must run
    # `mix brando.migrate54` before the dependency can compile.
    @recipes %{55 => "brando.migrate55"}
    @supported_minors Enum.sort([54 | Map.keys(@recipes)])

    # A separate task must remove the consumer module before the next Mix process
    # can resolve the library-owned brando.upgrade task. Never replace a loaded
    # task module or silently discard a consumer's customized upgrade logic.
    def prepare(igniter) do
      case find_consumer_task(igniter) do
        {:error, igniter} ->
          Igniter.add_notice(
            igniter,
            "No consumer-owned brando.upgrade task was found. Use mix brando.gen.migrations to plan framework migrations."
          )

        {:ok, {igniter, source}} ->
          retire(igniter, source)
      end
    end

    # The consumer's task is found by content under lib/. Looking the module up
    # (Igniter's find_module) resolves to Brando's own brando.upgrade task when
    # the application is not compiled, and sites kept the file in different
    # places (lib/mix/brando.upgrade.ex, lib/mix/tasks/...).
    defp find_consumer_task(igniter) do
      igniter = Igniter.include_glob(igniter, "lib/**/*.ex")

      igniter.rewrite
      |> Rewrite.sources()
      |> Enum.sort_by(& &1.path)
      |> Enum.find(&(String.starts_with?(&1.path, "lib/") and defines_legacy_task?(&1)))
      |> case do
        nil -> {:error, igniter}
        source -> {:ok, {igniter, source}}
      end
    end

    defp defines_legacy_task?(source) do
      Regex.match?(@legacy_definition, Rewrite.Source.get(source, :content))
    end

    defp retire(igniter, source) do
      contents = Rewrite.Source.get(source, :content)

      if recognized_legacy_task?(contents) do
        igniter = Files.create(igniter, @archive, contents)

        if igniter.issues == [] do
          igniter
          |> Igniter.rm(source.path)
          |> Igniter.add_notice("""
          Archived the recognized legacy task at #{@archive}.
          After accepting, run mix compile in a new invocation to remove its stale beam.
          Use mix brando.gen.migrations for framework migration files, or
          mix igniter.upgrade brando for versioned package upgrades.
          """)
        else
          igniter
        end
      else
        Igniter.add_issue(igniter, """
        #{source.path} defines a customized or unrecognized Mix.Tasks.Brando.Upgrade.
        Rename its module and task (for example MyApp.Upgrade), preserving your logic,
        then compile before using Igniter upgrades. No legacy task was removed.
        """)
      end
    end

    # Every version of the task Brando ever installed into an application is
    # kept verbatim under @legacy_templates; a match against any of them means
    # the file is Brando-owned and safe to archive.
    defp recognized_legacy_task?(contents) do
      fingerprint = normalized(contents)

      :brando
      |> Application.app_dir(@legacy_templates)
      |> Path.join("*.ex")
      |> Path.wildcard()
      |> Enum.any?(&(normalized(File.read!(&1)) == fingerprint))
    end

    defp normalized(contents), do: contents |> Sourceror.parse_string!() |> Sourceror.strip_meta()

    def migrations(igniter) do
      with {:ok, igniter, options} <- Configuration.namespace_options(igniter, igniter.args.options),
           {:ok, igniter, project} <- Project.discover(igniter, options) do
        refresh? = igniter.args.options[:refresh] == true

        igniter
        |> Migrations.plan(project, upgrade: true, refresh: refresh?)
        |> Igniter.add_notice("""
        Review and accept missing framework migrations, then run mix compile.
        Apply public migrations with mix brando.migrate (mix ecto.migrate does the same).
        For named environments, follow with mix brando.migrate --tenants.
        On a server, public migrations run before the new release starts: its code expects
        them, and with tenancy it reads the site registry at boot and stops until they have
        run. From the new release, run
          bin/#{project.otp_app} eval '#{inspect(project.app_module)}.ReleaseTasks.migrate()'
        before starting it (see the deployment guide).
        Historical migration file names and timestamps are preserved; no database operations were scheduled.
        #{existing_copies_notice(refresh?)}
        """)
      else
        {:error, %Igniter{} = igniter} -> igniter
        {:error, message} -> Igniter.add_issue(igniter, message)
      end
    end

    defp existing_copies_notice(true) do
      """
      With --refresh, existing copies whose code differs from Brando's current template are
      rewritten in place. Review the diff: a copy may have been edited on purpose.\
      """
    end

    defp existing_copies_notice(false) do
      """
      Existing copies are matched by name and left as they are. Run mix brando.migrations.check
      against the database you will migrate to list the copies that differ from Brando's
      current templates, run or not. Before a new server, a CI run or a fresh test database
      migrates from scratch, run mix brando.gen.migrations --refresh to rewrite every copy
      that differs: an old copy can stop an empty database from migrating.\
      """
    end

    def plan(igniter) do
      from = igniter.args.positional[:from]
      to = igniter.args.positional[:to]

      with {:ok, from_version} <- version(from),
           {:ok, to_version} <- version(to),
           :ok <- supported(from_version, to_version) do
        case find_consumer_task(igniter) do
          {:ok, {igniter, source}} ->
            Igniter.add_issue(
              igniter,
              "#{source.path} still owns brando.upgrade. Run mix brando.upgrade.prepare and compile before upgrading."
            )

          {:error, igniter} ->
            apply_version(igniter, from_version, to_version)
        end
      else
        {:error, message} -> Igniter.add_issue(igniter, message)
      end
    end

    defp apply_version(igniter, from, to) do
      if compare_versions(from, to) == :eq do
        Igniter.add_notice(
          igniter,
          "Brando is already at #{to}; use mix brando.gen.migrations to reconcile missing framework migration files."
        )
      else
        # Skills and the AGENTS.md link are added when missing and never
        # replace the application's copies. req_llm, optional since 0.55, is
        # added for an application whose config sets AI up, on every version
        # change: the 0.55 development builds that had it as Brando's own
        # dependency upgrade to a 0.55 prerelease without a recipe. lazy_html,
        # optional too, becomes a runtime dependency the same way: those
        # builds parsed HTML with Floki, beside phx.new's test-only lazy_html.
        # An application whose config.exs sets no hmr gets the installer's
        # `hmr: false` there, so only development loads from Vite.
        # Brando.Crypto's secret is read from BRANDO_ENCRYPTION_SECRET when
        # set, for an application that configures none.
        igniter
        |> compose_recipes(from, to)
        |> AIDependency.plan()
        |> LazyHTMLDependency.plan()
        |> hmr_default()
        |> EncryptionSecret.upgrade()
        |> AgentFiles.plan()
        |> installed_files()
        |> migrations()
      end
    end

    defp hmr_default(igniter), do: HMRDefault.plan(igniter, Igniter.Project.Application.app_name(igniter))

    # What `mix brando.install` writes today and an application installed
    # earlier may lack: Brando's soft-delete functions in the repo, which
    # every delete calls, `ico` in `static_paths/0` for the installed icons,
    # and a notice for each function the ReleaseTasks template has gained. Brando's repo is found without the rest of
    # discovery, which a second router or endpoint can stop; when discovery
    # fails, `migrations/1` reports it.
    defp installed_files(igniter) do
      igniter = SoftDeleteRepo.plan(igniter, igniter.args.options[:repo])

      with {:ok, igniter, options} <- Configuration.namespace_options(igniter, igniter.args.options),
           {:ok, igniter, project} <- Project.discover(igniter, options) do
        igniter
        |> Release.resave_notice(project)
        |> PhoenixStatic.icons(project)
      else
        _ -> igniter
      end
    end

    defp compose_recipes(igniter, from, to) do
      (from.minor + 1)..to.minor//1
      |> Enum.flat_map(&List.wrap(@recipes[&1]))
      |> Enum.reduce(igniter, &Igniter.compose_task(&2, &1, []))
    end

    @doc """
    Orders two Brando versions like `Version.compare/2`, except that a `dev`
    prerelease (`0.55.0-dev`) precedes every other prerelease of the same
    version as well as the release. Semantic versioning orders prerelease
    identifiers lexically, which would put `0.55.0-dev` after `0.55.0-beta.0`.
    """
    @spec compare_versions(Version.t() | String.t(), Version.t() | String.t()) :: :lt | :eq | :gt
    def compare_versions(left, right) when is_binary(left), do: compare_versions(Version.parse!(left), right)
    def compare_versions(left, right) when is_binary(right), do: compare_versions(left, Version.parse!(right))

    def compare_versions(%Version{} = left, %Version{} = right) do
      same_release? = {left.major, left.minor, left.patch} == {right.major, right.minor, right.patch}

      cond do
        not same_release? or left.pre == right.pre -> Version.compare(left, right)
        left.pre == ["dev"] -> :lt
        right.pre == ["dev"] -> :gt
        true -> Version.compare(left, right)
      end
    end

    # mix igniter.upgrade passes parsed %Version{} structs; a direct
    # mix brando.upgrade FROM TO passes strings. A nil FROM (Igniter's value
    # for a newly added dependency) is treated as a missing argument.
    defp version(%Version{} = version), do: {:ok, version}

    defp version(value) when is_binary(value) do
      case Version.parse(value) do
        {:ok, version} -> {:ok, version}
        :error -> {:error, "Expected semantic versions: mix brando.upgrade FROM TO; got #{inspect(value)}."}
      end
    end

    defp version(_),
      do:
        {:error,
         "Use mix brando.gen.migrations to copy missing framework migrations. Versioned upgrades require FROM TO arguments."}

    defp supported(from, to) do
      installed = Application.spec(:brando, :vsn) |> to_string() |> Version.parse!()

      cond do
        compare_versions(from, to) == :gt ->
          {:error,
           "Brando source downgrades are not supported. Restore the intended dependency and source revision explicitly."}

        compare_versions(to, installed) == :gt ->
          {:error,
           "The loaded Brando version is #{installed}; cannot apply source upgrades for #{to}. Update the dependency first."}

        compare_versions(from, @minimum) == :lt ->
          {:error,
           "Before upgrading from #{from}, follow guides/migrating_from_053.md and run mix brando.migrate54, then mix brando.migrate55. The automatic hook supports #{@minimum} and newer."}

        to.major != 0 or to.minor not in @supported_minors ->
          {:error,
           "This upgrade recipe covers the 0.#{Enum.join(@supported_minors, " and 0.")} development lines. #{to} requires a version-specific source upgrade recipe."}

        true ->
          :ok
      end
    end
  end
else
  defmodule Mix.Brando.Igniter.Upgrade do
    @moduledoc false
    # Revisit this source when the optional dependency becomes available.
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
