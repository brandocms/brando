defmodule Brando.Sites do
  @moduledoc """
  Context for Sites
  """
  use Brando.Query

  import Ecto.Query

  require Logger

  alias Brando.Authorization.Boundary
  alias Brando.Cache
  alias Brando.Content.Blocks, as: ContentBlocks
  alias Brando.Content.Var
  alias Brando.Content.VarGuard
  alias Brando.Repo
  alias Brando.Sites.GlobalSet
  alias Brando.Sites.GlobalValues
  alias Brando.Sites.Identity
  alias Brando.Sites.Preview
  alias Brando.Sites.SEO
  alias Brando.Villain.RenderInvalidation

  @type id :: integer | binary
  @type params :: map
  @type changeset :: Ecto.Changeset.t()
  @type identity :: Brando.Sites.Identity.t()
  @type seo :: Brando.Sites.SEO.t()
  @type global_set :: Brando.Sites.GlobalSet.t()
  @type user :: Brando.Users.User.t()

  #
  # Identity

  query :list, Identity, do: fn query -> from(q in query) end

  filters Identity do
    fn
      {:language, language}, query ->
        from(q in query, where: q.language == ^language)
    end
  end

  query :single, Identity, do: fn q -> q end

  matches Identity do
    fn
      {:id, id}, query ->
        from t in query, where: t.id == ^id

      {:language, language}, query ->
        from t in query, where: t.language == ^language
    end
  end

  @doc """
  Create new identity
  """
  mutation :create, Identity do
    fn entry ->
      renamed? = renamed?(entry)

      {:ok, entry}
      |> Cache.Identity.update()
      |> update_villains_referencing_identity()
      |> update_breadcrumbs_on_rename(renamed?)
    end
  end

  @doc """
  Update existing identity
  """
  # Services are cast as a nested collection, so the entry must carry them
  # before the changeset runs — whether the caller passed an id or a struct.
  mutation :update, {Identity, preload: [services: :identifier]} do
    fn entry, changeset ->
      renamed? = Brando.Tenant.mode() == :multi and present(changeset.data.name) != present(entry.name)

      {:ok, entry}
      |> Cache.Identity.update()
      |> update_villains_referencing_identity()
      |> update_breadcrumbs_on_rename(renamed?)
    end
  end

  # The identity screen makes a language's identity by copying the first one
  mutation :duplicate, {Identity, change_fields: [:name]} do
    fn entry ->
      renamed? = renamed?(entry)

      {:ok, entry}
      |> Cache.Identity.update()
      |> update_villains_referencing_identity()
      |> update_breadcrumbs_on_rename(renamed?)
    end
  end

  # In `:multi` the home entry of each stored trail carries the identity's
  # name (`site_name/1`). For a new identity, which has no earlier record:
  # read before the identity cache rebuilds, and a cold cache counts as a
  # rename.
  defp renamed?(%Identity{language: language, name: name}) do
    Brando.Tenant.mode() == :multi and
      case Cache.get_site(:identity) do
        nil -> true
        identities -> present(Map.get(Map.get(identities, to_string(language), %{}), :name)) != present(name)
      end
  end

  # Late, so it runs after the identity cache's rebuild, which waits for the
  # transaction around the caller to commit.
  defp update_breadcrumbs_on_rename({:ok, %Identity{language: language}} = result, true) do
    key = {__MODULE__, :breadcrumbs, language, Brando.Tenant.current_prefix()}
    work = Brando.Tenant.capture_context(fn -> update_breadcrumbs_for_language(language) end)
    Brando.Repo.after_commit(key, work, late: true)
    result
  end

  defp update_breadcrumbs_on_rename(result, _renamed?), do: result

  # Outside a transaction `after_commit/3` runs it at once: the identity is
  # saved by then, so a failure is logged rather than raised to the caller.
  defp update_breadcrumbs_for_language(language) do
    Brando.Pages.update_breadcrumbs_for_language(language)
  rescue
    error ->
      Logger.error(
        "[Brando.Sites] Computing the #{language} breadcrumbs again failed: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )
  end

  @doc """
  Create default identity
  """
  def create_default_identity(language \\ nil) do
    language_cfg = language || Brando.Languages.default_language()
    language = (is_binary(language_cfg) && String.to_existing_atom(language_cfg)) || language_cfg

    default_identity = %Identity{
      name: "Organization name",
      alternate_name: "Short form",
      email: "mail@domain.tld",
      phone: "+47 00 00 00 00",
      address: "Testveien 1",
      zipcode: "0000",
      city: "Oslo",
      country: "NO",
      title_prefix: "CompanyName | ",
      title: "Welcome!",
      title_postfix: "",
      logo: nil,
      language: language
    }

    Brando.Repo.insert!(default_identity)
  end

  @doc """
  The name the current site goes by in `language`: its pages' `og:site_name`
  and the title of the first entry in their breadcrumbs.

  In `tenancy_mode: :multi`, the first that is set of the identity's `name`
  for `language`, the current site's `name` and `config :brando, :app_name`.
  Otherwise `app_name`.
  """
  @spec site_name(String.t() | atom()) :: String.t() | nil
  def site_name(language) do
    app_name = Brando.config(:app_name)

    if Brando.Tenant.mode() == :multi do
      present(identity_name(language)) || present(tenant_site_name()) || app_name
    else
      app_name
    end
  end

  defp identity_name(language) do
    case Cache.Identity.get(to_string(language)) do
      %{name: name} -> name
      _ -> nil
    end
  end

  defp tenant_site_name do
    case Brando.Tenant.current_site_key() do
      nil -> nil
      site_key -> with %{name: name} <- Brando.Tenant.Cache.get_site(site_key), do: name
    end
  end

  defp present(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)
  defp present(_value), do: nil

  @doc deprecated: """
       Use `get_link/2` with the page's language, or `@identity.links` from
       `Brando.Plug.Identity` in a template
       """
  @doc """
  The URL of the identity link called `name` in the default language
  (`Brando.Languages.default_language/0`). See `get_link/2`.
  """
  @spec get_link(String.t()) :: String.t()
  def get_link(name), do: get_link(Brando.Languages.default_language(), name)

  @doc """
  The URL of the link called `name`, matched without regard to case, in the
  current site's identity for `language`, or `""` when there is none. A URL
  with a script or unknown scheme gives `""` as well, as the link prints in a
  template.

      <a href={Brando.Sites.get_link(@language, "instagram")}>Instagram</a>
  """
  @spec get_link(String.t() | atom() | nil, String.t() | atom()) :: String.t()
  def get_link(language, name) do
    links = identity_list(language, :links)
    name = name |> to_string() |> String.downcase()

    case Enum.find(links, &link_named?(&1, name)) do
      nil -> ""
      link -> Brando.Villain.Parser.safe_url(Map.get(link, :url)) || ""
    end
  end

  @doc deprecated: "Use `get_language/2` with the page's language"
  @doc """
  The name of the entry with `id` in the default language's identity
  `languages`. See `get_language/2`.
  """
  @spec get_language(term()) :: String.t() | nil
  def get_language(id), do: get_language(Brando.Languages.default_language(), id)

  @doc """
  The `name` of the entry with `id` in the `languages` of the current site's
  identity for `language`, or `nil`. `languages` is a virtual field, which
  Brando does not fill, so this finds a name only in an identity the
  application gave one.
  """
  @spec get_language(String.t() | atom() | nil, term()) :: String.t() | nil
  def get_language(language, id) do
    languages = identity_list(language, :languages)

    case Enum.find(languages, &(is_map(&1) and Map.get(&1, :id) == id)) do
      nil -> nil
      lang -> Map.get(lang, :name)
    end
  end

  defp link_named?(%{name: link_name}, name) when is_binary(link_name), do: String.downcase(link_name) == name
  defp link_named?(_link, _name), do: false

  defp identity_list(nil, _key), do: []

  defp identity_list(language, key) do
    case language |> to_string() |> Cache.Identity.get() |> Map.get(key) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  @doc """
  Check all fields for references to IDENTITY, CONFIG and LINK
  Rerender if found.
  """
  @spec update_villains_referencing_identity({:ok, identity} | {:error, changeset}) ::
          {:ok, identity} | {:error, changeset}
  def update_villains_referencing_identity({:error, changeset}), do: {:error, changeset}

  def update_villains_referencing_identity({:ok, identity}) do
    # Match the data source itself instead of a particular template tag shape.
    # HEEx assigns, Liquid conditionals/aliases and bracket access all need to
    # invalidate stored block and entry renders just as Liquid output tags do.
    search_terms = RenderInvalidation.patterns([:identity, :configs, :links])

    # The entries render from the identity cache, so after its rebuild,
    # which waits for the transaction around the caller to commit
    Brando.Cache.after_rebuild(:identity, fn ->
      # Check for instances in blocks (refs/vars)
      ContentBlocks.render_entries_matching_regex(search_terms)

      # Check for instances in modules (this handles the `code` portion of the module's template)
      ContentBlocks.rerender_matching_modules(search_terms)
    end)

    {:ok, identity}
  end

  #
  # SEO

  query :list, SEO, do: fn query -> from(q in query) end

  filters SEO do
    fn
      {:language, language}, query ->
        from(q in query, where: q.language == ^language)
    end
  end

  query :single, SEO, do: fn q -> q end

  matches SEO do
    fn
      {:id, id}, query ->
        from t in query, where: t.id == ^id

      {:language, language}, query ->
        from(q in query, where: q.language == ^language)
    end
  end

  @doc """
  Create new seo
  """
  mutation :create, SEO do
    fn entry -> Cache.SEO.update({:ok, entry}) end
  end

  @doc """
  Update existing seo
  """
  mutation :update, SEO do
    fn entry ->
      Cache.SEO.update({:ok, entry})

      #! TODO: |> update_villains_referencing_seo()
    end
  end

  # The SEO screen makes a language's record by copying the first one
  mutation :duplicate, {SEO, change_fields: [:fallback_meta_title]} do
    fn entry -> Cache.SEO.update({:ok, entry}) end
  end

  @doc """
  Create default seo
  """
  def create_default_seo(language \\ nil) do
    language_cfg = language || Brando.Languages.default_language()
    language = (is_binary(language_cfg) && String.to_existing_atom(language_cfg)) || language_cfg
    Brando.Repo.insert!(%SEO{language: language})
  end

  #
  # Previews

  query :list, Preview, do: fn q -> q end
  query :single, Preview, do: fn q -> q end

  matches Preview do
    fn
      {:id, id}, query ->
        from t in query, where: t.id == ^id

      {:preview_key, preview_key}, query ->
        from t in query,
          where: t.preview_key == ^preview_key
    end
  end

  mutation :create, Preview
  mutation :update, Preview
  mutation :delete, Preview

  @doc """
  The unexpired preview a link's `key` opens, looked up by the key's hash
  (`Brando.Sites.Preview.hash_key/1`). An expired preview answers as an
  unknown key does, whether or not its purge has run.

  A proposal's preview (`proposal_id`) also answers as unknown once its
  proposal version is no longer under review: applied, superseded,
  cancelled or undone, or past the proposal's own expiry. That is read from
  the stored proposal in the same query, so the link dies on time whether
  or not anything cleaned up after it.
  """
  @spec get_shared_preview(String.t()) :: {:ok, Preview.t()} | {:error, {:preview, :not_found}}
  def get_shared_preview(key) when is_binary(key) do
    now = DateTime.utc_now()

    query =
      from p in Preview,
        left_join: r in Brando.Content.Proposals.Record,
        on: r.id == p.proposal_id,
        where: p.preview_key == ^Preview.hash_key(key) and p.expires_at > ^now,
        where: is_nil(p.proposal_id) or (r.status in ~w(pending approved) and r.expires_at > ^now),
        limit: 1

    case Brando.Repo.one(query) do
      nil -> {:error, {:preview, :not_found}}
      preview -> {:ok, preview}
    end
  end

  #
  # Global sets

  query :list, GlobalSet, do: fn query -> from(q in query, preload: [:vars]) end

  filters GlobalSet do
    fn
      {:language, language}, query ->
        from(q in query, where: q.language == ^language)

      {:key, key}, query ->
        from(q in query, where: ilike(q.key, ^"%#{key}%"))

      {:label, label}, query ->
        from(q in query, where: ilike(q.label, ^"%#{label}%"))
    end
  end

  query :single, GlobalSet, do: fn query -> from(q in query, preload: [:vars]) end

  matches GlobalSet do
    fn
      {:id, id}, query -> from(t in query, where: t.id == ^id)
      {:key, key}, query -> from(t in query, where: t.key == ^key)
    end
  end

  mutation :create, GlobalSet do
    fn entry ->
      {:ok, entry}
      |> Cache.Globals.update()
      |> update_villains_referencing_global()
    end
  end

  mutation :update, GlobalSet do
    fn entry ->
      {:ok, entry}
      |> Cache.Globals.update()
      |> update_villains_referencing_global()
    end
  end

  mutation :delete, GlobalSet do
    fn entry ->
      {:ok, entry}
      |> Cache.Globals.update()
      |> update_villains_referencing_global()
    end
  end

  @doc """
  Saves the values in `params` to the vars of `global_set`, as the Globals
  screen does. Keys, types, options, labels, palettes, the vars themselves,
  their order and the set's own fields stay as they are
  (`Brando.Content.VarGuard.global_values/2`). It takes the `update_values`
  permission on global sets, which `update` includes.

  The screen passes a GlobalValues draft. Check it against the locked rows
  and return any conflicts without writing. A caller supplying explicit
  values (such as a seed) sets those values directly.
  """
  @spec update_global_values(global_set, params | GlobalValues.t(), user) ::
          {:ok, global_set} | {:error, changeset | :forbidden | :not_found | {:conflict, GlobalValues.t()}}
  def update_global_values(%GlobalSet{} = set, params, user) do
    Boundary.run(user, :update_values, GlobalSet, fn user ->
      # Legacy authorization does not enclose this read in a transaction.
      # Lock the set first, then its values, through the nested mutation.
      Repo.transaction(fn -> save_global_values(set, params, user) end)
    end)
  end

  defp save_global_values(%GlobalSet{id: id, language: language}, params, user) do
    query = from(s in GlobalSet, where: s.id == ^id and s.language == ^language, lock: "FOR UPDATE")
    # A conflict returns the saved values to the screen. An explicit
    # values write only needs the mutation's scope for this locked lookup.
    action = if match?(%GlobalValues{}, params), do: :read, else: :update_values
    query = Boundary.with_query_action(action, GlobalSet, fn -> Boundary.query(query, GlobalSet) end)
    set = Repo.one(query) || Repo.rollback(:not_found)
    set = Repo.preload(set, vars: from(v in Var, lock: "FOR UPDATE"))
    changeset = global_values_changeset(set, checked_values(set, params), user)

    case update_global_set(changeset, user, action: :update_values) do
      {:ok, updated} -> updated
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp checked_values(set, %GlobalValues{} = draft) do
    case GlobalValues.refresh(draft, set) do
      %{conflicts: conflicts} = fresh when map_size(conflicts) == 0 -> GlobalValues.params(fresh)
      fresh -> Repo.rollback({:conflict, fresh})
    end
  end

  defp checked_values(_set, params), do: params

  # The vars are cast unnumbered: a values save does not order the set, and
  # numbering them by their place would change the sequence of vars stored
  # with none or a shared one (`brando_109`), which the set's Creator trait
  # counts as an edit. The set is stamped once their values are cast.
  defp global_values_changeset(global_set, params, user) do
    values = VarGuard.global_values(global_set, params)
    changeset = GlobalSet.changeset(global_set, Map.delete(values, "vars"), user)

    case values do
      %{"vars" => vars} ->
        %{changeset | params: Map.put(changeset.params, "vars", vars)}
        |> Ecto.Changeset.cast_assoc(:vars, with: &Var.changeset(&1, &2, user))
        |> Brando.Trait.Creator.stamp_if_edited(GlobalSet, user)

      _ ->
        changeset
    end
  end

  @doc """
  Get global by category and key
  """
  def get_global(cat_key, key, globals) when is_map(globals) do
    case get_in(globals, [cat_key, key]) do
      nil -> {:error, {:global, :not_found}}
      val -> {:ok, val}
    end
  end

  def get_global(language, cat_key, key) do
    case get_in(Cache.Globals.get(language), [cat_key, key]) do
      nil -> {:error, {:global, :not_found}}
      val -> {:ok, val}
    end
  end

  def global(language, cat_key, key) do
    get_in(Cache.Globals.get(language), [cat_key, key])
  end

  @doc """
  Render a global's value. Booleans come from `value_boolean`, rich text from
  its sanitized `value` (`Brando.RichText.render_html/1`), everything else
  from `value`.
  """
  def render_global(language, cat_key, key) do
    case global(language, cat_key, key) do
      %{type: :boolean, value_boolean: value} -> value || false
      %{type: type, value: value} when type in [:rich_text, :html] -> Brando.RichText.render_html(value)
      %{value: value} -> value
      _ -> nil
    end
  end

  def render_identity(language, key) do
    language
    |> Cache.Identity.get()
    |> get_in([Access.key(key)])
  end

  @doc """
  Get global by key path
  """
  def get_global_path(key_path, globals) when is_map(globals) do
    case String.split(key_path, ".") do
      [cat_key, key] -> get_global(cat_key, key, globals)
      _ -> {:error, {:global, :not_found}}
    end
  end

  def get_global_path(language, key_path) do
    case String.split(key_path, ".") do
      [cat_key, key] -> get_global(cat_key, key, Cache.Globals.get(language))
      _ -> {:error, {:global, :not_found}}
    end
  end

  def get_global_path(key_path) do
    case String.split(key_path, ".") do
      [language, cat_key, key] -> get_global(cat_key, key, Cache.Globals.get(language))
      _ -> {:error, {:global, :not_found}}
    end
  end

  @doc """
  Get global, return global or empty string
  """
  def get_global_path!(key_path) do
    case get_global_path(key_path) do
      {:ok, global} -> global
      _ -> ""
    end
  end

  def get_global_path!(key_path, globals) do
    case get_global_path(key_path, globals) do
      {:ok, global} -> global
      _ -> ""
    end
  end

  @doc """
  Rebuilds the globals cache, and re-renders what reads globals once it is
  rebuilt, when a link global goes to `identifier_id`: the cache holds the
  identifier, whose URL and title follow the entry.
  """
  @spec refresh_globals_for_identifier(pos_integer()) :: :ok
  def refresh_globals_for_identifier(identifier_id) do
    if globals_link_to?(identifier_id), do: refresh_globals()
    :ok
  end

  @doc """
  Whether a link global goes to `identifier_id`. Ask before deleting the
  identifier: the delete clears the link's `identifier_id`.
  """
  @spec globals_link_to?(pos_integer()) :: boolean()
  def globals_link_to?(identifier_id) do
    query =
      from v in Var,
        where: v.identifier_id == ^identifier_id and not is_nil(v.global_set_id),
        select: 1,
        limit: 1

    Brando.Repo.one(query) == 1
  end

  @doc """
  Rebuilds the globals cache and re-renders what reads globals once it is
  rebuilt, both after the transaction around the caller commits.
  """
  @spec refresh_globals() :: :ok
  def refresh_globals do
    {:ok, nil} |> Cache.Globals.update() |> update_villains_referencing_global()
    :ok
  end

  @doc """
  Check all fields for references to GLOBAL
  Rerender if found.
  """
  @spec update_villains_referencing_global({:ok, global_set} | {:error, changeset}) ::
          {:ok, global_set} | {:error, changeset}
  def update_villains_referencing_global({:error, changeset}), do: {:error, changeset}

  def update_villains_referencing_global({:ok, global_set}) do
    search_terms = RenderInvalidation.patterns([:globals])

    # The entries render from the globals cache, so after its rebuild,
    # which waits for the transaction around the caller to commit
    Brando.Cache.after_rebuild(:globals, fn ->
      # Check for instances in blocks (refs/vars)
      ContentBlocks.render_entries_matching_regex(search_terms)

      # Check for instances in modules (this handles the `code` portion of the module's template)
      ContentBlocks.rerender_matching_modules(search_terms)
    end)

    {:ok, global_set}
  end
end
