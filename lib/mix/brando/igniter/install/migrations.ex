if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Brando.Igniter.Install.Migrations do
    @doc "Requests recompilation when optional Igniter support is removed."
    def __mix_recompile__?, do: not Code.ensure_loaded?(Igniter)

    @moduledoc false

    alias Brando.Migration.TemplateDrift
    alias Mix.Brando.Igniter.Install
    alias Mix.Brando.Igniter.Install.Configuration
    alias Mix.Brando.Install.Templates

    def preflight(igniter) do
      igniter = Igniter.include_glob(igniter, "priv/repo/migrations/*.exs")

      sources =
        Enum.filter(igniter.rewrite.sources, fn {path, _} -> String.starts_with?(path, "priv/repo/migrations/") end)

      installed? = Enum.any?(sources, fn {path, _} -> Regex.match?(~r/^\d+_brando_/, Path.basename(path)) end)

      conflicts =
        if installed? do
          []
        else
          Enum.flat_map(sources, &authentication_conflicts/1)
        end

      if conflicts == [],
        do: {:ok, igniter},
        else:
          {:error,
           "Existing migrations already create users/users_tokens: #{Enum.join(conflicts, ", ")}. Brando owns these shared public tables. Integrate the existing authentication schema and its migration history explicitly before installing; the installer cannot rename or replace existing accounts."}
    end

    defp authentication_conflicts({path, source}) do
      quoted = Rewrite.Source.get(source, :content) |> Code.string_to_quoted!()
      {_, tables} = Macro.prewalk(quoted, [], &user_table/2)
      if tables == [], do: [], else: [path]
    end

    defp user_table({operation, _, [{:table, _, [name | _]} | _]} = node, found)
         when operation in [:create, :create_if_not_exists] and name in [:users, :users_tokens, "users", "users_tokens"],
         do: {node, [name | found]}

    defp user_table(node, found), do: {node, found}

    def plan(igniter, project, options \\ []) do
      igniter = Igniter.include_glob(igniter, "priv/repo/{migrations,tenant_migrations}/*.exs")
      {igniter, tenancy?} = tenancy?(igniter)

      files =
        Templates.manifest()
        |> Enum.filter(fn {_format, _source, target} ->
          migration_template?(target, options) and (tenancy? or not tenant_template?(target))
        end)
        |> Enum.sort_by(fn {_format, _, target} -> target end)

      {igniter, _installed} = Enum.reduce(files, {igniter, installed(igniter)}, &copy_missing(&1, &2, project, options))
      igniter
    end

    # The migrations in the sources, by directory: read once and kept as
    # templates are copied, not scanned again for each template
    defp installed(igniter) do
      igniter.rewrite.sources
      |> Map.keys()
      |> Enum.filter(&(Path.extname(&1) == ".exs"))
      |> Enum.group_by(&Path.dirname/1)
    end

    # Tenant migrations only run with named environments; `mix brando.setup.tenancy`
    # copies them when a site turns tenancy on.
    defp tenancy?(igniter) do
      case Configuration.read(igniter, :tenancy_mode) do
        {:ok, igniter, mode} -> {igniter, mode in [:single, :multi]}
        {:error, _message} -> {igniter, false}
      end
    end

    defp tenant_template?(target), do: String.starts_with?(target, "priv/repo/tenant_migrations")

    defp migration_template?(target, options) do
      if options[:upgrade] do
        Regex.match?(~r/^\d+_brando_/, Path.basename(target)) or
          String.starts_with?(target, "priv/repo/tenant_migrations/")
      else
        String.starts_with?(target, "priv/repo/")
      end
    end

    defp copy_missing({:keep, _, _} = file, {igniter, installed}, project, _options),
      do: {Install.copy(igniter, file, project), installed}

    defp copy_missing({format, source, target}, {igniter, installed}, project, options) do
      directory = Path.dirname(target)
      {version, name} = split_name(target)
      in_directory = Map.get(installed, directory, [])

      case Enum.filter(in_directory, &(elem(split_name(&1), 1) == name)) do
        [path] ->
          if options[:refresh],
            do: {refresh(igniter, path, Install.render(format, source, project)), installed},
            else: {igniter, installed}

        [] ->
          latest = in_directory |> Enum.map(&elem(split_name(&1), 0)) |> Enum.max(fn -> 0 end)
          target = Path.join(directory, "#{max(version, latest + 1)}_#{name}")
          igniter = Install.copy(igniter, {format, source, target}, project)

          if Rewrite.has_source?(igniter.rewrite, target),
            do: {igniter, Map.put(installed, directory, [target | in_directory])},
            else: {igniter, installed}

        _ ->
          {Igniter.add_issue(
             igniter,
             "Multiple historical migrations match #{name}. Reconcile the duplicate files before installing."
           ), installed}
      end
    end

    # A copy is left alone unless its code differs from the template's, as
    # `mix brando.migrations.check` and `mix brando.doctor` compare them
    defp refresh(igniter, path, contents) do
      current = igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)

      if TemplateDrift.same_code?(current, contents),
        do: igniter,
        else: Igniter.update_file(igniter, path, &Rewrite.Source.update(&1, :content, contents))
    end

    defp split_name(path) do
      case Integer.parse(Path.basename(path)) do
        {version, "_" <> name} -> {version, name}
        _ -> {0, Path.basename(path)}
      end
    end
  end
else
  defmodule Mix.Brando.Igniter.Install.Migrations do
    @moduledoc false
    # Revisit this source when the optional dependency becomes available.
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
