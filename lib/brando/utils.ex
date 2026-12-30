defmodule Brando.Utils do
  @moduledoc """
  Assorted utility functions.
  """

  alias Brando.Cache
  alias Brando.CDN
  alias Brando.Files
  alias Brando.Tenant

  @type changeset :: Ecto.Changeset.t()
  @type conn :: Plug.Conn.t()
  @type uri :: URI.t()

  @filtered_deps [
    :brando
  ]

  @kb_size 1024
  @mb_size 1024 * @kb_size

  @sec_time 1000
  @min_time 60 * @sec_time
  @hour_time 60 * @min_time
  @day_time 24 * @hour_time

  @fallback_basename "file"
  @max_slugged_basename 200
  @max_slugged_extension 16

  @doc """
  Converts `string` to an ascii slug. Removes all unicode, spaces,
  extraneous dashes and punctuation and downcases the slug
  """
  @spec slugify(binary) :: binary
  def slugify(string), do: Slug.slugify(string)

  @doc """
  Converts `filename` to an ascii slug, as per slugify/1.
  This function retains the extension of the filename, as `Path.extname/1`
  finds it, slugging it to lowercase letters and digits.

  A basename with nothing left to slug (only punctuation, or characters with
  no ascii form) becomes `#{@fallback_basename}`, so the extension survives. The
  basename is cut to #{@max_slugged_basename} characters and the extension to
  #{@max_slugged_extension}, which keeps the name within a filesystem's limit
  with room for the suffixes uploads add. An extension with nothing left to
  slug is dropped. An empty name stays empty.

  ## Example

        iex(1)> slugify_filename("test with spaces.jpeg")
        "test-with-spaces.jpeg"

        iex(2)> slugify_filename("!!!.jpg")
        "#{@fallback_basename}.jpg"

  """
  @spec slugify_filename(binary) :: binary
  def slugify_filename(""), do: ""

  def slugify_filename(filename) do
    {basename, ext} = split_filename(filename)
    "#{slugify_basename(basename)}#{slugify_extension(ext)}"
  end

  defp slugify_basename(basename) do
    case slugify(basename) do
      nil -> @fallback_basename
      slug -> slug |> String.slice(0, @max_slugged_basename) |> String.trim_trailing("-")
    end
  end

  defp slugify_extension("." <> ext) do
    case Slug.slugify(ext, separator: "") do
      nil -> ""
      slug -> "." <> String.slice(slug, 0, @max_slugged_extension)
    end
  end

  defp slugify_extension(_ext), do: ""

  @doc """
  Capitalize and replace dashes and underscores with spaces

  ## Example

        iex(1)> humanize("field_base")
        "Field base"

  """
  @spec humanize(binary) :: binary
  def humanize(value) do
    value
    |> String.replace(["-", "_"], " ")
    |> String.capitalize()
  end

  @spec humanize(binary, :downcase) :: binary
  def humanize(value, :downcase) do
    value
    |> String.replace(["-", "_"], " ")
    |> String.downcase()
  end

  @doc """
  Generates a random basename for `filename`.
  Keeps the original extension.
  """
  @spec random_filename(binary) :: binary
  def random_filename(filename) do
    ext = filename |> Path.extname() |> String.downcase()
    random_str = random_string(filename)
    "#{random_str}#{ext}"
  end

  @doc """
  Sets a new basename for file.
  Keeps the original extension.
  """
  @spec change_basename(binary, binary) :: binary
  def change_basename(filename, new_basename) do
    ext = filename |> Path.extname() |> String.downcase()
    "#{new_basename}#{ext}"
  end

  @doc """
  Sets a new extension name for file
  """
  @spec change_extension(file :: binary, new_extension :: binary) :: binary
  def change_extension(file, new_extension) do
    Enum.join([Path.rootname(file), String.downcase(new_extension)], ".")
  end

  @doc """
  Sharp-cli for some dumb reason enforces the .jpg extension, so make sure that all jpegs are
  written as such.
  """
  @spec ensure_correct_extension(binary, atom | nil) :: binary
  def ensure_correct_extension(filename, type \\ nil) do
    if type do
      change_extension(filename, to_string(type))
    else
      case Path.extname(filename) |> String.downcase() do
        ".jpeg" ->
          change_extension(filename, "jpg")

        _ ->
          filename
      end
    end
  end

  @doc """
  Tries to access `keys` as a path to `map`

  ## Examples

      iex> try_path(%{title: "Hello", clients: [%{cover_id: 2}, %{}]}, [:title])
      "Hello"
      iex> try_path(%{title: "Hello", clients: [%{cover_id: 2}, %{}]}, [:clients, 0, :cover_id])
      2
      iex> try_path(%{title: "Hello", clients: [%{cover_id: 2}, %{}]}, [:clients, 1])
      %{}
      iex> try_path(%{title: "Hello", clients: [%{cover_id: 2}, %{}]}, [:clients, 2])
      nil
  """
  @spec try_path(data :: map | list, keys :: [atom | integer] | nil) :: any | nil
  def try_path(_, nil), do: nil
  def try_path(nil, _), do: nil

  def try_path(map, keys) when is_map(map) do
    Enum.reduce(keys, map, fn
      key, acc when is_atom(key) or is_binary(key) -> if acc, do: Map.get(acc, key)
      idx, acc when is_integer(idx) -> if acc, do: Enum.at(acc, idx)
    end)
  end

  def try_path(kw, keys) when is_list(kw) do
    Enum.reduce(keys, kw, fn key, acc ->
      if acc, do: Keyword.get(acc, key)
    end)
  end

  @doc """
  Takes a list of atoms and integers and builds a path with Access.key and Access.at
  """
  def build_access_path(path) do
    Enum.map(path, fn
      key when is_atom(key) -> Access.key(key)
      key when is_binary(key) -> Access.key(key)
      idx when is_integer(idx) -> Access.at(idx)
    end)
  end

  @doc """
  Tries to access map key as atom or string
  """
  def get_indifferent(map, key) when is_atom(key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  @doc """
  Generate a random string from `seed`
  """
  def random_string(length) when is_integer(length) do
    length
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
    |> binary_part(0, length)
  end

  def random_string(seed) do
    rnd_basename_1 =
      {seed, :os.timestamp()}
      |> :erlang.phash2()
      |> Integer.to_string(32)
      |> String.downcase()

    rnd_basename_2 =
      {:os.timestamp(), seed}
      |> :erlang.phash2()
      |> Integer.to_string(32)
      |> String.downcase()

    rnd_basename_1 <> rnd_basename_2
  end

  @doc """
  Pull multiple paths out of a data tree into a map.
  """
  @spec deep_select(Access.t(), map()) :: map
  def deep_select(map, paths) do
    Map.new(paths, fn {key, path} ->
      {key, get_in(map, Enum.map(List.wrap(path), &Access.key/1))}
    end)
  end

  def access_key(key) do
    fn
      :get, data, next ->
        next.(Keyword.get(data, key, []))

      :get_and_update, data, next ->
        value = Keyword.get(data, key, [])

        case next.(value) do
          {get, update} -> {get, Keyword.put(data, key, update)}
          :pop -> {value, Keyword.delete(data, key)}
        end
    end
  end

  def access_map(key) do
    fn
      :get, data, next ->
        next.(Map.get(data, key, %{}))

      :get_and_update, data, next ->
        value = Map.get(data, key, %{})

        case next.(value) do
          {get, update} -> {get, Map.put(data, key, update)}
          :pop -> {value, Map.delete(data, key)}
        end
    end
  end

  @doc """
  Adds an unique postfix to `filename`
  """
  @spec unique_filename(binary) :: binary
  def unique_filename(filename) do
    ext = Path.extname(filename)
    base = String.replace(filename, ext, "")

    rnd_basename =
      {filename, :os.timestamp()}
      |> :erlang.phash2()
      |> Integer.to_string(32)
      |> String.downcase()

    "#{base}-#{rnd_basename}#{ext}"
  end

  @doc """
  Splits `file` (a path and filename).
  Return {`path`, `filename`}

  ## Example

      iex> split_path("test/dir/filename.jpg")
      {"test/dir", "filename.jpg"}
  """
  @spec split_path(binary) :: {binary, binary}
  def split_path(file) do
    if String.contains?(file, "/") do
      filename =
        file
        |> Path.split()
        |> List.last()

      path =
        file
        |> Path.split()
        |> List.delete_at(-1)
        |> Path.join()

      {path, filename}
    else
      {"", file}
    end
  end

  @doc """
  Splits `filename` into `basename` and `extension`
  Return {`basename`, `ext`}

  ## Example

      iex> split_filename("filename.jpg")
      {"filename", ".jpg"}
  """
  @spec split_filename(binary) :: {binary, binary}
  def split_filename(filename) do
    ext = Path.extname(filename)
    basename = Path.basename(filename, ext)
    {basename, ext}
  end

  @doc """
  Convert map atom keys to strings
  """
  def stringify_keys(nil), do: nil
  def stringify_keys(%{} = struct) when is_struct(struct), do: struct

  def stringify_keys(%{} = map) do
    Map.new(map, fn {k, v} -> {stringify_key(k), stringify_keys(v)} end)
  end

  # Walk the list and stringify the keys of
  # of any map members
  def stringify_keys([head | rest]), do: [stringify_keys(head) | stringify_keys(rest)]
  def stringify_keys(not_a_map), do: not_a_map

  @doc """
  `value`, the params of an event, without the null characters in its texts:
  PostgreSQL has no place for them.

  ## Examples

      iex> without_null_characters(%{"page" => %{"title" => "Pas\0ted", "tags" => ["a\0", "b"]}})
      %{"page" => %{"title" => "Pasted", "tags" => ["a", "b"]}}

  """
  def without_null_characters(value), do: if(null_character?(value), do: drop_null_characters(value), else: value)

  defp null_character?(value) when is_binary(value), do: String.contains?(value, <<0>>)
  defp null_character?(value) when is_list(value), do: Enum.any?(value, &null_character?/1)

  defp null_character?(value) when is_map(value) and not is_struct(value),
    do: Enum.any?(value, fn {_key, value} -> null_character?(value) end)

  defp null_character?(_value), do: false

  defp drop_null_characters(value) when is_binary(value), do: String.replace(value, <<0>>, "")
  defp drop_null_characters(value) when is_list(value), do: Enum.map(value, &drop_null_characters/1)

  defp drop_null_characters(value) when is_map(value) and not is_struct(value),
    do: Map.new(value, fn {key, value} -> {key, drop_null_characters(value)} end)

  defp drop_null_characters(value), do: value
  defp stringify_key(key) when is_atom(key), do: Atom.to_string(key)
  defp stringify_key(key), do: key

  def snake_case(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {Macro.underscore(k), snake_case(v)} end)
  end

  def snake_case([head | rest]) do
    [snake_case(head) | snake_case(rest)]
  end

  def snake_case(not_a_map) do
    not_a_map
  end

  @doc """
  The atom `string` names, if there is one: `{:ok, atom}` or `:error`. For
  strings from a request or stored content: atoms are never freed, so these
  must not create them.
  """
  @spec existing_atom(String.t() | atom()) :: {:ok, atom()} | :error
  def existing_atom(atom) when is_atom(atom), do: {:ok, atom}

  def existing_atom(string) when is_binary(string) do
    {:ok, String.to_existing_atom(string)}
  rescue
    ArgumentError -> :error
  end

  @doc """
  A field path as a job stored it (`["cover", 0, "image"]`), with each string
  segment as the atom it names, for the form that shows those fields. A
  segment no atom has stays a string and matches no field.
  """
  @spec existing_atom_path([String.t() | atom() | integer()]) :: [String.t() | atom() | integer()]
  def existing_atom_path(path) do
    Enum.map(path, fn
      segment when is_binary(segment) ->
        case existing_atom(segment) do
          {:ok, atom} -> atom
          :error -> segment
        end

      segment ->
        segment
    end)
  end

  @doc """
  The module `name` names (`"MyApp.Projects.Project"`, with or without
  `"Elixir."`), if it exists, or `nil`. Unlike `Module.concat/1` it creates no
  atom, so it is the one for names from a request or stored content.
  """
  @spec existing_module(term()) :: module() | nil
  def existing_module(name) when is_binary(name) do
    name = if String.starts_with?(name, "Elixir."), do: name, else: "Elixir." <> name

    case existing_atom(name) do
      {:ok, module} -> if Code.ensure_loaded?(module), do: module
      :error -> nil
    end
  end

  def existing_module(_name), do: nil

  @doc """
  Converts string map `collection` to a map with safe atom keys
  """
  def to_atom_map(string_map) do
    for {key, val} <- string_map, into: %{} do
      if is_atom(key), do: {key, val}, else: {String.to_existing_atom(key), val}
    end
  end

  @doc """
  Convert string map to struct
  """
  def stringy_struct(schema, nil), do: struct(schema, %{})

  def stringy_struct(schema, params) when is_map(params) do
    keys =
      schema
      |> struct([])
      |> Map.from_struct()
      |> Map.keys()
      |> Enum.map(&Atom.to_string/1)

    params =
      params
      |> Map.take(keys)
      |> Enum.map(fn {key, value} -> {String.to_atom(key), value} end)

    struct(schema, params)
  end

  # Values, not records: params keep them as they are, so a form input
  # given them can render them, which it cannot as plain maps.
  @value_structs [Date, Time, NaiveDateTime, DateTime, Decimal]

  @doc """
  Recursive Schema to map function. Dates, times and decimals are kept as
  they are.
  """
  @spec map_from_struct(map) :: map
  def map_from_struct(%struct{} = value) when struct in @value_structs, do: value

  def map_from_struct(schema) when is_struct(schema) do
    schema
    |> Map.from_struct()
    |> map_from_struct()
  end

  def map_from_struct(map) when is_map(map) do
    map
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      processed_value =
        case value do
          s when is_struct(s) -> map_from_struct(s)
          list when is_list(list) -> Enum.map(list, &map_from_struct/1)
          _ -> value
        end

      Map.put_new(acc, key, processed_value)
    end)
  end

  def map_from_struct(value), do: value

  @doc """
  Force map into struct.

  Supports both atom and string keys
  """
  defdelegate map_to_struct(source_map, target_struct), to: Brando.Utils.Struct

  def camel_case_map(%Date{} = val), do: val
  def camel_case_map(%DateTime{} = val), do: val
  def camel_case_map(%NaiveDateTime{} = val), do: val

  def camel_case_map(map) when is_map(map) do
    for {key, val} <- map, into: %{} do
      {Macro.camelize(key), camel_case_map(val)}
    end
  end

  def camel_case_map(val), do: val

  @doc """
  Returns current date & time
  """
  @spec get_now :: binary
  def get_now do
    :calendar.local_time()
    |> NaiveDateTime.from_erl!()
    |> NaiveDateTime.to_string()
  end

  @doc """
  Returns current date
  """
  @spec get_date_now :: binary
  def get_date_now do
    :calendar.local_time()
    |> elem(0)
    |> Date.from_erl!()
    |> Date.to_string()
  end

  @doc """
  Split `records` by `attr`.
  Creates a new map with `attr`'s values as keys
  """
  def split_by(records, attr) do
    {_, split_records} =
      records
      |> Enum.reverse()
      |> Enum.map_reduce(%{}, fn record, acc ->
        attr_in_record = Map.get(record, attr)

        insert =
          if acc[attr_in_record] do
            [record | acc[attr_in_record]]
          else
            [record]
          end

        {record, Map.put(acc, Map.get(record, attr), insert)}
      end)

    split_records
  end

  @doc """
  The base URL of the current site: scheme, host and port (when not the
  scheme's default), with no trailing slash. Every absolute URL for a site's
  content (canonical, Open Graph, JSON-LD, alternates, sitemap, IndexNow)
  starts with it.

  The host is the domain of the environment the process works in: the one
  the tenant prefix names (`Brando.Tenant.current_prefix/0`), which
  `Brando.Plug.Tenant` sets for a request, a static build's render and a
  preview, and a tenant job (`Brando.Tenant.Job`) for its work. An
  environment without a domain takes its site's live environment's. In
  `:single`, a process with no prefix uses the configured site's live
  environment. Scheme and port are the endpoint URL's.

  With no domain to use (`:none`, a `:multi` process outside every site, a
  site with no domain), it is the endpoint's URL. Read from
  `Brando.Tenant.Cache`, without a query.

  The installation's own addresses (the admin, account emails, the MCP
  server) are the endpoint's: use `Brando.endpoint().url()` for those.
  """
  @spec hostname() :: binary
  def hostname do
    case current_site() do
      nil ->
        base_url(nil)

      {site_key, environment_key} ->
        base_url(
          domain_of(environment_key && Tenant.Cache.get_env(site_key, environment_key)) ||
            domain_of(Tenant.Cache.get_live_env(site_key))
        )
    end
  end

  @spec hostname(path :: binary | nil) :: binary
  def hostname(nil), do: hostname()
  def hostname(path), do: Path.join(hostname(), path)

  @doc """
  The public base URL of the current site: its live environment's domain,
  with the endpoint URL's scheme and port, whichever environment the process
  works in, and whatever the site's status (suspended or archived too). With
  no domain to use, the endpoint's URL, as `hostname/0`.

  Use it for a URL that is stored or cached rather than rendered for one
  request: block HTML in a `rendered_*` field, a sitemap file. An
  environment's own host moves (a live switch swaps two environments'
  domains on dynamic delivery, a copy moves content to another environment)
  and nothing stored is rendered again then; the live environment's domain
  moves with the live flag, so a URL on it stays right.
  """
  @spec public_hostname() :: binary
  def public_hostname do
    case current_site() do
      nil -> base_url(nil)
      {site_key, _environment_key} -> base_url(domain_of(live_environment(site_key)))
    end
  end

  # Whatever the site's status: what a suspended site stores is served again
  # when it is reactivated (`Brando.Tenant.Cache.get_live_env/1` holds only
  # active sites, as routing needs)
  defp live_environment(site_key) do
    case Tenant.Cache.get_site(site_key) do
      %{environments: environments} when is_list(environments) -> Enum.find(environments, & &1.live)
      _ -> nil
    end
  end

  @spec public_hostname(path :: binary | nil) :: binary
  def public_hostname(nil), do: public_hostname()
  def public_hostname(path), do: Path.join(public_hostname(), path)

  defp base_url(nil), do: Brando.endpoint().url()

  defp base_url(domain) do
    %URI{} = url = Brando.endpoint().struct_url()
    URI.to_string(%{url | host: domain, path: nil, query: nil, fragment: nil})
  end

  # The site and environment keys of the process's tenant prefix; in
  # `:single`, a process with no prefix is in the configured site
  defp current_site do
    case Tenant.mode() do
      :none ->
        nil

      mode ->
        prefix = Tenant.current_prefix()
        site_key = Tenant.site_key_of(prefix) || if(mode == :single, do: Brando.config(:site_key))
        if site_key, do: {site_key, Tenant.environment_key_of(prefix)}
    end
  end

  # A stored domain with a trailing dot answers no lookup (`Brando.Tenant.Cache`)
  defp domain_of(%{domain: domain}) do
    case Brando.Environments.Environment.normalize_host(domain) do
      nil -> nil
      host -> if String.ends_with?(host, "."), do: nil, else: host
    end
  end

  defp domain_of(_environment), do: nil

  @doc """
  Returns full url path with scheme and host.
  """
  @spec current_url(conn, binary | nil) :: binary
  def current_url(conn, url \\ nil) do
    path = url || conn.request_path
    Path.join(hostname(), path)
  end

  @doc """
  Returns URI encoded www form of current url
  """
  @spec escape_current_url(conn) :: binary
  def escape_current_url(conn) do
    conn
    |> current_url
    |> URI.encode_www_form()
  end

  @doc """
  Prefix `media` with scheme / host and port from `conn`.
  Returns URI encoded www form.
  """
  @spec escape_and_prefix_host(conn, binary) :: binary
  def escape_and_prefix_host(conn, media) do
    url = current_url(conn, media)
    URI.encode_www_form(url)
  end

  @doc """
  Return link with :https scheme
  """
  def https_url(conn) do
    port = (conn.port == 80 && "") || ":#{conn.port}"
    "https://#{conn.host}#{port}#{conn.request_path}"
  end

  @doc """
  Return joined path of `file` and the :media_url config option
  as set in your app's config.exs.
  """
  def media_url, do: Brando.config(:media_url)
  def media_url(nil), do: Brando.config(:media_url)
  def media_url(%Ecto.Association.NotLoaded{}), do: ""

  def media_url(%Brando.Files.File{} = file) do
    {:ok, config} = Brando.Files.get_config_for(file.config_target)

    file_path = Path.join([config.upload_path, file.filename])
    field_cdn = Map.get(config, :cdn)

    cond do
      file.cdn and is_map(field_cdn) and Map.get(field_cdn, :enabled) == true and
          is_binary(Map.get(field_cdn, :media_url)) ->
        join_url(Map.fetch!(field_cdn, :media_url), Path.join("media", file_path))

      file.cdn and CDN.enabled?(Brando.Files) ->
        s3_cfg = CDN.config(Brando.Files, :s3)
        bucket = CDN.config(Brando.Files, :bucket)
        "#{s3_cfg.scheme}#{s3_cfg.host}/#{bucket}/media/#{file_path}"

      true ->
        media_url(file_path)
    end
  end

  def media_url(path), do: Path.join([Brando.config(:media_url), path])

  defp join_url(prefix, path) when is_binary(prefix) do
    String.trim_trailing(prefix, "/") <> "/" <> String.trim_leading(path, "/")
  end

  @doc """
  Get title assign from `conn`
  """
  @spec get_page_title(conn) :: binary
  def get_page_title(%{assigns: %{page_title: title, language: language}} = conn) do
    organization = Cache.Identity.get(language)

    if map_size(organization) > 0 do
      %{title_prefix: title_prefix, title_postfix: title_postfix} = organization

      {title_prefix, title_postfix} =
        maybe_skip_title_prefix_postfix(
          title_prefix,
          title_postfix,
          conn
        )

      render_title(title_prefix, title, title_postfix)
    else
      render_title(nil, title, nil)
    end
  end

  def get_page_title(%{assigns: %{language: language}} = conn) do
    organization = Cache.Identity.get(language)

    if map_size(organization) > 0 do
      %{title_prefix: title_prefix, title: title, title_postfix: title_postfix} = organization

      {title_prefix, title_postfix} =
        maybe_skip_title_prefix_postfix(
          title_prefix,
          title_postfix,
          conn
        )

      render_title(title_prefix, title, title_postfix)
    else
      ""
    end
  end

  def get_page_title(%{assigns: %{page_title: title}}), do: title
  def get_page_title(_), do: ""

  defp maybe_skip_title_prefix_postfix(prefix, postfix, %{
         private: %{
           brando_skip_title_prefix: skip_prefix,
           brando_skip_title_postfix: skip_postfix
         }
       }) do
    {if(skip_prefix == true, do: nil, else: prefix), if(skip_postfix == true, do: nil, else: postfix)}
  end

  defp maybe_skip_title_prefix_postfix(prefix, postfix, _conn) do
    {prefix, postfix}
  end

  @spec render_title(binary | nil, binary, binary | nil) :: binary
  def render_title(nil, title, nil),
    do: "#{title}"

  def render_title(title_prefix, title, nil) when title_prefix == title, do: title

  def render_title(title_prefix, title, nil),
    do: "#{title_prefix}#{title}"

  def render_title(nil, title, title_postfix) when title_postfix == title, do: title

  def render_title(nil, title, title_postfix),
    do: "#{title}#{title_postfix}"

  def render_title(title_prefix, title, title_postfix),
    do: "#{title_prefix}#{title}#{title_postfix}"

  @doc """
  Returns hostname and media directory.
  """
  @spec host_and_media_url() :: binary
  def host_and_media_url do
    hostname() <> Brando.config(:media_url)
  end

  @doc """
  Returns the Helpers module from the router.
  """
  def helpers(conn), do: Phoenix.Controller.router_module(conn).__helpers__()

  @doc """
  Return the current user
  """
  def current_user(conn), do: Map.get(conn.assigns, :current_user)

  @doc """
  Checks if `conn`'s `full_path` matches `current_path`.
  """
  @spec active_path?(conn | binary | uri | nil, binary) :: boolean
  def active_path?(nil, _), do: false

  def active_path?(%Plug.Conn{} = conn, url_to_match) do
    do_active_path?(Path.join(["/" | conn.path_info]), url_to_match)
  end

  def active_path?(%URI{} = uri, url_to_match) do
    do_active_path?(uri.path, url_to_match)
  end

  def active_path?(current_path, url_to_match) when is_binary(current_path) do
    do_active_path?(current_path, url_to_match)
  end

  defp do_active_path?(current_path, url_to_match) do
    {url, current_path} =
      if wildcard_path?(url_to_match) do
        chunks = String.split(url_to_match, "/")
        normalize_wildcard_paths(chunks, current_path)
      else
        {url_to_match, current_path}
      end

    current_path == url
  end

  defp wildcard_path?("*"), do: true
  defp wildcard_path?(path), do: String.ends_with?(path, "/*")

  defp normalize_wildcard_paths(chunks, current_path) do
    url_without_star =
      chunks
      |> List.delete_at(Enum.count(chunks) - 1)
      |> Enum.reject(&(&1 == ""))

    chunks_count = Enum.count(url_without_star)

    shortened_path =
      current_path
      |> String.split("/")
      |> Enum.reject(&(&1 == ""))
      |> Enum.take(chunks_count)
      |> Enum.join("/")

    {Enum.join(url_without_star, "/"), shortened_path}
  end

  @doc """
  Returns the application name set in config.exs
  """
  def app_name, do: Brando.config(:app_name)

  @doc """
  Create a cache string and return
  """
  def add_cache_string(opts) do
    case Keyword.get(opts, :cache, nil) do
      nil ->
        ""

      :timestamp ->
        "?#{DateTime.utc_now() |> DateTime.to_unix()}"

      "timestamp" ->
        "?#{DateTime.utc_now() |> DateTime.to_unix()}"

      cache when is_binary(cache) ->
        "?#{cache}"

      cache ->
        stamp =
          cache
          |> DateTime.from_naive!("Etc/UTC")
          |> DateTime.to_unix()

        "?#{stamp}"
    end
  end

  @doc """
  Grabs `size` from the `image_field` json struct.
  If default is passed, return size_dir of `default`.
  Can also be passed `:original` as `size` to pass unmodified image.
  Returns path to image.
  """
  def img_url(image_field, size, opts \\ []), do: Brando.Images.URL.url(image_field, size, opts)

  defp get_cdn_config(%Brando.Files.File{} = file_field) do
    case Brando.Files.get_config_for(file_field) do
      {:ok, %{cdn: %{enabled: true}} = cdn_config} -> cdn_config
      _ -> nil
    end
  end

  defp build_prefix(%Brando.Files.File{} = file_field, prefix) do
    if file_field.cdn do
      resolve_cdn_prefix(file_field, Brando.Files, prefix)
    else
      prefix
    end
  end

  defp resolve_cdn_prefix(field, fallback_module, prefix) do
    cdn_config = get_cdn_config(field)

    cdn_prefix =
      cond do
        cdn_config -> CDN.get_prefix(cdn_config)
        CDN.enabled?(fallback_module) -> CDN.get_prefix(fallback_module)
        true -> nil
      end

    case cdn_prefix do
      nil -> prefix
      cdn_prefix -> (prefix && Path.join([cdn_prefix, prefix])) || cdn_prefix
    end
  end

  def file_url(%{filename: filename, config_target: config_target})
      when not is_nil(config_target) do
    {:ok, config} = Files.get_config_for(config_target)

    config.upload_path
    |> Path.join(filename)
    |> media_url()
  end

  def file_url(_), do: ""

  def file_url(%{filename: filename, config_target: config_target} = file_field, opts) do
    prefix = build_prefix(file_field, Keyword.get(opts, :prefix, nil))

    {:ok, config} = Files.get_config_for(config_target)

    filename = Path.join(config.upload_path, filename)

    url = (prefix && Path.join([prefix, filename])) || filename
    url <> add_cache_string(opts)
  end

  @doc """
  Return `size` as human formatted size

  Example:
  iex(1)> Brando.Utils.human_size(100000000)
  "95 MB"
  """
  def human_size(nil), do: "0 B"

  def human_size(size) when size < @kb_size * 10,
    do: "#{human_spaced_number(size)} B"

  def human_size(size) when size < @mb_size * 10,
    do: "#{human_spaced_number(div(size, @kb_size))} kB"

  def human_size(size),
    do: "#{human_spaced_number(div(size, @mb_size))} MB"

  @doc """
  Return `ms` as human formatted time

  Example:
  iex(1)> Brando.Utils.human_time(1000000000)
  "11 days"
  """
  def human_time(ms) when ms < @min_time,
    do: "#{human_spaced_number(div(ms, @sec_time))} secs"

  def human_time(ms) when ms < @hour_time,
    do: "#{human_spaced_number(div(ms, @min_time))} mins"

  def human_time(ms) when ms < @day_time,
    do: "#{human_spaced_number(div(ms, @hour_time))} hours"

  def human_time(ms),
    do: "#{human_spaced_number(div(ms, @day_time))} days"

  @doc """
  Formats a number with grouped thousands for compact, locale-neutral display.

  ## Examples

  iex> Brando.Utils.human_spaced_number("1000000000")
  "1 000 000 000"

  iex> Brando.Utils.human_spaced_number("12345")
  "12 345"
  """
  def human_spaced_number(string) when is_binary(string) do
    split = rem(byte_size(string), 3)
    string = :erlang.binary_to_list(string)
    {first, rest} = Enum.split(string, split)
    rest = Enum.chunk_every(rest, 3) |> Enum.map(&[" ", &1])
    IO.iodata_to_binary([first, rest]) |> String.trim_leading()
  end

  def human_spaced_number(int) when is_integer(int),
    do: human_spaced_number(Integer.to_string(int))

  @doc """
  Get dependencies' versions
  """
  def get_deps_versions do
    :application.which_applications()
    |> Enum.filter(&(elem(&1, 0) in @filtered_deps))
    |> Enum.reverse()
    |> Enum.map(&%{app: elem(&1, 0), version: to_string(elem(&1, 2))})
  end

  @doc """
  Checks changeset if `field_name` is changed.
  Returns :unchanged, or {:ok, change}
  """
  @spec field_has_changed(changeset, atom) :: {:ok, any()} | :unchanged
  def field_has_changed(changeset, field_name) do
    case Ecto.Changeset.get_change(changeset, field_name) do
      nil -> :unchanged
      change -> {:ok, change}
    end
  end

  @doc """
  Checks changeset for errors.
  No need to process upload if there are other errors.
  """
  @spec changeset_has_no_errors(changeset) :: {:ok, changeset} | :has_errors
  def changeset_has_no_errors(changeset) do
    case changeset.errors do
      [] -> {:ok, changeset}
      _ -> :has_errors
    end
  end

  def generate_uid do
    Base62.encode(:erlang.system_time(:nanosecond)) <>
      (:crypto.strong_rand_bytes(8)
       |> :binary.decode_unsigned()
       |> Base62.encode())
  end

  @doc """
  Generates a secure cookie based on `:crypto.strong_rand_bytes/1`.
  """
  @spec generate_secure_cookie() :: atom
  def generate_secure_cookie do
    Stream.unfold(nil, fn _ -> {:crypto.strong_rand_bytes(1), nil} end)
    |> Stream.filter(fn <<b>> -> b >= ?! && b <= ?~ end)
    # special when erlexec parses vm.args
    |> Stream.reject(fn <<b>> -> b in [?-, ?+, ?', ?\", ?\\, ?\#, ?,] end)
    |> Enum.take(64)
    |> Enum.join()
    |> String.to_atom()
  end

  def hmac_base64_encode(term) do
    key = Brando.endpoint().config(:secret_key_base)

    :hmac
    |> :crypto.mac(:sha256, key, Jason.encode!(term))
    |> Base.encode64()
  end

  def term_to_binary(term) do
    :erlang.term_to_binary(term, compressed: 9)
  end

  @doc """
  Decodes a binary from `term_to_binary/1`. Refuses one that would create an
  atom or carries a function, so it is safe on data a client sent.
  """
  def binary_to_term(binary) do
    Plug.Crypto.non_executable_binary_to_term(binary, [:safe])
  end

  @doc """
  Forces map and its children into an Ecto `schema` struct.
  """
  def coerce_struct(map, schema, :take_keys) do
    keys =
      map
      |> Map.keys()
      |> Enum.map(&String.to_existing_atom/1)

    map
    |> coerce_struct(schema)
    |> Map.from_struct()
    |> Map.take(keys)
  end

  def coerce_struct(nil, _), do: nil
  def coerce_struct(%{__struct__: Ecto.Association.NotLoaded} = not_loaded, _), do: not_loaded

  def coerce_struct(list, schema) when is_list(list),
    do: Enum.map(list, &coerce_struct(&1, schema))

  def coerce_struct(map, schema) do
    initial_struct = map_to_struct(map, schema)
    schema_assocs = schema.__schema__(:associations)
    schema_fields = schema.__schema__(:fields)
    schema_meta = schema.__changeset__()

    coerced_fields_struct =
      Enum.reduce(schema_fields, initial_struct, fn field, final_struct ->
        field_meta = Map.get(schema_meta, field)
        Map.put(final_struct, field, coerce_field(Map.get(final_struct, field), field_meta))
      end)

    Enum.reduce(schema_assocs, coerced_fields_struct, fn assoc, final_struct ->
      queryable =
        if schema.__schema__(:association, assoc).__struct__ == Ecto.Association.HasThrough do
          schema.__schema__(:association, assoc).owner
        else
          schema.__schema__(:association, assoc).queryable
        end

      final_struct_assoc = Map.get(final_struct, assoc)

      Map.put(
        final_struct,
        assoc,
        coerce_struct(final_struct_assoc, queryable)
      )
    end)
  end

  def coerce_field(
        value,
        {:embed,
         %Ecto.Embedded{
           cardinality: :many,
           related: module
         }}
      ) do
    Enum.map(value, &coerce_struct(&1, module))
  end

  def coerce_field(
        value,
        {:embed,
         %Ecto.Embedded{
           cardinality: :one,
           related: module
         }}
      ) do
    coerce_struct(value, module)
  end

  def coerce_field(nil, _), do: nil

  def coerce_field(value, meta) when is_atom(meta) do
    if {:cast, 1} in meta.__info__(:functions) do
      value
      |> meta.cast()
      |> elem(1)
    else
      value
    end
  rescue
    UndefinedFunctionError ->
      value
  end

  def coerce_field(value, _) do
    value
  end

  def deep_merge(nil, right), do: right
  def deep_merge(left, nil), do: left

  def deep_merge(left, right) do
    Map.merge(left, right, &deep_resolve/3)
  end

  # Key exists in both maps, and both values are maps as well.
  # These can be merged recursively.
  defp deep_resolve(_key, %{} = left, %{} = right) do
    deep_merge(left, right)
  end

  # Key exists in both maps, but at least one of the values is
  # NOT a map. We fall back to standard merge behavior, preferring
  # the value on the right.
  defp deep_resolve(_key, _left, right) do
    right
  end

  def iv(%{source: %{data: data}}, field) do
    Map.get(data, field)
  end

  @doc """
  Shortens a string down to the number of characters passed as an argument. If
  the specified number of characters is less than the length of the string, an
  ellipsis (…) is appended to the string and is included in the character
  count.
  ## Examples
      iex> truncate("Ground control to Major Tom.", 20)
      "Ground control to..."
      iex> truncate("Ground control to Major Tom.", 25, ", and so on")
      "Ground control, and so on"
      iex> truncate("Ground control to Major Tom.", 20, "")
      "Ground control to Ma"
  """
  def truncate(value, length, ellipsis \\ "...") do
    value = to_string(value)

    if String.length(value) <= length do
      value
    else
      String.slice(
        value,
        0,
        length - String.length(ellipsis)
      ) <> ellipsis
    end
  end

  @doc """
  Extract a "path" (list of atoms) from a field's name

  ## Examples
      iex> get_path_from_field_name("post")
      []
      iex> get_path_from_field_name("post[clients]")
      [:clients]
      iex> get_path_from_field_name("post[clients][0]")
      [:clients, 0]
      iex> get_path_from_field_name("post[clients][0][avatar]")
      [:clients, 0, :avatar]
  """
  def get_path_from_field_name(input) do
    parts =
      input
      |> String.replace("]", "")
      |> String.split("[")

    parts = Enum.drop(parts, 1)

    Enum.map(parts, fn part ->
      case Integer.parse(part) do
        {int, _} -> int
        _ -> String.to_existing_atom(part)
      end
    end)
  end

  @doc """
  Extract the parent module from a singular

  ## Examples:

      iex> get_parent_module_from_field_name("page[fragments][0]", Brando.Pages.Fragment)
      Brando.Pages.Page
      iex> get_parent_module_from_field_name("page", Brando.Pages.Page)
      Brando.Pages.Page
  """
  def get_parent_module_from_field_name(form_name, module) do
    case String.split(form_name, "[") do
      [_ | []] ->
        module

      [parent_singular | _] ->
        parent_singular_atom = String.to_existing_atom(parent_singular)

        module
        |> Brando.Blueprint.Relations.__relation__(parent_singular_atom)
        |> get_in([Access.key(:opts), :module])
    end
  end

  @doc """
  Set changeset action depending on if changeset has :id or not
  """
  def set_action(changesets) when is_list(changesets) do
    Enum.map(changesets, &set_action/1)
  end

  def set_action(changeset) do
    mutation_type = (Ecto.Changeset.get_field(changeset, :id) && :update) || :insert
    Map.put(changeset, :action, mutation_type)
  end

  @persistent_id "_persistent_id"
  def forms_from_field(field) do
    %Phoenix.HTML.FormField{field: field_name, form: parent_form} = field

    options =
      parent_form.options
      |> Keyword.take([:multipart])

    forms = parent_form.impl.to_form(parent_form.source, parent_form, field_name, options)
    seen_ids = for f <- forms, vid = f.params[@persistent_id], into: %{}, do: {vid, true}

    {forms, _} =
      Enum.map_reduce(forms, seen_ids, fn %Phoenix.HTML.Form{params: params} = form, seen_ids ->
        id =
          case params do
            %{@persistent_id => id} -> id
            %{} -> next_id(map_size(seen_ids), seen_ids)
          end

        form_id = "#{parent_form.id}_#{field_name}_#{id}"
        new_params = Map.put(params, @persistent_id, id)
        new_hidden = [{@persistent_id, id} | form.hidden]
        new_form = %{form | id: form_id, params: new_params, hidden: new_hidden}
        {new_form, Map.put(seen_ids, id, true)}
      end)

    forms
  end

  def name_for_value_or_values(form, field, values) when is_list(values) do
    Phoenix.HTML.Form.input_name(form, field) <> "[]"
  end

  def name_for_value_or_values(form, field, _value) do
    Phoenix.HTML.Form.input_name(form, field)
  end

  defp next_id(idx, %{} = seen_ids) do
    id_str = to_string(idx)

    if Map.has_key?(seen_ids, id_str) do
      next_id(idx + 1, seen_ids)
    else
      id_str
    end
  end

  def ensure_utc(nil), do: nil

  def ensure_utc(%NaiveDateTime{} = dt) do
    dt
    |> DateTime.from_naive!("Etc/UTC")
    |> DateTime.truncate(:second)
  end

  def ensure_utc(%DateTime{} = dt), do: dt

  def build_upload_key(filename, file_cfg) do
    filename =
      filename
      |> ensure_correct_extension()
      |> get_valid_filename(file_cfg)

    key = concat_with_upload_path(filename, file_cfg)

    cond do
      # `overwrite: true` is a request to write over whatever is there, so the
      # bucket is not consulted at all — asking and then renaming on a hit is
      # what defeated the option. `Brando.Uploads.Store`'s filesystem path
      # (`copy_uploaded_file/1`) and `Uploads.build_direct_filename/2` both branch
      # here; this one did not, so a documented option (`Brando.Type.FileConfig`)
      # had no effect on the CDN path.
      Map.get(file_cfg, :overwrite, false) -> key
      Brando.CDN.key_available?(key, file_cfg) -> key
      true -> unique_filename(key)
    end
  end

  defp concat_with_upload_path(filename, file_cfg) do
    Brando.config(:media_url)
    |> Path.join(Map.get(file_cfg, :upload_path))
    |> Path.join(filename)
    |> strip_leading_slash()
  end

  defp get_valid_filename("", _) do
    {:error, :empty_filename}
  end

  defp get_valid_filename(_, %{force_filename: forced_filename, overwrite: true})
       when is_binary(forced_filename) do
    forced_filename
  end

  defp get_valid_filename(filename, cfg) do
    case Map.get(cfg, :random_filename, false) do
      true ->
        random_filename(filename)

      _ ->
        slugify_filename(filename)
    end
  end

  def strip_leading_slash("/" <> rest), do: rest
  def strip_leading_slash(rest), do: rest

  def nilify_fields(struct_or_map, fields) when is_list(fields) do
    Enum.reduce(fields, struct_or_map, fn field, acc ->
      Map.put(acc, field, nil)
    end)
  end

  def apply_changes_recursively(changesets) when is_list(changesets) do
    Enum.map(changesets, &apply_changes_recursively/1)
  end

  def apply_changes_recursively(%Ecto.Changeset{action: action})
      when action in [:replace, :delete] do
    nil
  end

  def apply_changes_recursively(%Ecto.Changeset{changes: changes, data: data}) when changes == %{} do
    data
  end

  def apply_changes_recursively(%Ecto.Changeset{} = changeset) do
    changeset
    |> prepare_nested_changes()
    |> Ecto.Changeset.apply_changes()
  end

  def apply_changes_recursively(value), do: value

  # Apply lists and invalid polymorphic refs once, even under a single
  # association like an entry block's :block. Ecto applies the single
  # relations and propagates belongs_to keys.
  defp prepare_nested_changes(%{action: action} = changeset) when action in [:replace, :delete], do: changeset

  defp prepare_nested_changes(changeset) do
    Enum.reduce(changeset.changes, changeset, &prepare_nested_change/2)
  end

  defp prepare_nested_change({key, items}, changeset) when is_list(items) do
    values = for item <- items, not is_nil(value = apply_changes_recursively(item)), do: value
    put_plain_change(changeset, key, values)
  end

  defp prepare_nested_change({key, %Ecto.Changeset{} = child}, changeset) do
    case Map.get(changeset.types, key) do
      {tag, _} when tag in [:assoc, :embed] -> put_in(changeset.changes[key], prepare_nested_changes(child))
      _ -> put_plain_change(changeset, key, apply_changes_recursively(child))
    end
  end

  defp prepare_nested_change(_, changeset), do: changeset

  # Treat the applied value as a plain field for this call. Removing the
  # key can reorder an association and an explicit foreign key in a large map.
  defp put_plain_change(changeset, key, value) do
    %{changeset | changes: Map.put(changeset.changes, key, value), types: Map.put(changeset.types, key, :any)}
  end

  @doc """
  Check if an Ecto association is loaded (not nil, not `%Ecto.Association.NotLoaded{}`).

  Returns `true` if the key exists on `obj` and its value is neither `nil`
  nor `%Ecto.Association.NotLoaded{}`.
  """
  def loaded_assoc?(obj, key) do
    case Map.get(obj, key) do
      %Ecto.Association.NotLoaded{} -> false
      nil -> false
      _ -> true
    end
  end

  @doc """
  `path`, expanded, with every symlink along it resolved, as realpath(3)
  does: a relative link target is read from the real directory holding the
  link. Links followed are bounded, so a cycle ends where the limit is
  reached. The part of `path` that does not exist is kept as given.
  """
  @spec real_path(Path.t()) :: String.t()
  def real_path(path) do
    [root | parts] = path |> Path.expand() |> Path.split()
    walk_path(root, parts, 0)
  end

  defp walk_path(dir, [], _links), do: dir
  defp walk_path(dir, ["." | rest], links), do: walk_path(dir, rest, links)
  defp walk_path(dir, [".." | rest], links), do: walk_path(Path.dirname(dir), rest, links)

  defp walk_path(dir, [part | rest], links) do
    path = Path.join(dir, part)

    case links < 40 && File.read_link(path) do
      {:ok, target} ->
        case Path.split(target) do
          ["/" | target_parts] -> walk_path("/", target_parts ++ rest, links + 1)
          target_parts -> walk_path(dir, target_parts ++ rest, links + 1)
        end

      _not_a_link ->
        walk_path(path, rest, links)
    end
  end
end
