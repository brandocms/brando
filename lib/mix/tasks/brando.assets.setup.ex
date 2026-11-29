defmodule Mix.Tasks.Brando.Assets.Setup do
  use Mix.Task

  alias Mix.Brando.BrandoJS

  @shortdoc "Installs and builds the application's Brando assets, BrandoJS from npm or a checkout"
  @moduledoc """
  Installs and builds the application's Brando assets during local development.

      mix brando.assets.setup
      mix brando.assets.setup --no-build
      mix brando.assets.setup --backend-only
      mix brando.assets.setup --local
      mix brando.assets.setup --source /path/to/brando/assets
      mix brando.assets.setup --npm

  The admin (`assets/backend`) takes `@brandocms/brandojs` from npm or from a
  local source, and its `package.json` says which:

    * **npm**, pinned to Brando's version (`"@brandocms/brandojs": "0.55.0"`).
      Released Brando versions generate this. The task runs `pnpm install`
      and needs no BrandoJS source.
    * **A Yalc copy** of a checkout (`file:.yalc/…`). Use it to work on Brando
      itself: publish the checkout with `npx yalc publish` and the backend's
      Vite dev server pulls each new publish, while `mix.exs` takes Brando
      from a path or `BRANDO_YALC_FOLLOW=1` is exported (see `Brando.Vite`).
      Development versions of Brando
      (`-dev`) have no npm release and generate this.
    * **A linked checkout** (`link:../../brando/assets`), which pnpm installs
      from as it is.

  Without options, the task keeps the source `package.json` names. For a Yalc
  copy it publishes the selected Brando dependency's `assets` directory again.
  Hex packages do not include it: supply `--source` pointing to a matching
  checkout, or `--npm`, in that case. Keep the Elixir and JS revisions
  aligned. A `package.json` without BrandoJS gets what a generated admin has:
  npm at Brando's version, or for a development version a Yalc copy.

    * `--local` switches the admin to a Yalc copy of the Brando dependency's
      `assets` directory, `--source PATH` to a Yalc copy of PATH.
    * `--npm` switches it to the npm release of Brando's version and removes
      the Yalc copy.

  A Yalc copy is published to a project-local Yalc store under `_build`.
  Node.js, pnpm and, for a Yalc copy, Yalc must already be installed; the
  task checks them before it changes anything, and checks that the pnpm on
  PATH runs each consumer: the pnpm 12 its `packageManager` names, which
  pnpm 10 cannot switch to ("Failed to switch pnpm", `ENOEXEC`), and a pnpm
  before 10.5 cannot read the generated `pnpm-workspace.yaml`. pnpm
  installs the native EuropaCSS compiler the admin's CSS, and a generated
  site's, build with from npm.
  After installing the admin, it empties Vite's dependency cache
  (`assets/backend/node_modules/.vite`), which would otherwise keep the
  previous BrandoJS (see `empty_vite_cache/1`); restart a running dev server.
  Unless `--no-build` is supplied, builds both consumers. It does not run a
  standalone framework build.

  `--backend-only` installs and builds the admin (`assets/backend`) alone, for
  applications whose frontend uses another package manager or build.

  This is an operational task. The Igniter installer only generates source;
  it never runs this command as part of accepting a diff.
  """

  # The first pnpm that reads a pnpm-workspace.yaml without `packages`, and
  # so the oldest that runs the version a generated packageManager names.
  @switching_pnpm Version.parse!("10.5.0")

  @switches [source: :string, local: :boolean, npm: :boolean, build: :boolean, backend_only: :boolean]
  @usage "Usage: mix brando.assets.setup [--local | --source PATH | --npm] [--no-build] [--backend-only]"

  @impl Mix.Task
  def run(argv) do
    {options, rest, invalid} = OptionParser.parse(argv, strict: @switches)
    if rest != [] || invalid != [], do: Mix.raise(@usage)

    backend = Path.expand("assets/backend")
    consumers = if options[:backend_only], do: [backend], else: [backend, Path.expand("assets/frontend")]

    Enum.each(consumers, fn path ->
      unless File.regular?(Path.join(path, "package.json")),
        do: Mix.raise("Missing #{path}/package.json. Generate the assets first.")
    end)

    spec = backend |> read_package() |> BrandoJS.dependency()

    # Everything that can fail is checked before the admin changes, so a
    # missing tool or source never leaves it half-switched.
    source = options |> source(spec, Brando.version()) |> check_source!(backend, spec)
    Enum.each(required_tools(source), &require_tool!/1)
    Enum.each(consumers, &check_pnpm!/1)
    install_brandojs(source, backend, spec)

    Enum.each(consumers, fn path ->
      run!("pnpm", ["install"], path)
      if path == backend, do: empty_vite_cache(backend)
      if options[:build] != false, do: run!("pnpm", ["build"], path)
    end)
  end

  @doc """
  Empties the Vite dev server's dependency cache in `backend`
  (`node_modules/.vite`), so the next dev server bundles the BrandoJS just
  installed.

  Vite keys that cache on the package manager's lockfile, and a BrandoJS
  from a Yalc copy or a checkout is a directory dependency, which the
  lockfile records by path: a new BrandoJS with the same dependencies leaves
  the lockfile as it was, and the dev server keeps serving the bundle it made
  of the previous one. The next start re-bundles, which takes seconds.
  """
  def empty_vite_cache(backend) do
    cache = Path.join(backend, "node_modules/.vite")

    if File.exists?(cache) do
      File.rm_rf!(cache)

      Mix.shell().info(
        "Emptied #{Path.relative_to_cwd(cache)}: the admin's Vite dev server bundles the new BrandoJS when it next starts."
      )
    end
  end

  @doc """
  Where the admin takes BrandoJS from, given the options, the BrandoJS spec in
  its package.json and Brando's version:

    * `:npm`, the npm version package.json pins;
    * `{:npm, :switch}`, npm at Brando's version, written to package.json;
    * `{:yalc, source}`, a Yalc copy of `source`, a path or `:dependency` (the
      Brando dependency's `assets`);
    * `{:linked, path}`, the checkout a `link:` or `file:` spec names, as it is.

  A package.json without BrandoJS gets what a generated admin has.
  """
  def source(options, spec, version) do
    case Enum.filter([:local, :source, :npm], &options[&1]) do
      [] -> current_source(spec, version)
      [:local] -> {:yalc, :dependency}
      [:source] -> {:yalc, options[:source]}
      [:npm] -> npm!(version)
      _ -> Mix.raise("Choose one of --local, --source and --npm. " <> @usage)
    end
  end

  defp check_source!({:yalc, path}, _backend, spec),
    do: {:yalc, brandojs_dir!(source_path(path, spec), "Use --source for a matching BrandoJS checkout.")}

  defp check_source!({:linked, path}, backend, spec) do
    hint = "assets/backend/package.json takes it from #{spec}; fix that path, or use --local, --source or --npm."
    path = Path.expand(path, backend)

    # `file:` also takes a packed tarball, which pnpm installs as it is.
    if tarball?(path),
      do: if(File.regular?(path), do: {:linked, path}, else: Mix.raise("Missing #{path}. #{hint}")),
      else: {:linked, brandojs_dir!(path, hint)}
  end

  defp check_source!(npm, _backend, _spec), do: npm

  defp tarball?(path), do: String.ends_with?(path, [".tgz", ".tar.gz"])

  defp install_brandojs(:npm, _backend, spec), do: npm_notice(spec)
  defp install_brandojs({:npm, :switch}, backend, _spec), do: switch_to_npm(backend)
  defp install_brandojs({:yalc, path}, backend, _spec), do: yalc_add(backend, path)
  defp install_brandojs({:linked, _path}, _backend, _spec), do: :ok

  defp current_source(nil, version),
    do: if(BrandoJS.development?(version), do: {:yalc, :dependency}, else: {:npm, :switch})

  defp current_source(spec, _version) do
    cond do
      BrandoJS.yalc?(spec) -> {:yalc, :dependency}
      BrandoJS.local?(spec) -> {:linked, String.replace(spec, ~r/^(link|file):/, "")}
      true -> :npm
    end
  end

  defp npm!(version) do
    if BrandoJS.development?(version),
      do:
        Mix.raise(
          "Brando #{version} is a development version and has no npm release of #{BrandoJS.package()}. Use --local or --source."
        ),
      else: {:npm, :switch}
  end

  @doc "The executables setting up the admin from `source` (see `source/3`) needs."
  def required_tools({:yalc, _source}), do: ["node", "pnpm", "yalc"]
  def required_tools(_source), do: ["node", "pnpm"]

  defp npm_notice(spec) do
    if spec != Brando.version(),
      do: Mix.shell().info("assets/backend pins #{BrandoJS.package()} #{spec}; Brando is #{Brando.version()}.")
  end

  # Switching to npm pins Brando's version and drops the Yalc copy, so the
  # Vite plugin that follows Yalc publishes has nothing left to follow.
  defp switch_to_npm(backend) do
    version = Brando.version()
    path = Path.join(backend, "package.json")
    File.write!(path, BrandoJS.put_spec(File.read!(path), version))
    remove_yalc_copy(backend)
    Mix.shell().info("#{BrandoJS.package()} now comes from npm at #{version}.")
  end

  # `--pure` copies the package into .yalc and yalc.lock only. Without it Yalc
  # also writes a copy into node_modules, which pnpm then moves aside to
  # node_modules/.ignored with a warning. pnpm installs the `file:` spec,
  # written here instead of by Yalc, from the .yalc copy.
  defp yalc_add(backend, source) do
    store = Mix.Project.build_path() |> Path.join("brando_yalc") |> Path.expand()
    run!("yalc", ["publish", "--store-folder", store], source)
    run!("yalc", ["add", BrandoJS.package(), "--pure", "--store-folder", store], backend)

    package = Path.join(backend, "package.json")
    contents = File.read!(package)
    yalc_spec = BrandoJS.yalc_spec()

    if BrandoJS.dependency(Jason.decode!(contents)) != yalc_spec,
      do: File.write!(package, BrandoJS.put_spec(contents, yalc_spec))
  end

  defp brandojs_dir!(dir, hint) do
    unless File.regular?(Path.join(dir, "package.json")),
      do: Mix.raise("Missing #{dir}/package.json. #{hint}")

    unless dir |> read_package() |> Map.get("name") == BrandoJS.package(),
      do: Mix.raise("#{dir} is not the #{BrandoJS.package()} package directory. #{hint}")

    dir
  end

  @doc "Removes BrandoJS's Yalc copy from `backend`, leaving any other package Yalc holds."
  def remove_yalc_copy(backend) do
    File.rm_rf!(Path.join([backend, ".yalc" | String.split(BrandoJS.package(), "/")]))
    Enum.each([".yalc/@brandocms", ".yalc"], &remove_if_empty(Path.join(backend, &1)))

    lock = Path.join(backend, "yalc.lock")

    with {:ok, body} <- File.read(lock),
         {:ok, %{"packages" => packages} = contents} <- Jason.decode(body) do
      case Map.delete(packages, BrandoJS.package()) do
        empty when map_size(empty) == 0 -> File.rm!(lock)
        rest -> File.write!(lock, Jason.encode!(%{contents | "packages" => rest}, pretty: true) <> "\n")
      end
    end
  end

  defp remove_if_empty(dir) do
    if File.dir?(dir) and File.ls!(dir) == [], do: File.rmdir!(dir)
  end

  defp source_path(:dependency, spec) do
    case Mix.Project.deps_paths()[:brando] do
      nil -> Mix.raise("Brando must be a dependency of this application, or supply --source PATH.")
      path -> dependency_assets!(Path.join(path, "assets") |> Path.expand(), spec)
    end
  end

  defp source_path(path, _spec), do: Path.expand(path)

  # Brando from Hex has no assets directory.
  defp dependency_assets!(dir, spec) do
    if File.dir?(dir) do
      dir
    else
      npm = if BrandoJS.development?(Brando.version()), do: "", else: ", or --npm for the npm release of Brando's version"

      Mix.raise("""
      The Brando dependency has no #{dir}: Hex packages do not include BrandoJS's source, which \
      assets/backend takes #{BrandoJS.package()} from#{if spec, do: " (#{spec})", else: ""}. Use --source PATH for a \
      matching BrandoJS checkout#{npm}.
      """)
    end
  end

  defp read_package(dir), do: dir |> Path.join("package.json") |> File.read!() |> Jason.decode!()

  @doc """
  Checks that the pnpm on PATH can install the consumer in `dir`.

  pnpm 10.5 and later run the version `packageManager` names, so `pnpm
  --version` in `dir` reports the pnpm the install will use. An older one
  stops at the generated `pnpm-workspace.yaml` ("packages field missing or
  empty") without naming its version, and would do so after the admin had
  changed; so would a pnpm older than the major `packageManager` names, if
  it does not switch.
  """
  def check_pnpm!(dir) do
    name = Path.relative_to_cwd(dir)
    wanted = dir |> read_package() |> Map.get("packageManager") |> pnpm_version()

    case System.cmd("pnpm", ["--version"], cd: dir, stderr_to_stdout: true) do
      {output, 0} ->
        version = pnpm_version(output)

        if wanted && version && version.major < wanted.major,
          do: Mix.raise(pnpm_error({:no_switch, version}, name, wanted))

      {output, _status} ->
        global = global_pnpm()

        if global && Version.compare(global, @switching_pnpm) == :lt,
          do: Mix.raise(pnpm_error({:too_old, global}, name, wanted)),
          else: Mix.raise(pnpm_error({:failed, output}, name, wanted))
    end
  end

  # The version pnpm reports outside any project, whose packageManager would
  # otherwise choose it.
  defp global_pnpm do
    case System.cmd("pnpm", ["--version"], cd: System.tmp_dir!(), stderr_to_stdout: true) do
      {output, 0} -> pnpm_version(output)
      _ -> nil
    end
  end

  defp pnpm_version(nil), do: nil

  defp pnpm_version(text) do
    with [_, version] <- Regex.run(~r/(?:^|pnpm@|\n)\s*(\d+\.\d+\.\d+(?:-[\w.]+)?)/, text),
         {:ok, version} <- Version.parse(version),
         do: version,
         else: (_ -> nil)
  end

  defp pnpm_error({:too_old, version}, name, wanted) do
    """
    pnpm #{version} is too old for #{name}#{uses(wanted)}: pnpm before #{@switching_pnpm} cannot read its \
    pnpm-workspace.yaml ("packages field missing or empty"). #{on_path()}#{install_pnpm(wanted)}
    """
  end

  defp pnpm_error({:no_switch, version}, name, wanted) do
    """
    pnpm #{version} runs #{name}, which uses pnpm #{wanted} (its packageManager), and does not switch to it \
    (is pnpm's manage-package-manager-versions off?). #{on_path()}#{install_pnpm(wanted)}
    """
  end

  defp pnpm_error({:failed, output}, name, _wanted) do
    """
    pnpm --version failed in #{name}, so pnpm cannot install it:

    #{String.trim(output)}

    Fix that, then rerun mix brando.assets.setup. Nothing has changed yet.
    """
  end

  # Which pnpm ran, and the others on PATH after it: a pnpm that asdf, mise
  # or Corepack pins is not the one run when another comes before it.
  defp on_path do
    case pnpms_on_path() do
      [] ->
        ""

      [first] ->
        "That is #{first}, the only pnpm on PATH. "

      [first | later] ->
        verb = if match?([_], later), do: "comes", else: "come"

        "That is #{first}, the first pnpm on PATH; #{Enum.join(later, ", ")} #{verb} after it, so a newer " <>
          "pnpm among them (one a version manager pins, say) runs only once #{first} is removed or comes " <>
          "later on PATH. "
    end
  end

  # The pnpm executables on PATH, in the order PATH gives them, each once.
  defp pnpms_on_path do
    "PATH"
    |> System.get_env("")
    |> String.split(":", trim: true)
    |> Enum.map(&Path.join(Path.expand(&1), "pnpm"))
    |> Enum.filter(&executable?/1)
    |> Enum.uniq()
  end

  defp executable?(file) do
    match?({:ok, %File.Stat{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) != 0, File.stat(file))
  end

  defp uses(nil), do: ""
  defp uses(wanted), do: ", which uses pnpm #{wanted} (its packageManager)"

  defp install_pnpm(wanted) do
    version = if wanted, do: to_string(wanted), else: "12"

    "Install pnpm #{version} (npm install --global pnpm@#{version}, or corepack enable on a Node.js that " <>
      "ships Corepack), then rerun mix brando.assets.setup. Nothing has changed yet."
  end

  defp require_tool!(tool) do
    unless System.find_executable(tool),
      do: Mix.raise("#{tool} is required by mix brando.assets.setup but was not found on PATH.")
  end

  defp run!(executable, args, directory) do
    Mix.shell().info("Running #{executable} #{Enum.join(args, " ")} in #{directory}")
    {_, status} = System.cmd(executable, args, cd: directory, into: IO.stream(:stdio, :line), stderr_to_stdout: true)

    if status != 0,
      do:
        Mix.raise(
          "#{executable} failed in #{directory} (exit #{status}). Fix the reported error and rerun mix brando.assets.setup."
        )
  end
end
