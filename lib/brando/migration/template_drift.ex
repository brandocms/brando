defmodule Brando.Migration.TemplateDrift do
  @moduledoc """
  Finds copies of Brando's upgrade migrations that no longer match Brando's
  templates.

  `mix brando.gen.migrations` matches copies by name, so a copy made months
  ago stays as it was even after the template is fixed. A copy that has not
  run yet would replay the old version, bug included. A copy that has run
  changes nothing in the database that ran it, but a database migrated from
  scratch (a new server, a CI run, a fresh test database) runs it again, and
  an old copy can stop it there. `mix brando.gen.migrations --refresh`
  rewrites every copy whose code differs (`same_code?/2`), run or not.

  Copies are compared as code: formatting and comments do not count.

    * `{:outdated, path, template}`: a copy whose code differs from its
      template.
    * `{:renumbered, path, template}`: a pending copy of a template that has
      since been renumbered; `mix brando.gen.migrations` copies it again
      under the new number, so the old copy should go.
  """

  @type finding :: {:outdated | :renumbered, Path.t(), Path.t()}

  @doc "Brando's upgrade migration templates"
  def templates_dir do
    :brando
    |> :code.priv_dir()
    |> Path.join("templates/brando.upgrade/migrations")
  end

  @doc """
  Checks the migrations in `directory` against what `repo` has run: `:pending`
  has the findings for the copies it has not run (`check/3`), `:ran` the
  copies it has run that differ from their templates (`ran/3`).
  """
  @spec for_repo(Ecto.Repo.t(), Path.t()) :: %{pending: [finding()], ran: [finding()]}
  def for_repo(repo, directory) do
    statuses = Ecto.Migrator.migrations(repo, [directory])
    versions = fn status -> for {^status, version, _name} <- statuses, into: MapSet.new(), do: version end

    %{pending: check(directory, versions.(:down)), ran: ran(directory, versions.(:up))}
  end

  @doc """
  Checks the `brando_*` copies in `directory` whose versions are in
  `pending_versions`.
  """
  @spec check(Path.t(), MapSet.t(integer()), Path.t()) :: [finding()]
  def check(directory, pending_versions, templates_dir \\ templates_dir()) do
    templates =
      templates_dir
      |> Path.join("brando_*.exs")
      |> Path.wildcard()
      |> Map.new(&{Path.basename(&1), &1})

    templates_by_suffix = Map.new(templates, fn {name, path} -> {suffix(name), path} end)

    directory
    |> Path.join("*_brando_*.exs")
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.map(&{&1, Integer.parse(Path.basename(&1))})
    |> Enum.flat_map(fn
      {path, {version, "_" <> name}} ->
        if MapSet.member?(pending_versions, version),
          do: classify(path, name, templates, templates_by_suffix),
          else: []

      _ ->
        []
    end)
  end

  @doc """
  The `brando_*` copies in `directory` whose versions are in `ran_versions`
  and whose code differs from their template: the ones among them
  `mix brando.gen.migrations --refresh` rewrites. A copy of a template that
  has since been renumbered is left out, as the refresh leaves it.
  """
  @spec ran(Path.t(), MapSet.t(integer()), Path.t()) :: [finding()]
  def ran(directory, ran_versions, templates_dir \\ templates_dir()) do
    directory |> check(ran_versions, templates_dir) |> Enum.filter(&match?({:outdated, _, _}, &1))
  end

  @doc """
  Replaces an outdated copy with its template.
  """
  @spec update!(finding()) :: :ok
  def update!({:outdated, path, template}), do: File.cp!(template, path)

  defp classify(path, name, templates, templates_by_suffix) do
    case Map.fetch(templates, name) do
      {:ok, template} ->
        if same_code?(File.read!(path), File.read!(template)), do: [], else: [{:outdated, path, template}]

      :error ->
        case Map.fetch(templates_by_suffix, suffix(name)) do
          {:ok, template} -> [{:renumbered, path, template}]
          :error -> []
        end
    end
  end

  defp suffix(name), do: String.replace(name, ~r/^brando_\d+_/, "")

  @doc """
  Whether a copy's `code` is its template's `template_code`, formatting and
  comments aside. `mix brando.gen.migrations --refresh` rewrites a copy when
  it is not.
  """
  @spec same_code?(String.t(), String.t()) :: boolean()
  def same_code?(code, template_code), do: normalize(code) == normalize(template_code)

  @doc """
  `code` as copies are compared: quoted, without formatting or comments.
  Code that does not parse is returned as it is.
  """
  @spec normalize(String.t()) :: Macro.t() | String.t()
  def normalize(code) do
    case Code.string_to_quoted(code) do
      {:ok, quoted} -> Macro.prewalk(quoted, &Macro.update_meta(&1, fn _ -> [] end))
      {:error, _} -> code
    end
  end
end
