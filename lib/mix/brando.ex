defmodule Mix.Brando do
  # Conveniences for generators

  @moduledoc false

  alias Phoenix.Naming

  @doc """
  Starts the application without its HTTP server and without Oban queues or
  plugins, for a task that reads or changes data and must not run jobs. Jobs
  it inserts wait for the application's own queues. Returns the Oban
  configuration the application would run with. An application already
  running (a test, another task) is left as it is.
  """
  def start_quietly do
    Mix.Task.run("app.config")
    oban = Brando.Supervisor.oban_config()

    app = Brando.otp_app()

    if is_nil(app) or not List.keymember?(Application.started_applications(), app, 0) do
      Logger.configure(level: :error)
      Brando.ObanConfig.put(Keyword.put(oban, :testing, :manual))

      with endpoint when not is_nil(endpoint) <- Brando.endpoint(),
           config when is_list(config) <- Application.get_env(app, endpoint) do
        Application.put_env(app, endpoint, Keyword.put(config, :server, false))
      end

      Mix.Task.run("app.start")

      # Again, for an application or a dependency that sets the level as it
      # starts: its debug log (SQL, in development) would otherwise run through
      # the task's output.
      Logger.configure(level: :error)
    end

    oban
  end

  @doc """
  Says, after a task that rewrote rendered content or identifiers, that a
  server already running keeps serving what it cached: pages are fetched with
  `cache: {:ttl, :infinite}`, and a task's process can't reach another node's
  cache.
  """
  def running_server_note do
    Mix.shell().info(
      "Servers that were already running keep serving what they cached before. " <>
        "Restart them, or clear their caches in the admin under Configuration → Utilities → Clear caches."
    )
  end

  @doc """
  Asks a question, and refuses to guess when nobody is there to answer.

  `Mix.Shell.IO.prompt/1` hands back `IO.gets/1`'s `:eof` when stdin is closed —
  a piped generator run, a CI runner — and every caller here fed that straight
  into `String.trim/1`, which has no clause for an atom. "Nobody answered" then
  surfaced as a `FunctionClauseError` raised from inside `String`, naming
  neither the generator nor the prompt. `Brando.Setup.Tenancy.ask/1` already
  refuses to guess for its own prompts; this is the same rule for the rest.
  """
  def prompt(message) do
    case Mix.shell().prompt(message) do
      answer when is_binary(answer) ->
        String.trim(answer)

      :eof ->
        Mix.raise("""
        No answer given for:

        #{message}

        stdin is closed, so this generator cannot run non-interactively.
        """)
    end
  end

  @doc """
  Adds `--yes` to an Igniter task's `argv` when standard input is not a
  terminal, unless `argv` chooses already or is a `--dry-run`.

  Igniter adds it only when stdin is a pipe or a file. Stdin on `/dev/null`,
  as an agent's or a CI job's shell often has it, is a device to Igniter, which
  then asks to apply the diff and raises at the end of input.
  """
  @spec yes_without_terminal([String.t()], boolean()) :: [String.t()]
  def yes_without_terminal(argv, terminal? \\ terminal?()) do
    if terminal? or Enum.any?(argv, &(&1 in ["--yes", "--no-yes", "--dry-run"])),
      do: argv,
      else: argv ++ ["--yes"]
  end

  # Erlang reads it from the terminal at startup (OTP 26 and later); without
  # the key, take a terminal, as Igniter does.
  defp terminal?, do: Keyword.get(:io.getopts(:standard_io), :stdin, true)

  @doc """
  Asks `message` as a `[Yn]` question, or answers yes without asking when
  `opts` has `yes: true` or `force: true`.

  A closed stdin (a script, CI) is no answer rather than a "no", as
  `Mix.Shell.IO.yes?/1` takes it: it raises, so the task exits non-zero,
  saying nothing was done and how to run without the prompt.
  """
  @spec confirm?(String.t(), keyword()) :: boolean()
  def confirm?(message, opts \\ []) do
    if opts[:yes] || opts[:force] do
      true
    else
      case Mix.shell().prompt(message <> " [Yn]") do
        answer when is_binary(answer) ->
          String.trim(answer) =~ ~r/\A(y(es)?)?\z/i

        :eof ->
          Mix.raise("""
          No answer given for: #{String.trim(message)}

          stdin is closed, so nothing was done. Pass --yes to go ahead without asking.
          """)
      end
    end
  end

  @doc """
  Parses a task's `args` with `OptionParser` in strict mode and returns
  `{opts, positional}`.

  An unknown or malformed option, or more positional arguments than
  `:max_positional` (default 0), stops the task with a `Mix.raise/1` naming
  the offender and the options the task takes, rather than an
  `OptionParser.ParseError` or a `FunctionClauseError`.
  """
  @spec parse_options!(String.t(), [String.t()], keyword(), keyword()) :: {keyword(), [String.t()]}
  def parse_options!(task, args, switches, opts \\ []) do
    aliases = Keyword.get(opts, :aliases, [])
    max_positional = Keyword.get(opts, :max_positional, 0)
    {parsed, positional, invalid} = OptionParser.parse(args, strict: switches, aliases: aliases)

    cond do
      invalid != [] ->
        options = Enum.map_join(invalid, ", ", fn {option, _value} -> option end)
        Mix.raise("mix #{task}: unknown or invalid option #{options}. #{accepted(switches)}")

      length(positional) > max_positional ->
        Mix.raise("mix #{task}: unexpected argument #{Enum.join(positional, " ")}. #{accepted(switches)}")

      true ->
        {parsed, positional}
    end
  end

  @doc """
  The tenant prefix a task's `--site KEY --environment KEY` name, or nil
  for an application without tenants, which takes neither. Stops the task
  with `Mix.raise/1` when one is missing or names nothing.
  """
  def tenant_prefix!(opts) do
    alias Brando.Tenant
    alias Brando.Tenant.Registry

    if Tenant.mode() == :none do
      if opts[:site] || opts[:environment], do: Mix.raise("Site/environment options require tenant mode")
      nil
    else
      site_key = opts[:site] || Mix.raise("--site is required")
      environment_key = opts[:environment] || Mix.raise("--environment is required")
      site = Registry.get_site_by_key(site_key) || Mix.raise("Unknown site #{site_key}")

      environment =
        Registry.get_environment_by_key(site, environment_key) || Mix.raise("Unknown environment #{environment_key}")

      Tenant.prefix(site, environment)
    end
  end

  defp accepted([]), do: "It takes no options."

  defp accepted(switches) do
    "It takes: " <>
      Enum.map_join(switches, ", ", fn {name, _type} -> "--" <> String.replace(to_string(name), "_", "-") end)
  end

  @valid_attributes [
    :array,
    :boolean,
    :date,
    :enum,
    :datetime,
    :decimal,
    :file,
    :float,
    :gallery,
    :image,
    :integer,
    :language,
    :map,
    :references,
    :slug,
    :status,
    :string,
    :text,
    :time,
    :uuid,
    :video,
    :villain
  ]

  @doc """
  Copies files from source dir to target dir
  according to the given map.
  Files are evaluated against EEx according to
  the given binding.
  """
  def copy_from(apps, source_dir, target_dir, binding, mapping) when is_list(mapping) do
    roots = Enum.map(apps, &to_app_source(&1, source_dir))

    for {format, source_file_path, target_file_path} <- mapping do
      target_file_path =
        String.replace(target_file_path, "application_name", to_string(otp_app()))

      source = find_source!(roots, source_file_path)
      target = Path.join(target_dir, target_file_path)

      copy_file(format, source, target, binding)
    end
  end

  defp find_source!(roots, source_file_path) do
    Enum.find_value(roots, fn root ->
      source = Path.join(root, source_file_path)
      if File.exists?(source), do: source
    end) || raise "could not find #{source_file_path} in any of the sources"
  end

  defp copy_file(:keep, _source, target, _binding), do: Mix.Generator.create_directory(target)

  defp copy_file(:copy, source, target, _binding) do
    File.mkdir_p!(Path.dirname(target))
    File.copy!(source, target)
  end

  defp copy_file(format, source, target, binding) do
    contents =
      case format do
        :text -> File.read!(source)
        :eex -> EEx.eval_file(source, binding)
        :eex_trim -> EEx.eval_file(source, binding, trim: true)
      end

    Mix.Generator.create_file(target, contents, force: true)
  end

  defp to_app_source(path, source_dir) when is_binary(path),
    do: Path.join(path, source_dir)

  defp to_app_source(app, source_dir) when is_atom(app),
    do: Application.app_dir(app, source_dir)

  @doc """
  Inflect path, scope, alias and more from the given name.
      iex> Mix.Phoenix.inflect("user")
      [alias: "User",
       human: "User",
       base: "Phoenix",
       module: "Phoenix.User",
       scoped: "User",
       singular: "user",
       path: "user"]
      iex> Mix.Phoenix.inflect("Admin.User")
      [alias: "User",
       human: "User",
       base: "Phoenix",
       module: "Phoenix.Admin.User",
       scoped: "Admin.User",
       singular: "user",
       path: "admin/user"]
      iex> Mix.Phoenix.inflect("Admin.SuperUser")
      [alias: "SuperUser",
       human: "Super user",
       base: "Phoenix",
       module: "Phoenix.Admin.SuperUser",
       scoped: "Admin.SuperUser",
       singular: "super_user",
       path: "admin/super_user"]
  """
  def inflect(singular) do
    base = Mix.Phoenix.base()
    scoped = Naming.camelize(singular)
    path = Naming.underscore(scoped)
    singular = path |> String.split("/") |> List.last()
    module = base |> Module.concat(scoped) |> inspect
    alias = module |> String.split(".") |> List.last()
    human = Naming.humanize(singular)

    [
      alias: alias,
      human: human,
      base: base,
      module: module,
      scoped: scoped,
      singular: singular,
      path: path
    ]
  end

  @doc """
  Parses the attrs as received by generators.
  """
  def attrs(attributes, relations) do
    attrs =
      Enum.map(attributes, fn
        %{name: name, type: :slug, opts: %{from: target}} ->
          validate_attr!({name, {:slug, target}})

        %{name: name, type: type} ->
          validate_attr!({name, type})
      end)

    rels =
      relations
      |> Enum.filter(&(&1.type == :belongs_to))
      |> Enum.map(fn %{name: name, opts: opts} ->
        target_module = opts.module
        target_source = target_module.__schema__(:source)
        validate_attr!({name, {:references, target_source}})
      end)

    attrs ++ rels
  end

  @doc """
  Generates some sample params based on the parsed attributes.
  """
  def params(attrs) do
    attrs
    |> Enum.reject(fn
      {_, {:references, _}} -> true
      {_, _} -> false
    end)
    |> Enum.into(%{}, fn
      {k, {:array, _}} ->
        {k, []}

      {k, {:slug, _}} ->
        {k, "some-content"}

      {k, :integer} ->
        {k, 42}

      {k, :float} ->
        {k, "120.5"}

      {k, :decimal} ->
        {k, "120.5"}

      {k, :boolean} ->
        {k, true}

      {k, :map} ->
        {k, %{}}

      {k, :text} ->
        {k, "some content"}

      {k, :date} ->
        {k, "2010-04-17"}

      {k, :time} ->
        {k, "14:00:00"}

      {k, :datetime} ->
        {k, "2010-04-17 14:00:00"}

      {k, :uuid} ->
        {k, "7488a646-e31f-11e4-aace-600308960662"}

      {k, :villain} ->
        k = (k == :data && :data) || String.to_atom(Atom.to_string(k) <> "_data")
        {k, []}

      {k, :image} ->
        {k, nil}

      {k, :video} ->
        {k, nil}

      {k, :status} ->
        {k, :published}

      {k, _} ->
        {k, "some content"}
    end)
  end

  @doc """
  Checks the availability of a given module name.
  """
  def check_module_name_availability(name) do
    name = Module.concat(Elixir, name)

    if Code.ensure_loaded?(name) do
      {:error, "Module name #{inspect(name)} is already taken, please choose another name"}
    else
      :ok
    end
  end

  @doc """
  Returns the module base name based on the configuration value.
      config :my_app
        app_namespace: My.App
  """
  def base do
    app = Mix.Project.config() |> Keyword.fetch!(:app)

    case Application.get_env(app, :app_namespace, app) do
      ^app -> app |> to_string |> Naming.camelize()
      mod -> mod |> inspect
    end
  end

  @doc """
  Add content to file under marker
  """
  def add_to_file(file, marker, content, opts \\ []) do
    type = (Keyword.get(opts, :prepend) && :prepend) || :append
    position = (type == :prepend && "\\+\\+") || "__"
    content = (Keyword.get(opts, :comma) && "#{content},") || content
    marker_token = get_marker_token(file, position)

    exists? =
      if Keyword.get(opts, :singular) do
        file
        |> File.stream!()
        |> Enum.map(&String.contains?(&1, content))
        |> Enum.any?(&(&1 == true))
      else
        false
      end

    unless exists? do
      marker = "#{marker_token}#{marker}"

      new_content =
        file
        |> File.stream!()
        |> Enum.map(&process_line(&1, marker, content, type))

      File.write(file, new_content)
    end
  end

  defp get_marker_token(file, position) do
    case Path.extname(file) do
      ".ex" ->
        "# #{position}"

      ".js" ->
        "// #{position}"

      ".vue" ->
        "// #{position}"
    end
  end

  defp process_line(line, marker, content, :append) do
    marker_regex = ~r/(\s+)?(#{marker})/

    case Regex.run(marker_regex, line, capture: :all_but_first) do
      nil ->
        line

      [whitespace, marker] ->
        content_split =
          content
          |> String.split("\n")
          |> Enum.map_join("\n", &"#{whitespace}#{&1}")

        content = "#{content_split}\n#{whitespace}#{marker}"
        String.replace(line, whitespace <> marker, content)
    end
  end

  defp process_line(line, marker, content, :prepend) do
    marker_regex = ~r/(\s+)?(#{marker})/

    case Regex.run(marker_regex, line, capture: :all_but_first) do
      nil ->
        line

      [whitespace, marker] ->
        content_split =
          content
          |> String.split("\n")
          |> Enum.map_join("\n", &"#{whitespace}#{&1}")

        content = "#{whitespace}#{marker}\n#{content_split}"
        String.replace(line, whitespace <> marker, content)
    end
  end

  @doc """
  Returns all compiled modules in a project.
  """
  def modules do
    Mix.Project.compile_path()
    |> Path.join("*.beam")
    |> Path.wildcard()
    |> Enum.map(&beam_to_module/1)
  end

  defp beam_to_module(path) do
    path
    |> Path.basename(".beam")
    |> String.to_atom()
  end

  def otp_app do
    Mix.Project.config() |> Keyword.fetch!(:app)
  end

  @doc """
  Aborts a task that needs `igniter`, an optional Brando dependency.

  Optional task and helper modules request recompilation when Igniter's
  availability changes. The package installer performs dependency compilation;
  callers adding dependencies manually can compile them explicitly.
  """
  def missing_igniter!(task) do
    Mix.raise("""
    mix #{task} requires the optional `igniter` dependency, which is not available.

    Add it to your application's deps:

        {:igniter, "~> 0.8", only: [:dev, :test]}

    Then fetch it and recompile Brando:

        mix deps.get
        mix deps.compile

    Then rerun mix #{task}. The optional modules automatically request
    recompilation when Igniter becomes available.
    """)
  end

  defp validate_attr!({_name, type} = attr) when type in @valid_attributes, do: attr
  defp validate_attr!({_name, {type, _}} = attr) when type in @valid_attributes, do: attr

  defp validate_attr!({_, type}),
    do: Mix.raise("Unknown type `#{inspect(type)}` given to generator")
end
