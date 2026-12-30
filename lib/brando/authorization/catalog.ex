defmodule Brando.Authorization.Catalog do
  @moduledoc """
  The code-owned catalog of actions exposed by Brando and application Blueprints.

  Permission keys are stable strings. Labels are presentation; neither labels nor
  group names confer authority. New capabilities are never implicitly added to an
  existing group's grants.
  """

  @content_scopes [:standalone, :site]
  # Module and container code compiles into the server and runs on render.
  # Writing it is installation authority: only superusers have it, and no
  # group can be granted it.
  @code_schemas [Brando.Content.Module, Brando.Content.Container]
  @read_actions [:read, :export]
  @internal_schemas [
    Brando.Revisions.Revision,
    Brando.Content.Var,
    Brando.Sites.Preview,
    Brando.Content.Block,
    Brando.Content.Identifier
  ]
  @operation_resources [
    {:markdown_sources, "brando.markdown_sources", "Markdown sources", "Content",
     [:read, :create, :update, :sync, :publish], [:standalone, :site]},
    {:backend, "brando.admin", "Backend", "Workspace", [:access], [:standalone, :site, :installation]},
    {:profile, "brando.profile", "Own profile", "Workspace", [:read, :update], [:standalone, :site, :installation]},
    {:groups, "brando.groups", "Groups", "Access", [:read, :create, :update, :delete, :assign],
     [:standalone, :site, :installation]},
    {:sites, "brando.sites", "Sites", "Installation", [:read, :create, :update, :delete], [:installation]},
    {:environments, "brando.environments", "Environments", "Settings", [:read, :create, :update, :delete, :promote],
     [:site]},
    # Building, deploying and scheduling put content online; `configure`
    # decides where and how: the deployment settings, the SSH key and host
    # keys, and what a deploy may delete on the target (`Brando.SSG.Builds`).
    {:publishing, "brando.publishing", "Builds & deployments", "Settings",
     [:read, :build, :deploy, :schedule, :configure], [:site]},
    {:frontend_assets, "brando.frontend_assets", "Frontend assets", "Installation", [:read, :update], [:installation]},
    {:shared_library, "brando.shared_library", "Shared content library", "Installation", [:read, :update],
     [:installation]},
    {:utilities, "brando.utilities", "Utilities & caches", "Settings", [:read, :update], [:standalone, :site]},
    # Reviewing and applying the module definitions a release ships, and
    # keeping or reverting an apply (`Brando.Content.Definitions.Release`).
    # What it writes is the release's code or what an apply replaced, never
    # the holder's own, so it isn't a superuser's alone as module code is.
    # No preset grants it.
    {:module_definitions, "brando.module_definitions", "Release module definitions", "Settings", [:apply],
     [:standalone, :site]},
    {:activity, "brando.activity", "Activity", "Settings", [:read], [:standalone, :site]},
    # Everyone's sign-ins, failed attempts and changes to passwords and
    # two-factor settings, with IP addresses (`Brando.Users.SecurityLog`). With
    # several sites only superusers see them, whatever the grant.
    {:security_log, "brando.security_log", "Security log", "Access", [:read], [:standalone, :site]},
    # Managing webhooks shows content metadata (type, id, URL, status,
    # changed field names) for every content type, drafts included: the
    # payload goes to a URL the manager chooses (guides/webhooks.md).
    {:webhooks, "brando.webhooks", "Webhooks", "Settings", [:manage], [:standalone, :site]},
    # Notification routes send entry titles and people's names to a Slack or
    # Teams channel, or by email to users, as the manager chooses
    # (`Brando.Notifications.Routing`).
    {:notifications, "brando.notifications", "Notifications", "Settings", [:manage], [:standalone, :site]},
    # Connecting a tool over MCP (`Brando.MCP`): `connect` lets a person with
    # two-factor authentication connect Claude, ChatGPT and the like to read
    # content and propose changes as them; `manage` turns the endpoint on and
    # sees and revokes everyone's connections. No preset grants `connect`.
    {:mcp, "brando.mcp", "Connected AI tools", "Settings", [:connect, :manage], [:standalone, :site]},
    # Renaming, updating and deleting the listing views other people share
    # (`Brando.ListingViews`). Everyone manages their own views without it.
    {:listing_views, "brando.listing_views", "Shared listing views", "Settings", [:manage], [:standalone, :site]},
    {:assistant, "brando.assistant", "Content assistant", "Content", [:use, :configure], [:standalone, :site]}
  ]
  # A grant of the action in the value includes the one in the key: setting
  # up a global set includes filling in its values. `held?/2` reads this.
  @implied_actions %{{Brando.Sites.GlobalSet, :update_values} => :update}

  @doc "Lists all permissions, including application resources."
  def all do
    (operations() ++ Enum.flat_map(schemas(), &for_schema/1))
    |> validate!()
    |> Enum.sort_by(&{&1.section, &1.label, &1.action})
  end

  @doc "Rejects ambiguous keys instead of silently combining unrelated resources."
  def validate!(permissions) do
    permissions
    |> Enum.group_by(& &1.key)
    |> Enum.each(fn {key, entries} ->
      subjects = entries |> Enum.map(& &1.subject) |> Enum.uniq()

      if length(subjects) > 1,
        do:
          raise(
            ArgumentError,
            "duplicate authorization key #{inspect(key)} for #{inspect(subjects)}; declare distinct authorization keys"
          )
    end)

    Enum.uniq_by(permissions, & &1.key)
  end

  @doc "Finds a supported permission. Unknown actions/resources return nil."
  def get(action, %{__struct__: schema}), do: get(action, schema)

  def get(action, subject) when is_atom(action) and is_atom(subject) do
    permissions = if blueprint?(subject), do: for_schema(subject), else: operations()

    case Enum.find(permissions, &(&1.subject == subject and &1.action == action)) do
      nil ->
        nil

      permission ->
        conflicts =
          schemas_by_key()
          |> Map.get(permission.resource, [])
          |> List.delete(subject)
          |> Enum.flat_map(&for_schema/1)

        validate!([permission | operations() ++ conflicts])
        permission
    end
  end

  def get(_, _), do: nil

  @doc "Returns the catalog entry for a persisted permission key."
  def fetch(key) when is_binary(key), do: Enum.find(all(), &(&1.key == key))
  def fetch(_), do: nil

  @doc "The supported actions for one Blueprint, derived from its context API."
  def for_schema(schema) do
    if blueprint?(schema) and schema not in @internal_schemas and not is_nil(schema.__schema__(:source)) do
      options = if function_exported?(schema, :__authorization__, 0), do: schema.__authorization__(), else: []
      context = schema.__modules__().context
      naming = schema.__naming__()
      # Once per schema: each check of a context that does not exist asks the
      # code server, which compiles and loads for every other process
      functions = if Code.ensure_loaded?(context), do: context.__info__(:functions), else: []

      actions =
        [
          {:read, "get_#{naming.singular}", 1},
          {:create, "create_#{naming.singular}", 2},
          {:update, "update_#{naming.singular}", 3},
          {:delete, "delete_#{naming.singular}", 2},
          {:duplicate, "duplicate_#{naming.singular}", 2}
        ]
        |> Enum.filter(fn {_action, name, arity} -> exported?(functions, name, arity) end)
        |> Enum.map(&elem(&1, 0))
        |> extra_actions(schema)
        |> Kernel.++(Keyword.get(options, :actions, []))
        |> Enum.uniq()

      resource = resource_key(schema)
      section = Keyword.get(options, :section, section(schema))
      scopes = if schema == Brando.Users.User, do: [:standalone, :installation], else: @content_scopes
      label = Brando.Blueprint.get_plural(schema)

      Enum.map(actions, &permission(schema, resource, label, section, &1, scopes))
    else
      []
    end
  end

  @doc """
  The permission `action` takes on entries of `schema`: its own, or `update`
  when the type has none. `restore`, `publish` and `schedule` come with a trash,
  a status and a publishing date, but the revisions of a type without them can
  be activated and scheduled too, and there that only changes the entry.
  """
  @spec action_for(atom(), module()) :: atom()
  def action_for(action, schema),
    do: if(Enum.any?(for_schema(schema), &(&1.action == action)), do: action, else: :update)

  @doc "Lists registered schemas, without turning submitted strings into atoms."
  def schemas do
    Enum.uniq(Brando.Blueprint.brando_blueprints() ++ Brando.Blueprint.app_blueprints(Brando.RuntimeConfig.get(:otp_app)))
  end

  # Which schemas have a resource key, for `get/2`: every permission check asks,
  # some hundred of them for one admin page, and reading the key of every schema
  # takes far longer than the rest of the check. It follows from the code alone, not
  # from groups or sites, so it is kept until the application's modules are others,
  # one of the schemas is compiled again or a new Blueprint is
  # (`Brando.Blueprint.__after_compile__/2`).
  @kept {Brando.Blueprint, :schemas_by_key}
  defp schemas_by_key do
    modules = :application.get_key(Brando.RuntimeConfig.get(:otp_app), :modules)

    with {^modules, versions, by_key} <- :persistent_term.get(@kept, nil),
         true <- Enum.all?(versions, fn {schema, version} -> version(schema) == version end) do
      by_key
    else
      _ -> read_schemas_by_key(modules)
    end
  end

  defp read_schemas_by_key(modules) do
    schemas = schemas()
    by_key = schemas |> Enum.reject(&(&1 in @internal_schemas)) |> Enum.group_by(&resource_key/1)
    :persistent_term.put(@kept, {modules, Enum.map(schemas, &{&1, version(&1)}), by_key})
    by_key
  end

  # Loads a module the code reloader has purged, and is nil for one that is gone
  defp version(schema), do: if(Code.ensure_loaded?(schema), do: :erlang.get_module_info(schema, :md5))

  @doc "Resolves a schema name against registered resources only."
  def schema(name) when is_binary(name), do: Enum.find(schemas(), &(to_string(&1) == name and for_schema(&1) != []))
  def schema(schema) when is_atom(schema), do: if(schema in schemas() and for_schema(schema) != [], do: schema)
  def schema(_), do: nil

  @doc """
  Whether entries of `schema` have a publication status, which takes the
  `publish` permission to change: `Brando.Blueprint.publication_status?/1`.
  """
  defdelegate publication_status?(schema), to: Brando.Blueprint

  @superuser_fields %{Brando.Pages.Fragment => [:wrapper]}

  @doc """
  The fields of `schema` only superusers may set, in both modes: markup or
  code printed as it is, such as a fragment's `wrapper`. Anyone else may
  write the rest of the entry, and copy one that holds them.
  """
  def superuser_only_fields(%{__struct__: schema}), do: superuser_only_fields(schema)
  def superuser_only_fields(schema), do: Map.get(@superuser_fields, schema, [])

  @doc """
  Whether `action` on `subject` (a schema or one of its entries) writes
  server-evaluated code: creating, changing, copying or deleting a module or
  container. Only superusers may, in both authorization modes.
  """
  def superuser_only?(action, %{__struct__: schema}), do: superuser_only?(action, schema)
  def superuser_only?(action, subject), do: subject in @code_schemas and action not in @read_actions

  @doc "The keys of the permissions only superusers hold (`superuser_only?/2`)."
  def superuser_only_keys, do: all() |> Enum.filter(& &1.superuser_only) |> MapSet.new(& &1.key)

  @doc """
  Whether `grants`, a map keyed by permission key, holds `permission`: its own
  key, or one whose grant includes it, as `update` on global sets includes
  `update_values`.
  """
  def held?(grants, %{key: key, implied_by: implied_by}),
    do: Enum.any?([key | implied_by], &Map.has_key?(grants, &1))

  @doc "Default grants for a fresh preset. Existing groups are not modified."
  def preset_permissions(:user, _kind), do: []
  def preset_permissions(:superuser, _kind), do: []

  def preset_permissions(preset, kind) do
    all()
    |> Enum.filter(&(kind in &1.scopes and in_preset?(preset, &1)))
    |> Enum.map(& &1.key)
  end

  # Connecting tools over MCP is granted to people one group at a time.
  defp in_preset?(_preset, %{subject: :mcp, action: :connect}), do: false
  defp in_preset?(_preset, %{subject: :module_definitions}), do: false
  defp in_preset?(_preset, %{superuser_only: true}), do: false
  defp in_preset?(:admin, permission), do: permission.delegable

  # Editors fill in global values, as in legacy mode, but leave the
  # definitions (keys, types, options) to whoever sets the sets up. They put
  # a static site's content online, and leave how it is published to Admin.
  defp in_preset?(:editor, permission) do
    permission.section in ["Content", "Media"] or permission.subject in [:backend, :profile] or
      {permission.subject, permission.action} == {Brando.Sites.GlobalSet, :update_values} or
      (permission.subject == :publishing and permission.action in [:read, :build, :deploy]) or
      (permission.action == :read and
         permission.subject in [
           Brando.Content.Module,
           Brando.Content.Container,
           Brando.Content.Palette,
           Brando.Content.ModuleSet,
           Brando.Content.TableTemplate,
           Brando.Content.Template,
           Brando.Sites.GlobalSet
         ])
  end

  defp in_preset?(_preset, _permission), do: false

  defp operations do
    Enum.flat_map(@operation_resources, fn {subject, key, label, section, actions, scopes} ->
      Enum.map(actions, &permission(subject, key, label, section, &1, scopes))
    end)
  end

  defp permission(subject, resource, label, section, action, scopes) do
    superuser_only = superuser_only?(action, subject)

    %{
      key: "#{resource}.#{action}",
      resource: resource,
      subject: subject,
      label: label,
      section: section,
      action: action,
      scopes: scopes,
      delegable: section != "Installation" and subject != Brando.Users.User and not superuser_only,
      superuser_only: superuser_only,
      implied_by: implied_by(subject, resource, action)
    }
  end

  defp implied_by(subject, resource, action) do
    case Map.fetch(@implied_actions, {subject, action}) do
      {:ok, broader} -> ["#{resource}.#{broader}"]
      :error -> []
    end
  end

  defp default_key(schema) do
    namespace = schema.__modules__().application |> Module.split() |> Enum.map_join("_", &Macro.underscore/1)
    "#{namespace}.#{schema.__schema__(:source)}"
  end

  defp resource_key(schema) do
    options = if function_exported?(schema, :__authorization__, 0), do: schema.__authorization__(), else: []
    Keyword.get(options, :key, default_key(schema))
  end

  defp section(schema) do
    case schema.__schema__(:source) do
      source when source in ["images", "files", "videos", "galleries", "media_folders"] -> "Media"
      "users" -> "Access"
      "sites_" <> _ -> "Settings"
      "navigation_" <> _ -> "Settings"
      "content_" <> _ -> "Settings"
      _ -> "Content"
    end
  end

  defp extra_actions(actions, schema) do
    fields = schema.__schema__(:fields)

    actions
    |> maybe_add(:read in actions, :export)
    |> maybe_add(:update in actions and :sequence in fields, :reorder)
    |> maybe_add(:update in actions and :deleted_at in fields, :restore)
    |> maybe_add(:update in actions and publication_status?(schema), :publish)
    |> maybe_add(:update in actions and :publish_at in fields, :schedule)
  end

  defp maybe_add(actions, true, action), do: actions ++ [action]
  defp maybe_add(actions, false, _action), do: actions

  defp exported?(functions, name, arity) do
    Enum.any?(functions, fn {fun, count} -> Atom.to_string(fun) == name and count == arity end)
  end

  defp blueprint?(module) do
    is_atom(module) and Code.ensure_loaded?(module) and function_exported?(module, :__blueprint__, 0)
  end
end
