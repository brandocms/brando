defmodule Brando.Blueprint do
  @moduledoc """
  Declarative schema definition with admin UI, forms, listings, and content management.

  ## Basic usage

      use Brando.Blueprint,
        application: "MyApp",
        domain: "Projects",
        schema: "Project",
        singular: "project",
        plural: "projects"

      identifier ~H"{@entry.title}"
      absolute_url ~H"/projects/{@entry.slug}"

      trait :status
      trait :timestamped

      attributes do
        attribute :title, :string, required: true
        attribute :slug, :slug, required: true
      end

  ## Identifier

  Generates a title string for an entry, used in select inputs, multi-selects,
  entries relation selections, and persisted identifier records. Both HEEx and
  Liquex templates are supported — `@entry` is the entry struct.

  ### HEEx

      identifier ~H"{@entry.title}"
      identifier ~H"{@entry.title} [{@entry.category.name}]"

  ### Liquex

      identifier "{{ entry.title }}"
      identifier "{{ entry.title }} [{{ entry.category.name }}]"

  ### Disabling and persistence

      identifier false
      persist_identifier false

  When the template references associations (e.g. `@entry.category.name`),
  they are automatically detected and available via `__identifier_preloads__/0`,
  nested ones too (`@entry.album.artist.name` gives `album: [:artist]`).

  ## Absolute URL

  Defines the front-end URL for an entry, used for SEO, sitemaps,
  and admin preview links.

  ### HEEx

      absolute_url ~H"/projects/{@entry.slug}"
      absolute_url ~H"/projects/{@entry.category.slug}/{@entry.slug}"

  ### Liquex

      absolute_url "/projects/{{ entry.slug }}"

  ### i18n route helper

      absolute_url {:i18n, :project_path, :detail, [[:category, :slug], :slug]}

  ### Disabling

      absolute_url false

  Association references are automatically detected for preloads
  via `__absolute_url_preloads__/0`.

  ## Override Gettext module

      use Brando.Blueprint,
        application: "MyApp",
        gettext_module: MyApp.Gettext.Frontend

  ## Assets

      assets do
        asset :cover, :image, cfg: [...]
      end

  ## Relations

  ### Many to many

  Create the join schema:

      relations do
        relation :project, :belongs_to, module: Project
        relation :worker, :belongs_to, module: Worker
      end

  Then add the m2m relation:

      relations do
        relation :workers, :many_to_many, module: Worker, join_through: ProjectWorker, cast: true
      end

  ## Embedded schema

      data_layer :embedded

  ## UUID primary key

      primary_key :uuid

      relations do
        relation :some_module, :belongs_to, module: SomeModule, type: :binary_id
      end

  ## Schema type

  Blueprint schemas export `t/0` as their Ecto struct type. A schema can define
  its own `@type t` when it needs a more specific contract; Blueprint preserves
  the application-defined type.

  ## Extra changesets

  Add custom changeset functions for processing different subsets of fields:

      def name_changeset(schema, params, user \\\\ :system) do
        schema
        |> cast(params, [:name])
        |> validate_required([:name])
      end

  Then pass it to your mutation:

      {:ok, project} = Projects.update_project(
        project_id,
        %{"name" => "New Name"},
        user, changeset: &Projects.Project.name_changeset/3)
      )

  """

  import Brando.Blueprint.Utils

  alias Brando.Blueprint.Assets.Asset
  alias Brando.Blueprint.Config
  alias Brando.Exception.BlueprintError

  require Logger

  defstruct naming: %{},
            modules: %{},
            attributes: [],
            relations: [],
            assets: [],
            listings: [],
            form: %{},
            traits: []

  defmacro __using__(opts) do
    opts = Config.validate_use_options!(opts, __CALLER__)

    Module.register_attribute(__CALLER__.module, :application, accumulate: false)
    Module.put_attribute(__CALLER__.module, :application, Keyword.fetch!(opts, :application))
    Module.register_attribute(__CALLER__.module, :domain, accumulate: false)
    Module.put_attribute(__CALLER__.module, :domain, Keyword.fetch!(opts, :domain))
    Module.register_attribute(__CALLER__.module, :schema, accumulate: false)
    Module.put_attribute(__CALLER__.module, :schema, Keyword.fetch!(opts, :schema))
    Module.register_attribute(__CALLER__.module, :singular, accumulate: false)
    Module.put_attribute(__CALLER__.module, :singular, Keyword.fetch!(opts, :singular))
    Module.register_attribute(__CALLER__.module, :plural, accumulate: false)
    Module.put_attribute(__CALLER__.module, :plural, Keyword.fetch!(opts, :plural))
    Module.register_attribute(__CALLER__.module, :router_scope, accumulate: false)
    Module.put_attribute(__CALLER__.module, :router_scope, Keyword.get(opts, :router_scope))
    Module.register_attribute(__CALLER__.module, :content_icon, accumulate: false)

    gettext_module =
      case Keyword.get(opts, :gettext_module) do
        nil ->
          Module.concat([:"#{Keyword.fetch!(opts, :application)}Admin", Gettext])

        module ->
          module
      end

    Module.register_attribute(__CALLER__.module, :gettext_module, accumulate: false)
    Module.put_attribute(__CALLER__.module, :gettext_module, gettext_module)

    Module.register_attribute(__CALLER__.module, :traits, accumulate: true)
    Module.register_attribute(__CALLER__.module, :table_name, accumulate: false)
    Module.register_attribute(__CALLER__.module, :data_layer, accumulate: false)
    Module.register_attribute(__CALLER__.module, :primary_key, accumulate: false, persist: true)
    Module.register_attribute(__CALLER__.module, :allow_mark_as_deleted, accumulate: false)
    Module.register_attribute(__CALLER__.module, :factory, accumulate: false)

    extensions = Keyword.get(opts, :extensions, [])

    quote location: :keep do
      use Ecto.Schema
      use Gettext, backend: unquote(gettext_module)
      use Brando.Blueprint.Dsl, extensions: unquote(extensions)

      import Brando.Blueprint
      import Brando.Blueprint.AbsoluteURL
      import Brando.Blueprint.Assets
      import Brando.Blueprint.Attributes
      import Brando.Blueprint.Forms
      import Brando.Blueprint.Identifier.DSL
      import Brando.Blueprint.Listings
      import Brando.Blueprint.Naming
      import Brando.Blueprint.Relations
      import Brando.Blueprint.Trait
      import Brando.Blueprint.Translations
      import Brando.Blueprint.Utils
      import Brando.Utils.Schema
      import Ecto.Changeset
      import Phoenix.Component, except: [form: 1]

      require PolymorphicEmbed

      @after_compile Brando.Blueprint

      @data_layer :database
      @allow_mark_as_deleted false
      @factory %{}

      if String.downcase(@domain) == String.downcase(@plural) do
        @table_name "#{@plural}"
      else
        @table_name "#{String.downcase(@domain)}_#{@plural}"
      end

      def __blueprint__, do: true
      def __authorization__, do: []
      defoverridable __authorization__: 0
      def __absolute_url__(_), do: nil
      defoverridable __absolute_url__: 1

      def __has_absolute_url__, do: false
      defoverridable __has_absolute_url__: 0

      # Extra content SEO checks for this schema, run by `Brando.SEO.Audit`
      # after the built-in ones. Receives the audit row, returns `Brando.SEO.Check`s.
      def __seo_checks__(_row), do: []
      defoverridable __seo_checks__: 1

      # Every entry of a blueprint with an absolute_url has a URL on this site,
      # unless `absolute_url ..., only: ...` narrows it (see
      # `Brando.Blueprint.AbsoluteURL`).
      def __has_url__(_entry), do: __has_absolute_url__()
      defoverridable __has_url__: 1

      def __url_filter__, do: nil
      defoverridable __url_filter__: 0

      # Where links to an entry without a page here go, from
      # `absolute_url ..., link_others_to: field`.
      def __external_url__(_entry), do: nil
      defoverridable __external_url__: 1

      def __has_identifier__, do: false
      defoverridable __has_identifier__: 0

      @doc false
      # The names of the entry fields the identifier shows (`{{ entry.title }}`,
      # `{@entry.title}`): what makes an entry recognisable in lists.
      def __identifier_fields__, do: []
      defoverridable __identifier_fields__: 0

      def __persist_identifier__, do: true
      defoverridable __persist_identifier__: 0
    end
  end

  @doc """
  Customizes a Blueprint's registered permissions. Ordinary CRUD is inferred.

      authorization key: "my_app.projects", actions: [:approve], policy: MyApp.ProjectPolicy

  A policy implements `authorize(scope, action, entry)` and, for read restrictions,
  `scope(scope, action, query)`. Labels and group names are never permission keys.
  """
  defmacro authorization(options) do
    options = Brando.Blueprint.Authorization.validate!(options, __CALLER__)

    quote do
      def __authorization__, do: unquote(options)
    end
  end

  defmacro maybe_build_related_identifiers_modules(module, _name, relations) do
    # check if we have any :entries fields
    quote do
      entries_rels = Enum.filter(unquote(relations), &(&1.type == :entries))

      if entries_rels != [] do
        for entries_rel <- entries_rels do
          parent_table_name = @table_name
          parent_module = unquote(module)

          defmodule Module.concat([
                      unquote(module),
                      "#{Phoenix.Naming.camelize(to_string(entries_rel.name))}Identifier"
                    ]) do
            use Ecto.Schema

            import Ecto.Query

            schema "#{parent_table_name}_#{entries_rel.name}_identifiers" do
              Ecto.Schema.belongs_to(
                :parent,
                parent_module
              )

              Ecto.Schema.belongs_to(
                :identifier,
                Brando.Content.Identifier
              )

              Ecto.Schema.field(:sequence, :integer)
              Ecto.Schema.timestamps()
            end

            def changeset(struct, attrs, _user, sequence, _opts) do
              struct
              |> Ecto.Changeset.cast(attrs, [:parent_id, :identifier_id])
              |> Ecto.Changeset.change(sequence: sequence)
            end
          end
        end
      end
    end
  end

  defmacro maybe_build_blocks_modules(module, _name, relations) do
    # check if we have any :blocks fields
    quote do
      blocks_rels =
        Enum.filter(unquote(relations), &(&1.type == :has_many && &1.opts.module == :blocks))

      if blocks_rels != [] do
        for blocks_rel <- blocks_rels do
          parent_module = unquote(module)
          parent_table_name = @table_name

          defmodule Module.concat([
                      unquote(module),
                      "#{Phoenix.Naming.camelize(to_string(blocks_rel.name))}"
                    ]) do
            use Ecto.Schema

            import Ecto.Query

            alias Brando.Content.Block

            schema "#{parent_table_name}_#{blocks_rel.name}" do
              Ecto.Schema.belongs_to(:entry, parent_module)
              Ecto.Schema.belongs_to(:block, Block, on_replace: :update)
              Ecto.Schema.field(:sequence, :integer)
              Ecto.Schema.field(:marked_as_deleted, :boolean, default: false, virtual: true)
            end

            @join_table_name "#{parent_table_name}_#{blocks_rel.name}"
            def changeset(entry_block, attrs, user, recursive? \\ false) do
              entry_block
              |> Ecto.Changeset.cast(attrs, [:entry_id, :block_id, :sequence])
              |> Block.maybe_cast_recursive(recursive?, user)
              |> Ecto.Changeset.unique_constraint([:entry, :block],
                name: "#{@join_table_name}_entry_id_block_id_index"
              )
            end
          end
        end
      end
    end
  end

  defmacro build_attrs(attrs) do
    quote do
      Enum.map(unquote(attrs), fn
        %{name: :inserted_at} ->
          Ecto.Schema.timestamps()

        %{name: :updated_at} ->
          []

        attr ->
          Ecto.Schema.field(
            attr.name,
            to_ecto_type(attr.type),
            to_ecto_opts(attr.type, attr.opts)
          )
      end)
    end
  end

  defmacro build_relations(module, relations) do
    quote do
      Enum.map(unquote(relations), fn
        %{type: :belongs_to, name: name, opts: opts} ->
          referenced_module = Map.fetch!(opts, :module)

          Ecto.Schema.belongs_to(
            name,
            referenced_module,
            to_ecto_opts(:belongs_to, opts)
          )

        %{type: :has_one, name: name, opts: %{through: _through} = opts} ->
          Ecto.Schema.has_one(
            name,
            to_ecto_opts(:has_one, opts)
          )

        %{type: :has_one, name: name, opts: opts} ->
          referenced_module = Map.fetch!(opts, :module)

          Ecto.Schema.has_one(
            name,
            referenced_module,
            to_ecto_opts(:has_one, opts)
          )

        %{type: :many_to_many, name: name, opts: opts} ->
          Ecto.Schema.many_to_many(
            name,
            Map.fetch!(opts, :module),
            to_ecto_opts(:many_to_many, opts)
          )

        %{type: :has_many, name: name, opts: %{through: through} = opts} ->
          Ecto.Schema.has_many(
            name,
            to_ecto_opts(:has_many, opts)
          )

        %{type: :has_many, name: rel_name, opts: %{module: :blocks}} ->
          main_module = unquote(module)
          rel_module = rel_name |> to_string() |> Macro.camelize() |> then(&:"#{&1}")
          block_module = Module.concat([main_module, rel_module])

          [
            Ecto.Schema.field(:"rendered_#{rel_name}", :string),
            Ecto.Schema.field(:"rendered_#{rel_name}_at", :utc_datetime),
            Ecto.Schema.has_many(
              :"entry_#{rel_name}",
              block_module,
              preload_order: [asc: :sequence, asc: :id],
              on_replace: :delete,
              foreign_key: :entry_id
            )
          ]

        %{type: :has_many, name: :alternates, opts: %{module: :alternates}} ->
          main_module = unquote(module)
          alternate_module = Module.concat([main_module, Alternate])

          [
            Ecto.Schema.has_many(
              :alternates,
              alternate_module,
              on_replace: :delete,
              foreign_key: :linked_entry_id
            ),
            Ecto.Schema.has_many(
              :alternate_entries,
              through: [:alternates, :entry]
            )
          ]

        %{type: :has_many, name: name, opts: opts} ->
          Ecto.Schema.has_many(
            name,
            Map.fetch!(opts, :module),
            to_ecto_opts(:has_many, opts)
          )

        %{type: :embeds_one, name: name, opts: opts} ->
          Ecto.Schema.embeds_one(
            name,
            Map.fetch!(opts, :module),
            to_ecto_opts(:embeds_one, opts)
          )

        %{type: :embeds_many, name: name, opts: opts} ->
          Ecto.Schema.embeds_many(
            name,
            Map.fetch!(opts, :module),
            to_ecto_opts(:embeds_many, opts)
          )

        %{type: :entries, name: name, opts: opts} ->
          entries_module = opts.module

          [
            Ecto.Schema.has_many(
              name,
              entries_module,
              foreign_key: :parent_id,
              preload_order: [asc: :sequence, asc: :id],
              on_replace: :delete
            )
          ]

        relation ->
          require Logger

          Logger.error("==> relation type not caught")
          Logger.error(inspect(relation, pretty: true))
      end)
    end
  end

  defmacro build_assets(assets) do
    quote do
      Enum.map(unquote(assets), fn
        %Asset{type: type, name: name} when type in [:file, :video, :image, :gallery] ->
          referenced_module =
            type
            |> case do
              :file -> ["Brando", "Files", "File"]
              :video -> ["Brando", "Videos", "Video"]
              :image -> ["Brando", "Images", "Image"]
              :gallery -> ["Brando", "Galleries", "Gallery"]
            end
            |> Module.concat()

          on_replace = if type == :gallery, do: :delete, else: :update

          Ecto.Schema.belongs_to(
            name,
            referenced_module,
            on_replace: on_replace
          )

        asset ->
          require Logger

          Logger.error("==> asset type not caught, #{inspect(asset, pretty: true)}")
      end)
    end
  end

  defmacro build_schema(module, name, attrs, relations, assets) do
    quote location: :keep do
      Brando.Blueprint.maybe_build_related_identifiers_modules(
        unquote(module),
        unquote(name),
        unquote(relations)
      )

      schema unquote(name) do
        Brando.Blueprint.build_attrs(unquote(attrs))
        Brando.Blueprint.build_assets(unquote(assets))
        Brando.Blueprint.build_relations(unquote(module), unquote(relations))
      end

      Brando.Blueprint.maybe_build_blocks_modules(
        unquote(module),
        unquote(name),
        unquote(relations)
      )
    end
  end

  defmacro build_embedded_schema(module, _name, attrs, relations, assets) do
    quote location: :keep do
      embedded_schema do
        Brando.Blueprint.build_attrs(unquote(attrs))
        Brando.Blueprint.build_assets(unquote(assets))
        Brando.Blueprint.build_relations(unquote(module), unquote(relations))
      end
    end
  end

  @doc false
  defmacro maybe_define_schema_type do
    if Module.defines_type?(__CALLER__.module, {:t, 0}) do
      quote(do: :ok)
    else
      quote do
        @type t :: %__MODULE__{}
      end
    end
  end

  @doc """
  Returns persisted foreign-key fields cast directly for belongs-to relations.
  """
  @spec get_castable_relation_fields([map()]) :: [atom()]
  def get_castable_relation_fields(relations) do
    relations
    |> Enum.filter(&(&1.type == :belongs_to))
    |> Enum.map(&Brando.Blueprint.AssociationKey.for/1)
  end

  @doc """
  Returns persisted foreign-key fields cast directly for singular assets.
  """
  @spec get_castable_asset_fields([map()]) :: [atom()]
  def get_castable_asset_fields(assets) do
    assets
    |> Enum.filter(&(&1.type in [:file, :image, :video]))
    |> Enum.map(&Brando.Blueprint.AssociationKey.for/1)
  end

  @doc """
  Returns the persisted field key for a Blueprint relation or asset.
  """
  defdelegate get_relation_key(association), to: Brando.Blueprint.AssociationKey, as: :for

  def run_translations(module, translations, ctx \\ nil) do
    gettext_module = module.__modules__(:gettext)
    %{domain: domain, schema: schema} = module.__naming__()
    gettext_domain = String.downcase("#{domain}_#{schema}")

    Enum.map(translations, fn
      {key, value} when is_map(value) ->
        {key, run_translations(module, value, ctx || key)}

      {key, value} ->
        {key, Gettext.dgettext(gettext_module, gettext_domain, value)}
    end)
  end

  def build_id(application, domain, schema) do
    Enum.map_join([application, domain, schema], "-", &String.downcase/1)
  end

  defmacro factory(map) do
    quote do
      @factory unquote(map)
    end
  end

  @doc """
  Sets the content type's [Lucide](https://lucide.dev/icons) icon, shown in
  the admin sidebar, dashboard shortcuts, link picker, entry identifiers and
  listing headers. Checked at compile time.

      content_icon "folder-kanban"
  """
  defmacro content_icon(name) do
    quote do
      @content_icon unquote(name)
    end
  end

  defmacro table(table_name) do
    quote do
      @table_name unquote(table_name)
    end
  end

  defmacro data_layer(type) do
    quote do
      @data_layer unquote(type)
      @allow_mark_as_deleted unquote(type) == :embedded
    end
  end

  defmacro primary_key(:uuid) do
    quote do
      @primary_key {:id, :binary_id, autogenerate: true}
    end
  end

  defmacro primary_key(:id) do
    quote do
      @primary_key {:id, :id, autogenerate: true}
    end
  end

  defmacro primary_key(opts) do
    quote do
      @primary_key unquote(opts)
    end
  end

  @doc """
  Runs a changeset with complex validation and processing rules based on blueprint configuration.
  """
  def run_changeset(changeset_params) do
    runner = changeset_runner()
    runner.run(changeset_params)
  end

  @doc """
  Applies a sequence when the Blueprint implements the sequenced trait.
  """
  def maybe_sequence(changeset, module, sequence) do
    runner = changeset_runner()
    runner.maybe_sequence(changeset, module, sequence)
  end

  @doc """
  Validates required fields unless the changeset is a draft.
  """
  def maybe_validate_required(changeset, all_required_attrs) do
    runner = changeset_runner()
    runner.maybe_validate_required(changeset, all_required_attrs)
  end

  @doc """
  Return a list of preloads for a given schema
  """
  def preloads_for(schema, opts \\ []) do
    preloads = Module.concat(["Brando", "Blueprint", "Preloads"])
    preloads.for_schema(schema, opts)
  end

  @doc """
  Whether `module` is a Blueprint, loading it if need be. A module that does
  not load is not one.
  """
  @spec blueprint?(module()) :: boolean()
  def blueprint?(module), do: Code.ensure_loaded?(module) and function_exported?(module, :__blueprint__, 0)

  @doc """
  Whether entries of `module` have a publication status: its Blueprint's
  `status` attribute is of the `:status` type, declared by `Brando.Trait.Status`
  or by the Blueprint itself. A `status` of another type, such as an image's
  processing state, is not one.
  """
  @spec publication_status?(module()) :: boolean()
  def publication_status?(module),
    do:
      is_atom(module) and blueprint?(module) and
        match?(%{type: :status}, Brando.Blueprint.Attributes.__attribute__(module, :status))

  @doc """
  The Blueprint module `name` names (`"Elixir.MyApp.Projects.Project"` or
  `"MyApp.Projects.Project"`), or `nil`. For names from a request or stored
  content: a name no module has is `nil`, and no atom is created for it.
  """
  @spec from_name(term()) :: module() | nil
  # Not `Brando.Utils.existing_module/1`: Blueprints use this module at
  # compile time, and Brando.Utils would tie them to most of Brando.
  def from_name(name) when is_binary(name) do
    module = String.to_existing_atom(if String.starts_with?(name, "Elixir."), do: name, else: "Elixir." <> name)
    if blueprint?(module), do: module
  rescue
    ArgumentError -> nil
  end

  def from_name(_name), do: nil

  @doc """
  Returns true when the Blueprint stores its entries inside a parent entry's column.

  Embedded Blueprints own no table, so anything table-shaped — migrations,
  snapshots, context list functions — does not apply to them.

  The answer comes from the compiled Ecto schema rather than from
  `__data_layer__/0`, so it stays correct for a Blueprint that was compiled
  against an older Brando: `embedded_schema/1` leaves `__schema__(:source)` nil.
  """
  @spec embedded?(module()) :: boolean()
  def embedded?(module) do
    # `function_exported?/3` answers for the *loaded* module and does not load it,
    # so without this an unloaded Blueprint reads as not-embedded — and whether it
    # happens to be loaded depends on what ran before.
    Code.ensure_loaded?(module) and
      cond do
        function_exported?(module, :__schema__, 1) -> is_nil(module.__schema__(:source))
        function_exported?(module, :__data_layer__, 0) -> module.__data_layer__() == :embedded
        true -> false
      end
  end

  @doc """
  List all blueprints
  """
  @spec list_blueprints :: [module()]
  def list_blueprints do
    {:ok, app_modules} = :application.get_key(Brando.RuntimeConfig.get(:otp_app), :modules)

    app_modules
    |> Enum.uniq()
    |> load_modules()
    |> Enum.filter(&function_exported?(&1, :__blueprint__, 0))
  end

  @doc """
  Loads `modules` in one batch and returns them. Checking each module of an
  application in turn loads it on first use, one code server call at a time,
  and scans running side by side queue behind each other. Modules already
  loaded are left out of the batch, which costs about half a millisecond
  even when it has nothing to load.

  A module that fails to load stays in the list, unloaded, and is logged as
  a warning once per node.
  """
  @spec load_modules([module()]) :: [module()]
  def load_modules(modules) do
    with [_ | _] = unloaded <- Enum.reject(modules, &:erlang.module_loaded/1),
         {:error, failures} <- :code.ensure_modules_loaded(unloaded) do
      Enum.each(failures, &warn_not_loaded/1)
    end

    modules
  end

  # Once: the dashboard scans on every load, the publishing sweep every minute
  defp warn_not_loaded({module, reason}) do
    key = {__MODULE__, :not_loaded, module}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.warning(
        "#{inspect(module)} failed to load (#{inspect(reason)}), so Brando does not count it as a Blueprint or datasource"
      )
    end
  end

  # Brando's own Blueprints, sorted as its application lists its modules.
  # Kept by hand: scanning the `:brando` application for them loads every one
  # of its modules, about 1,700, and they stay loaded until the node restarts.
  # `test/brando/blueprints/brando_blueprints_test.exs` fails when a Blueprint
  # in lib/ is missing here. Names, not aliases: Blueprints use this module
  # at compile time, and an alias would tie each of them to all of these.
  @brando_blueprints Enum.map(
                       ~w(Content.Block Content.BlockIdentifier Content.Container Content.Module
                          Content.ModuleSet Content.ModuleSetModule Content.Palette Content.Palette.Color
                          Content.Ref Content.TableRow Content.TableTemplate Content.Template Content.Var
                          Content.Var.Option Files.File Forms.Field Forms.Form Forms.Messages
                          Forms.Recipient Galleries.Gallery Galleries.GalleryObject Images.Focal
                          Images.Image Navigation.Item Navigation.Menu Pages.Fragment Pages.Page
                          Pages.Property Revisions.Revision Sites.Config Sites.GlobalSet Sites.Identity
                          Sites.Identity.TypeConfig Sites.Link Sites.Meta Sites.Preview Sites.Redirect
                          Sites.SEO Sites.Service Users.User Users.UserConfig Videos.Video
                          Villain.Blocks.CommentBlock.Data Villain.Blocks.FileBlock.Data
                          Villain.Blocks.FragmentBlock.Data Villain.Blocks.GalleryBlock.Data
                          Villain.Blocks.GalleryObjectOverride Villain.Blocks.HeaderBlock.Data
                          Villain.Blocks.InputBlock.Data Villain.Blocks.MapBlock.Data
                          Villain.Blocks.MarkdownBlock.Data Villain.Blocks.MarkdownSourceBlock.Data
                          Villain.Blocks.MediaBlock.Data Villain.Blocks.PictureBlock.Data
                          Villain.Blocks.SvgBlock.Data Villain.Blocks.VideoBlock.Data),
                       &Module.concat("Brando", &1)
                     )

  @doc """
  Brando's own Blueprint modules, embedded ones included, loaded. Unlike
  `app_blueprints(:brando)`, it loads none of Brando's other modules.
  """
  @spec brando_blueprints :: [module()]
  def brando_blueprints do
    @brando_blueprints |> load_modules() |> Enum.filter(&function_exported?(&1, :__blueprint__, 0))
  end

  @doc """
  The Blueprint modules of the application `app`, loaded, in the order the
  application lists its modules; `[]` for an application that is not loaded.
  Loads every module of `app` to check it.
  """
  @spec app_blueprints(atom()) :: [module()]
  def app_blueprints(app) do
    case :application.get_key(app, :modules) do
      # Once loaded, `function_exported?/3` answers without calling into the
      # module, as `blueprint?/1` does, and skips one that failed to load.
      {:ok, modules} ->
        modules |> Enum.uniq() |> load_modules() |> Enum.filter(&function_exported?(&1, :__blueprint__, 0))

      _ ->
        []
    end
  end

  def list_blueprints(:include_brando) do
    brando_blueprints = [
      Module.concat(["Brando", "Pages", "Page"]),
      Module.concat(["Brando", "Pages", "Fragment"])
    ]

    # Brando's own tests run as the application :brando, which holds them too
    Enum.uniq(list_blueprints() ++ load_modules(brando_blueprints))
  end

  def get_singular(module) do
    singular = get_translation(module.__translations__(), [:naming, :singular])
    String.capitalize(singular || module.__naming__().singular)
  end

  def get_plural(module) do
    plural = get_translation(module.__translations__(), [:naming, :plural])
    String.capitalize(plural || module.__naming__().plural)
  end

  @default_icon "file"

  @doc """
  The blueprint's Lucide icon (`content_icon "..."`), or
  `"file"` when it sets none. Shown in the admin menu, dashboard, link picker
  and listing headers.
  """
  @spec get_icon(module()) :: String.t()
  def get_icon(module), do: module.__content_icon__() || @default_icon

  @doc """
  Whether `module` has an admin editor: the router defines the `:update`
  form route `module.__admin_route__(:update, [id])` links to. Every
  Blueprint generates `__admin_route__/2`, so its presence says nothing; a
  Blueprint with no admin routes raises `UndefinedFunctionError` from it, and
  one routed only for `:create` raises `ArgumentError`.

  `routes` are `Phoenix.Router.routes/1`, by default the application
  router's. `Brando.Doctor.Checks.AdminRoutes` checks the same route.
  """
  @spec admin_editor?(module(), [map()] | nil) :: boolean()
  def admin_editor?(module, routes \\ nil) do
    function_exported?(module, :__admin_route_helper__, 1) and
      route_defined?(routes || router_routes(), module.__admin_route_helper__(:update), :update)
  end

  @doc """
  Whether `routes` (`Phoenix.Router.routes/1`) define the route helper
  `helper` (`:admin_project_form_path`) for `action`. A helper's arity cannot
  tell: a route for `:create` alone exports the same arities as `:update`.
  """
  @spec route_defined?([map()], atom(), atom()) :: boolean()
  def route_defined?(routes, helper, action) do
    name = helper |> Atom.to_string() |> String.replace_suffix("_path", "")
    Enum.any?(routes, &(&1.helper == name and &1.plug_opts == action))
  end

  defp router_routes do
    router = Brando.RuntimeConfig.router()

    if Code.ensure_loaded?(router) and function_exported?(router, :__routes__, 0),
      do: Phoenix.Router.routes(router),
      else: []
  end

  defp get_translation(translations, path) do
    Enum.reduce(path, translations, fn
      _key, nil -> nil
      key, map when is_map(map) -> Map.get(map, key)
      key, keyword when is_list(keyword) -> Keyword.get(keyword, key)
    end)
  end

  defp changeset_runner, do: Module.concat(["Brando", "Blueprint", "ChangesetRunner"])

  # Shims for syntax `mix brando.migrate54` rewrites. Remove in 0.56 with the task.
  defmacro inputs_for(_, _, _) do
    deprecated(__CALLER__, "inputs_for/3 is deprecated. Migrate with mix brando.migrate54")
  end

  defmacro form_query(_) do
    deprecated(__CALLER__, "form_query/1 is deprecated. use query/1 instead. Migrate with mix brando.migrate54")
  end

  defmacro listing_query(_) do
    deprecated(__CALLER__, "listing_query/1 is deprecated. use query/1 instead. Migrate with mix brando.migrate54")
  end

  defmacro filters(_) do
    deprecated(__CALLER__, "filters/1 is deprecated. use filter/1 instead. Migrate with mix brando.migrate54")
  end

  defmacro actions(_) do
    deprecated(__CALLER__, "actions/1 is deprecated. use action/1 instead. Migrate with mix brando.migrate54")
  end

  defmacro actions(_, _) do
    deprecated(
      __CALLER__,
      "actions/2 is deprecated. use action/1 instead with default_actions <bool>. Migrate with mix brando.migrate54"
    )
  end

  # Legacy listing columns. `mix brando.migrate54` rewrites the common shapes
  # into a row component and lists the rest.
  defmacro field(_name, _type, _opts \\ []) do
    deprecated(__CALLER__, legacy_listing_column("field/3"))
  end

  defmacro template(_template, _opts \\ []) do
    deprecated(__CALLER__, legacy_listing_column("template/2"))
  end

  defp legacy_listing_column(call) do
    "#{call} in a listing is no longer supported and renders nothing. " <>
      "Replace the listing's field and template columns with a row component " <>
      "(component &__MODULE__.listing_row/1): mix brando.migrate54 converts the common shapes and " <>
      "lists the listings it leaves. See guides/blueprint_listings.md#rows"
  end

  defp deprecated(caller, message) do
    IO.warn(message, Macro.Env.stacktrace(caller))
  end

  def __after_compile__(env, _) do
    # In development, where `Brando.Authorization.Catalog` has kept the schemas there were
    :persistent_term.erase({__MODULE__, :schemas_by_key})

    Enum.each(env.module.__traits__(), fn {trait, opts} ->
      case trait.validate(env.module, opts) do
        true ->
          :ok

        :ok ->
          :ok

        other ->
          raise BlueprintError,
            message:
              "Trait #{inspect(trait)} returned invalid validation result #{inspect(other)} for #{inspect(env.module)}"
      end
    end)
  end
end
