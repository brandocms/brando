defmodule Brando.Datasource do
  @moduledoc """
  Helpers to register datasources for interfacing with the block editor

      datasources do
        datasource :all_posts_from_year do
          type :list
          list fn module, _language, %{"year" => year} ->
            {:ok, Repo.all(from t in module, where: t.year == ^year)}
          end
        end

        datasource :featured_entries do
          type :selection
          list fn _module, language, _vars ->
            Brando.Content.list_identifiers(
              [MyApp.Projects.Project, MyApp.Articles.Article],
              %{language: language, order: "asc schema, asc language, asc entry_id"})
          end

          get fn identifiers ->
            Brando.Content.get_entries_from_identifiers(
              identifiers,
              %{preload: [:categories, :cover, :palette]}
            )
          end
        end
      end

  ### List

  A set of entries is returned automatically

  #### Example

        datasource :all_posts_from_year do
          type :list
          list fn module, _language, %{"year" => year} ->
            {:ok, Repo.all(from t in module, where: t.year == ^year)}
          end
        end

        datasource :all_posts do
          type :list
          list fn _module, _language, _vars -> Posts.list_posts() end
        end

  The callback receives 3 arguments:

    - `module`
      The module the datasource is connected to

    - `language`
      The language the datasource was requested in

    - `vars`
      A map of variables passed on from the datasourced module. If the entry is
      rendered with `<.render_data conn={@conn} entry={@entry} />` you can also
      access the request in this map.

          Map.get(vars, "request")

      Within the request map there is a map of params you can use for matching
      categories or other URL data. An example var map:

          %{
            "category" => "animation",
            "request" => %{
              params: %{
                "category_slug" => "animation"
              },
              url: "/en/projects/animation"
            }
          }

  Datasource callbacks may also use an MFA tuple. Brando passes the runtime
  arguments first and appends the tuple's configured arguments:

      datasource :all_posts do
        type :list
        list {MyApp.Posts, :list_for_datasource, [status: :published]}
      end

      def list_for_datasource(module, language, vars, opts) do
        # ...
      end


  ### Selection

  User can pick entries manually.

  Requires both a `list` function and a `get` function.

  - The `list` function receives the module, language and datasource arguments and
    must return a list of identifiers (`Brando.Content.Identifier`)

    ```
    fn module, language, _vars ->
      Brando.Content.list_identifiers(module, %{language: language, order: "asc language, asc entry_id"})
    end
    ```

    You can also supply multiple modules:

    ```
    fn _module, language, _vars ->
      Brando.Content.list_identifiers(
        [MyApp.Projects.Project, MyApp.Articles.Article],
        %{language: language, order: "asc schema, asc language, asc entry_id"})
    end
    ```


  - The get function receives selected identifiers as an argument and must return
    the ordered selected entries

    ```
    fn identifiers ->
      Brando.Content.get_entries_from_identifiers(
        identifiers,
        %{preload: [:categories, :cover, :palette]}
      )
    end
    ```

  ## Example

  In your schema:

      datasources do
        datasource :all_posts_from_year do
          type :list
          list fn module, _language, %{"year" => year} ->
            {:ok, Repo.all(from t in module, where: t.year == ^year)}
          end
        end

        datasource :featured_entries do
          type :selection
          list fn _module, language, _vars ->
            Brando.Content.list_identifiers(
              [MyApp.Projects.Project, MyApp.Articles.Article],
              %{language: language, order: "asc schema, asc language, asc entry_id"})
          end

          get fn identifiers ->
            Brando.Content.get_entries_from_identifiers(
              identifiers,
              %{preload: [:categories, :cover, :palette]}
            )
          end
        end
      end

  `get` also accepts an MFA tuple and follows the same runtime-arguments-first
  convention.

  These data source points are now available through the block editor when you create a Datasource block.

  ## Common issues

  If your datasource fetches related items, pages using your datasource might not be updated
  when these related items are created, updated or deleted.

  For instance:

  We have a schema `Area` that has many `Grantee`s.

  The `Area` has this datasource:

      datasource :all_areas_with_grants do
        type :list
        list fn _module, _language, _vars ->
          grantee_query = from(t in Areas.Grantee, where: t.status == :published, order_by: t.name)
          opts = %{order: [{:asc, :name}], status: :published, preload: [{:grantees, grantee_query}]}
          Areas.list_areas(opts)
        end
      end

  On a page we have a `ModuleBlock` with a datasource that grabs `:all_areas_with_grants`.
  When deleting or updating a grant, this module will not be updated since the datasource
  is listening for `Area` changes, which are not triggered.

  To solve, we can add it as a callback to each mutation for `Grantee`:

      mutation :create, Grantee do
        fn entry ->
          # update datasource that references :all_areas_with_grants
          Brando.Datasource.update_datasource({Area, :list, :all_areas_with_grants}, entry)
        end
      end

      mutation :update, Grantee do
        fn entry ->
          # update datasource that references :all_areas_with_grants
          Brando.Datasource.update_datasource({Area, :list, :all_areas_with_grants}, entry)
        end
      end

      mutation :delete, Grantee do
        fn entry ->
          # update datasource that references :all_areas_with_grants
          Brando.Datasource.update_datasource({Area, :list, :all_areas_with_grants}, entry)
        end
      end

  OR if you know that all changes to the `:all_areas_with_grants` are coming from `Grantee`
  mutations, you can move the datasource to the `Grantee` schema instead!
  """
  alias Brando.Blueprint.Callback
  alias Brando.Content
  alias Brando.Datasource.Invalidation
  alias Brando.Datasource.Registry

  @doc """
  List all registered data sources
  """
  @deprecated "Datasources are imported through the blueprint now. Remove `use Brando.Datasource`"
  defmacro __using__(_) do
    quote do
      import Brando.Datasource, only: [list: 2, get: 1, selection: 3]
    end
  end

  @doc """
  Returns all datasources registered by `module`.
  """
  @spec datasources(module()) :: [struct()]
  def datasources(module), do: Registry.all(module)

  @doc """
  Returns the keys for datasources of `type` registered by `module`.
  """
  @spec datasources(module(), atom()) :: [atom()]
  def datasources(module, type), do: Registry.keys(module, type)

  @doc """
  Finds a datasource by key, optionally restricting it to `type`.
  """
  @spec get_datasource(module(), atom(), atom()) :: struct() | nil
  def get_datasource(module, type, key), do: Registry.get(module, type, key)

  @doc """
  Show all available datasources
  """
  @spec list_datasources() :: {:ok, [String.t()]}
  def list_datasources, do: Registry.list_modules()

  @doc """
  List keys for module
  """
  @spec list_datasource_keys(module() | String.t()) :: {:ok, %{optional(atom()) => [atom()]}}
  def list_datasource_keys(module_name), do: Registry.grouped_keys(module_name)

  @doc """
  Grab list of entries from database.

  `type` is the datasource's type, `:list` for a list module and
  `:selection` or `:single` for picker options. A single datasource with
  only a `get` callback returns no choices. A list and a selection may
  share a key; with `:*`, the list is found first.
  """
  def list_results(module_binary, key, vars, language, type \\ :*) do
    {module, atom_key} = Registry.resolve(module_binary, key)

    case get_datasource(module, type, atom_key) do
      %{type: :single, list: nil} -> {:ok, []}
      ds -> Callback.call(ds.list, [module_binary, language, vars])
    end
  end

  @doc """
  Get selection by [ids] from database
  """
  def get_selection(_module_binary, _key, []), do: {:ok, []}
  def get_selection(_module_binary, _key, nil), do: {:ok, []}

  def get_selection(module_binary, key, ids) do
    {module, atom_key} = Registry.resolve(module_binary, key)
    ds = get_datasource(module, :selection, atom_key)
    {:ok, identifiers} = Content.list_identifiers(ids)
    Callback.call(ds.get, [identifiers])
  end

  @doc """
  The entry a `:single` datasource block shows, as a list: the first of
  `ids` (the block's identifier ids, in order) through the datasource's
  `get`, or `{:ok, []}` when none is chosen or the datasource finds none.
  """
  @spec get_single_entries(module() | String.t(), atom() | String.t(), [integer()] | nil) :: {:ok, list()}
  def get_single_entries(module_binary, key, ids) do
    case fetch_single_entries(module_binary, key, ids) do
      {:ok, _} = result -> result
      _error -> {:ok, []}
    end
  end

  @doc "Like `get_single_entries/3`, preserving a lookup failure so the renderer can distinguish it from an empty result."
  def fetch_single_entries(_module_binary, _key, ids) when ids in [nil, []], do: {:ok, []}

  def fetch_single_entries(module_binary, key, [id | _]) do
    case Content.list_identifiers([id]) do
      {:ok, [identifier]} ->
        case get_single(module_binary, key, identifier) do
          {:ok, nil} -> {:ok, []}
          {:ok, entry} -> {:ok, [entry]}
          error -> error
        end

      other ->
        other
    end
  end

  @doc """
  Grab single entry from database
  """
  def get_single(module_binary, key, identifier) do
    {module, atom_key} = Registry.resolve(module_binary, key)
    ds = get_datasource(module, :single, atom_key)
    Callback.call(ds.get, [identifier])
  end

  @doc """
  Look through all villains for datasources using `schema`
  """
  def update_datasource(datasource_module, entry \\ nil) do
    Invalidation.update(datasource_module, entry)
  end

  @doc """
  Check if `schema` is a datasource
  """
  @spec datasource?(module() | {module(), atom(), atom()}) :: boolean()
  def datasource?(schema), do: Registry.datasource?(schema)

  @doc """
  Returns datasource editor metadata for `type` and `query`.
  """
  @spec get_meta(module() | String.t(), atom(), atom() | String.t()) :: [struct()] | nil
  def get_meta(module, type, query) do
    Registry.meta(module, type, query)
  end

  ## DEPRECATED — keep until 0.56. `mix brando.migrate54` rewrites these calls,
  ## and a 0.53 application must still compile far enough to run that task.

  @deprecated "list/2 outside of datasource/1 is deprecated. Wrap inside datasource/1"
  defmacro list(_, {_, _, [{_, _, [[_, _], _]}]}, _) do
    raise "datasource :list callbacks with 2 arity is deprecated. use `fn module, language, vars -> ... end` instead"
  end

  @deprecated "list/2 outside of datasource/1 is deprecated. Wrap inside datasource/1"
  defmacro list(_key, _fun) do
    nil
  end

  @deprecated "single/2 outside of datasource/1 is deprecated. Wrap inside datasource/1"
  defmacro single(_key, _fun) do
    nil
  end

  defmacro selection(_, {_, _, [{_, _, [[_, _], _]}]}, _) do
    raise "datasource :selection LIST callbacks with 2 arity is deprecated. use `fn module, language, vars -> ... end` instead"
  end

  defmacro selection(_, _, {_, _, [{_, _, [[_, _], _]}]}) do
    raise "datasource :selection GET callbacks with 2 arity (module, ids) is deprecated. use `fn identifiers -> ... end` instead"
  end

  @deprecated "selection/3 outside of datasource/1 is deprecated. Wrap inside datasource/1"
  defmacro selection(_key, _list_fun, _get_fun) do
    nil
  end
end
