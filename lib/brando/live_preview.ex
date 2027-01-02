defmodule Brando.LivePreview do
  @moduledoc """

  Create a `MyAppWeb.LivePreview` module if it does not already exist

  ```
  use Brando.LivePreview

  preview_target Brando.Pages.Page do
    mutate_data fn entry -> %{entry | title: "custom"} end

    layout {MyAppWeb.Layouts, :app}
    template {MyAppWeb.PageHTML, "index.html"}
    template_section fn e -> e.key end
    rerender_on_change [[:palette]]

    assign :navigation, fn _ -> Brando.Navigation.get_menu("main", "en") |> elem(1) end
    assign :partials, fn _ -> Brando.Pages.get_fragments("partials") |> elem(1) end
  end
  ```
  Set `template_prop` to the assign name your template uses for the edited entry
  (`:entry` by default).

  Declare multiple targets for a schema with distinct `name` atoms. `label` and
  optional `description` identify each view in the editor's preview chooser.
  Unnamed targets use `:default`; existing single-target configurations are unchanged.
  See the [Live preview guide](live_preview.html) for a detail/listing example.

    - `schema_preloads` - List of atoms to preload on `entry`
    - `mutate_data` - function to mutate entry data `entry`
          mutate_data fn entry -> %{entry | title: "custom"} end
    - `layout` - The layout template we want to use for rendering, as `{module, template}`
      or a function of the entry returning one
    - `rerender_on_change` – List of key paths that will force a rerender of the entire
      page when changed, for instance `[[:palette]]` if we have code outside of the block
      fields we must rerender when the palette changes.
    - `reassign_on_change` – List of tuples of assign name and key paths that will force a
      reassign of the assign when changed, for instance `[{:navigation, [:menu]}]` if we have
      an assign that depends on the menu.
    - `template` - The template we want to use for rendering
    - `template_prop` - What we are refering to the entry as in our template
    - `template_section` - Run this with `put_section` on conn
    - `template_css_classes` - Run this with `put_css_classes` on conn
    - `site_assigns` - `true` merges the current site's `Brando.Site.Frontend` assigns:
      `layout_assigns/1`, and `page_assigns/2` when the entry is a page

  ## Assign

  Assign variables to be used in the live preview.

  Normally you would set the same assigns you do in your controller.

  ### Example

      assign :latest_articles, fn _entry, language ->
        # language is either the language found in the `entry` or the default site language
        MyApp.Articles.list_articles!(%{
          filter: %{featured: false, language: language},
          preload: [:category],
          order: "asc sequence",
          limit: 4
        })
      end

  """

  use Spark.Dsl,
    default_extensions: [extensions: [Brando.LivePreview.Dsl]],
    opts_to_document: []

  use Brando.Tracing.Decorator
  use Gettext, backend: Brando.Gettext

  require Logger
  alias Brando.Assets.SiteAssets
  alias Brando.Exception.LivePreviewError
  alias Brando.Tracing
  alias Brando.Utils
  alias Brando.Worker
  alias Plug.Conn

  defstruct layout: nil,
            template: nil,
            mutate_data: nil,
            rerender_on_change: [],
            reassign_on_change: [],
            schema_preloads: [],
            template_prop: nil,
            template_section: nil,
            template_css_classes: nil,
            site_assigns: false,
            assigns: []

  @decorate span("brando.preview.render", schema: :schema_module, language: [:entry, :language])
  def render(schema_module, entry, cache_key, render_opts \\ []) do
    Tracing.set_attributes(%{"brando.preview_target": Keyword.get(render_opts, :target)})
    Brando.Villain.RenderScope.run(fn -> do_render(schema_module, entry, cache_key, render_opts) end)
  end

  defp do_render(schema_module, entry, cache_key, render_opts) do
    opts = get_target_config(schema_module, Keyword.get(render_opts, :target, target_name(cache_key)))
    # An entry without a language (an unsaved one may lack it) renders in the
    # site's default, so assign functions never get `nil`.
    language = Map.get(entry, :language) || Brando.Languages.default_language()

    # Preload before processing assigns so that both the assign value_fns and the
    # template prop receive a fully preloaded entry. `mutate_data` is still applied
    # further down, after `process_assigns`, to preserve the existing semantics where
    # value_fns see un-mutated data.
    entry = entry |> maybe_preload(opts.schema_preloads) |> Brando.Impact.Overrides.project()

    # A snapshot renders once: its assigns are not kept for a next render
    assigns_key = if Keyword.get(render_opts, :cache_assigns, true), do: cache_key
    processed_assigns = process_assigns(opts.assigns, entry, language, assigns_key)

    {tpl_module, template} =
      if is_function(opts.template) do
        opts.template.(entry)
      else
        opts.template
      end

    {layout_module, layout_template} =
      if is_function(opts.layout) do
        opts.layout.(entry)
      else
        opts.layout
      end

    section =
      if is_function(opts.template_section) do
        opts.template_section.(entry)
      else
        opts.template_section
      end

    css_classes =
      if is_function(opts.template_css_classes) do
        opts.template_css_classes.(entry)
      else
        opts.template_css_classes
      end

    # `schema_preloads` is applied above, before `process_assigns`.
    entry = maybe_mutate(entry, opts.mutate_data)

    atom_prop =
      if opts.template_prop !== nil,
        do: opts.template_prop,
        else: :entry

    villain_fields = schema_module.__blocks_fields__()

    entry =
      Enum.reduce(villain_fields, entry, fn attr, updated_entry ->
        entry_blocks_relation = :"entry_#{attr.name}"
        rendered_field = :"rendered_#{attr.name}"

        parsed_villain =
          Brando.Villain.parse(Map.get(entry, entry_blocks_relation), entry,
            cache_modules: true,
            annotate_blocks: true
          )

        Map.put(updated_entry, rendered_field, parsed_villain)
      end)

    session_opts =
      Plug.Session.init(
        store: :cookie,
        key: "_live_preview_key",
        signing_salt: "0f0f0f0"
      )

    # build conn
    conn =
      Phoenix.ConnTest.build_conn(:get, "/#{language}/__LIVE_PREVIEW")
      |> Map.put(:secret_key_base, Brando.endpoint().config(:secret_key_base))
      |> Plug.Session.call(session_opts)
      |> Conn.assign(:language, to_string(language))
      |> Conn.put_private(:brando_live_preview, true)
      |> Conn.put_private(:brando_preview_context, preview_context())
      |> Brando.router().browser([])
      |> Brando.Plug.HTML.put_section(section)
      |> Brando.Plug.HTML.put_css_classes(css_classes)
      |> maybe_put_meta(render_opts, schema_module, entry)

    render_assigns =
      (Map.to_list(conn.assigns) ++
         [
           {:conn, conn},
           {:section, section},
           {:LIVE_PREVIEW, true},
           {:language, to_string(language)},
           {atom_prop, entry}
         ] ++ processed_assigns)
      |> Enum.into(%{})
      |> maybe_put_site_assigns(opts.site_assigns, entry, language)

    inner_content =
      render_inner_content(
        tpl_module,
        template,
        render_assigns
      )

    root_assigns =
      render_assigns
      |> Map.put(:inner_content, inner_content)
      |> Map.delete(:layout)

    render_layout(
      layout_module,
      layout_template,
      root_assigns
    )
  end

  defp preview_context do
    case Brando.Authorization.Scope.current(nil) do
      %{kind: :site, site_id: site_id, environment_id: environment_id} ->
        {Brando.Tenant.Registry.get_site(site_id), Brando.Tenant.Registry.get_environment(environment_id)}

      _ ->
        nil
    end
  end

  # As `Brando.Plug.SiteFrontend` and `Brando.Site.Frontend.put_page_assigns/2`
  # give them to a request for the page.
  defp maybe_put_site_assigns(assigns, false, _entry, _language), do: assigns

  defp maybe_put_site_assigns(assigns, true, entry, language) do
    case Brando.Site.Frontend.current() do
      frontend when frontend in [:legacy, nil] ->
        assigns

      frontend ->
        assigns = Map.merge(assigns, frontend.layout_assigns(to_string(language)))

        if is_struct(entry, Brando.Pages.Page),
          do: Map.merge(assigns, frontend.page_assigns(entry, assigns)),
          else: assigns
    end
  end

  defp maybe_preload(entry, []), do: entry
  defp maybe_preload(entry, preloads), do: Brando.Repo.preload(entry, preloads)

  defp maybe_mutate(entry, nil), do: entry
  defp maybe_mutate(entry, mutate_fn), do: mutate_fn.(entry)

  defp maybe_put_meta(conn, render_opts, schema_module, entry) do
    if Keyword.get(render_opts, :include_meta, false) do
      conn = Brando.Plug.HTML.put_meta(conn, schema_module, entry)

      case List.keyfind(conn.private[:brando_meta] || [], "title", 0) do
        {"title", title} -> Brando.Plug.HTML.put_title(conn, title)
        nil -> conn
      end
    else
      conn
    end
  end

  defp process_assigns(assigns, entry, language, cache_key) do
    Enum.map(assigns, &process_assign(&1, entry, language, cache_key))
  end

  defp process_assign(%{key: key, value_fn: value_fn}, entry, language, cache_key) do
    case :erlang.fun_info(value_fn)[:arity] do
      0 ->
        raise LivePreviewError,
          message: """
          assign for #{inspect(key)} was set with a 0 arity function.

          It needs to be a 1 or 2 arity function, e.g:

              assign :f, fn _entry, _language ->
                # ...

          """

      1 ->
        resolve_cached_var(cache_key, key, fn -> value_fn.(entry) end)

      2 ->
        resolve_cached_var(cache_key, key, fn -> value_fn.(entry, language) end)
    end
  end

  defp render_layout(layout_module, layout_tpl, root_assigns) do
    layout_tpl = (is_binary(layout_tpl) && layout_tpl) || to_string(layout_tpl)

    Phoenix.Template.render_to_string(
      layout_module,
      layout_tpl,
      "html",
      root_assigns
    )
  end

  defp render_inner_content(tpl_module, tpl, render_assigns) do
    tpl = (is_binary(tpl) && tpl) || to_string(tpl)
    tpl_with_type = String.replace(tpl, ".html", "")
    Phoenix.Template.render(tpl_module, tpl_with_type, "html", render_assigns)
  end

  defp build_cache_key(_seed), do: "PREVIEW-" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  # A render is made from the form's whole state, so the new cache holds every
  # block patch sent before it, and gets a generation of its own
  # (`page_state/1`). Identical HTML keeps the generation only when no patch
  # was sent since: the same HTML after patches (an edit undone) differs from
  # what an iframe holding those patches shows.
  def store_cache(key, html) do
    state = page_state(key)
    {:ok, cached} = get_cache(key)
    Cachex.put(:cache, "__live_preview__" <> key, html, expire: :timer.hours(1))

    state =
      if cached == html and state.patches == 0,
        do: state,
        else: %{generation: state.generation + 1, patches: 0}

    put_page_state(key, state)
  end

  def get_cache(key) when is_binary(key), do: Cachex.get(:cache, "__live_preview__" <> key)
  def get_cache(_), do: {:ok, nil}

  @doc """
  Clean up all Cachex entries for a live preview session.
  Runs asynchronously to avoid blocking the calling process.
  """
  def cleanup_cache(nil), do: :ok

  def cleanup_cache(cache_key) do
    Task.start(fn ->
      Cachex.del(:cache, "__live_preview__" <> cache_key)
      Brando.Authorization.Preview.cleanup(cache_key)
      Cachex.del(:cache, "#{cache_key}__TARGET__")
      forget_sent(cache_key)
      Cachex.del(:cache, page_state_key(cache_key))
      invalidate_assigns(cache_key)
    end)
  end

  @decorate span("brando.preview.initialize", schema: :schema)
  def initialize(schema, changeset, updated_entry_assocs \\ %{}, target \\ nil) do
    cache_key = build_cache_key(:erlang.system_time())
    schema_module = Module.concat([schema])
    entry_struct = prepare_entry_struct(changeset, updated_entry_assocs)

    try do
      case Brando.Authorization.Preview.register(cache_key, changeset) do
        :ok ->
          target_config = get_target_config(schema_module, target)
          wrapper_html = render(schema_module, entry_struct, cache_key, target: target_config.name)
          store_target(cache_key, target_config.name)
          store_cache(cache_key, wrapper_html)
          send_render(cache_key, "update", wrapper_html)
          {:ok, cache_key}

        _ ->
          {:error, "You no longer have permission to preview this entry."}
      end
    rescue
      # The alert gets a fixed message, the log the exception: its text can
      # carry entry content another editor wrote.
      err in [KeyError] ->
        cleanup_cache(cache_key)
        log_initialize_error(err, __STACKTRACE__)

        if match?(%Ecto.Association.NotLoaded{}, Map.get(err, :term)) do
          field = err.term |> Map.from_struct() |> Map.get(:__field__)

          {:error,
           "LivePreview is missing preload for #{inspect(field)}. Add `schema_preloads [#{inspect(field)}]` to your `preview_target`."}
        else
          {:error, initialize_failed()}
        end

      err ->
        cleanup_cache(cache_key)
        log_initialize_error(err, __STACKTRACE__)
        {:error, initialize_failed()}
    end
  end

  defp initialize_failed, do: gettext("Live Preview could not render this entry. The server log has the details.")

  defp log_initialize_error(err, stacktrace) do
    Logger.error("""

    Live Preview initialization failed:

    #{Exception.format(:error, err, stacktrace)}

    """)
  end

  def update_cache(cache_key, schema, changeset, updated_entry_assocs \\ %{}),
    do: render_update(schema, changeset, cache_key, updated_entry_assocs, nil)

  def update(_schema, _changeset, nil), do: nil

  def update(schema, changeset, cache_key, updated_entry_assocs \\ %{}),
    do: render_update(schema, changeset, cache_key, updated_entry_assocs, "update")

  def rerender(schema, changeset, cache_key, updated_entry_assocs \\ %{}),
    do: render_update(schema, changeset, cache_key, updated_entry_assocs, "rerender")

  @doc """
  Refresh the cached HTML for `cache_key` and tell the iframe to reload itself.

  Used when a change introduces new content whose frontend players must be
  JS-mounted (a newly selected video/gallery/image). A morphdom `rerender` can
  swap the DOM but can't run the host frontend's boot for new media, so it would
  leave a gray box. Reloading the iframe re-fetches the (now refreshed) cached
  HTML and lets the frontend mount the player — exactly like opening the preview.

  Critically this keeps the SAME `cache_key`: minting a new one would desync the
  key held by every block component and break subsequent morphdom updates.
  """
  def reload(_schema, _changeset, nil), do: nil

  def reload(schema, changeset, cache_key, updated_entry_assocs \\ %{}),
    do: render_update(schema, changeset, cache_key, updated_entry_assocs, "reload")

  @decorate span("brando.preview.update", schema: :schema, preview_event: :event)
  defp render_update(schema, changeset, cache_key, updated_entry_assocs, event) do
    with :ok <- Brando.Authorization.Preview.authorize_update(cache_key, changeset) do
      entry_struct = prepare_entry_struct(changeset, updated_entry_assocs)
      target = get_target_config(Module.concat([schema]), target_name(cache_key))
      wrapper_html = render(Module.concat([schema]), entry_struct, cache_key, target: target.name)
      store_target(cache_key, target.name)
      store_cache(cache_key, wrapper_html)
      send_render(cache_key, event, wrapper_html)
      cache_key
    end
  end

  # Sends a render the caller has just authorized (`authorize_update/2` or
  # `register/2`), which is the check `broadcast/3` would repeat.
  #
  # A render the iframe already shows is not sent: an entry field the template
  # does not display (meta, slug, publish date) renders the same page. What the
  # iframe shows is recorded per send: "update" replaces only `<main>`, so after
  # one only `<main>` is known. A block patch or a cache refresh nobody was sent
  # (`update_cache/4`) forgets it, and the next render goes out. A reload always
  # goes out: it is what mounts newly selected media.
  defp send_render(cache_key, nil, _html), do: forget_sent(cache_key)

  defp send_render(cache_key, event, html) do
    main = main_part(html)
    version = version(html)
    shown = shown(cache_key)

    unchanged? =
      case event do
        "update" -> shown.main == version(main)
        "rerender" -> shown.document == version
        "reload" -> false
      end

    unless unchanged? do
      Cachex.put(:cache, "#{cache_key}__SENT__", sent_after(event, main, version), expire: :timer.hours(1))
      payload = payload(event, html, main, page_state(cache_key).generation)
      Brando.endpoint().broadcast("live_preview:#{cache_key}", event, payload)
    end

    :ok
  end

  defp sent_after("update", main, _version), do: %{main: version(main), document: nil}
  defp sent_after(_event, main, version), do: %{main: version(main), document: version}

  defp shown(cache_key) do
    case Cachex.get(:cache, "#{cache_key}__SENT__") do
      {:ok, %{} = shown} -> shown
      _ -> %{main: nil, document: nil}
    end
  end

  defp forget_sent(cache_key), do: Cachex.del(:cache, "#{cache_key}__SENT__")

  @doc "Identifies rendered HTML, to tell whether a render changes what was sent."
  def version(html), do: :erlang.phash2(html, 4_294_967_296)

  # `v` is the generation of the cached document (`page_state/1`), which the
  # iframe sends again when it rejoins (`livepreview.js`).
  defp payload("reload", _html, _main, _generation), do: %{}
  defp payload("update", _html, main, generation), do: %{html: main, v: generation}
  defp payload(_event, html, _main, generation), do: %{html: html, v: generation}

  # The iframe morphs only `<main>` on "update" (`livepreview.js`), so the
  # head, navigation and footer were sent for nothing on every entry-field
  # keystroke. The cache keeps the whole document for reloads and rejoins.
  defp main_part(html) do
    # Greedy, so it runs from the first `<main` to the last `</main>`.
    case Regex.run(~r/<main[\s>].*<\/main>/s, html, return: :index) do
      [{start, len}] -> binary_part(html, start, len)
      nil -> html
    end
  end

  @doc "Switch the view without changing the preview session or its block subscriptions."
  # Not decorated directly: its implicit `rescue` would become a second span.
  @decorate span("brando.preview.switch_target", schema: :schema, preview_target: :target_name)
  def switch_target(schema, changeset, cache_key, target_name, updated_entry_assocs \\ %{}),
    do: do_switch_target(schema, changeset, cache_key, target_name, updated_entry_assocs)

  defp do_switch_target(schema, changeset, cache_key, target_name, updated_entry_assocs) do
    with :ok <- Brando.Authorization.Preview.authorize_update(cache_key, changeset) do
      schema_module = Module.concat([schema])
      target = get_target_config(schema_module, target_name)
      entry = prepare_entry_struct(changeset, updated_entry_assocs)
      invalidate_assigns(cache_key)
      html = render(schema_module, entry, cache_key, target: target.name)
      store_target(cache_key, target.name)
      store_cache(cache_key, html)
      send_render(cache_key, "reload", html)
      {:ok, cache_key}
    end
  rescue
    err ->
      Logger.error(Exception.format(:error, err, __STACKTRACE__))
      # Preserve the previous view if the new template fails. Its assigns must
      # also be recomputed after a partially rendered alternative.
      invalidate_assigns(cache_key)
      {:error, "Could not switch preview: #{Exception.message(err)}"}
  end

  @doc "The server-owned target selected for a preview session (nil for legacy sessions)."
  def target_name(cache_key) when is_binary(cache_key) do
    {:ok, name} = Cachex.get(:cache, "#{cache_key}__TARGET__")
    name
  end

  def target_name(_cache_key), do: nil

  defp store_target(cache_key, name),
    do: Cachex.put(:cache, "#{cache_key}__TARGET__", name, expire: :timer.hours(1))

  defp invalidate_assigns(cache_key) do
    {:ok, keys} = Cachex.keys(:cache)

    keys
    |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "#{cache_key}__VAR__")))
    |> Enum.each(&Cachex.del(:cache, &1))
  end

  @doc "Send a preview event to subscribers after checking the preview's authorization."
  def broadcast(cache_key, event, payload) do
    with :ok <- Brando.Authorization.Preview.authorize_broadcast(cache_key) do
      payload = if event == "update_block", do: count_patch(cache_key, payload), else: payload
      Brando.endpoint().broadcast("live_preview:#{cache_key}", event, payload)
    end
  end

  # The page now differs from every render sent (`send_render/3`), and from the
  # cache by one more patch. `p` is that count, which the iframe sends again
  # when it rejoins (`livepreview.js`).
  defp count_patch(cache_key, payload) do
    forget_sent(cache_key)
    state = page_state(cache_key)
    put_page_state(cache_key, %{state | patches: state.patches + 1})
    Map.put(payload, :p, state.patches + 1)
  end

  @doc """
  What an iframe that received everything shows: the cache's `generation`,
  new with each cached document that differs from the one before, and the
  block `patches` sent over it since. Patches are not in the cache, so a page
  that rejoins without them cannot get them from it; see
  `report_lost_patches/1`.

  Read it before `get_cache/1`: the cache is written first, so the HTML read
  after is at least as new, and a page given an older generation than its
  HTML only gets the cache again when it joins.
  """
  def page_state(cache_key) do
    case Cachex.get(:cache, page_state_key(cache_key)) do
      {:ok, %{} = state} -> state
      _ -> %{generation: 0, patches: 0}
    end
  end

  defp put_page_state(cache_key, state),
    do: Cachex.put(:cache, page_state_key(cache_key), state, expire: :timer.hours(1))

  defp page_state_key(cache_key), do: "#{cache_key}__PAGE__"

  @doc """
  Tells the form that owns the preview that a page is missing block patches,
  so it renders the whole page again. The form subscribes to
  `form_topic/1` while its preview is open.
  """
  def report_lost_patches(cache_key),
    do: Phoenix.PubSub.broadcast(Brando.pubsub(), form_topic(cache_key), {:live_preview_patches_lost, cache_key})

  def form_topic(cache_key), do: "live_preview_form:" <> cache_key

  @doc """
  Renders the entry against a pinned frontend asset set, stores the HTML, and
  returns the shareable URL.

  The asset set is the one the environment shared from uses (its own set,
  else its site's active set), resolved and locked before rendering (see
  `Brando.Assets.SiteAssets.with_preview_set/2`), so the stored markup, its
  inline critical CSS, and the digested files it links stay available for the
  preview's whole lifetime even if a deploy or activation replaces the
  current assets. A capture failure fails sharing instead of storing a preview
  tied to ephemeral release files.

  `changeset` may instead be a function that builds the changeset and calls
  the function it is given with it, returning that function's result: for
  an entry that exists only in a transaction the builder rolls back (a
  translation a proposal creates, `Brando.Content.Proposals.with_translation/5`).
  The entry is authorized and rendered in the builder, and the preview
  stored once it has returned.
  """
  @decorate span("brando.preview.share", schema: :schema_module, preview_target: :target)
  def share(schema_module, changeset, user, updated_entry_assocs \\ %{}, target \\ nil) do
    expiry_days = Brando.config(:preview_expiry_days) || 2
    expires_at = DateTime.add(DateTime.utc_now(), expiry_days, :day)
    authorize = &Brando.Authorization.Preview.authorize_share/2

    with :ok <- authorize_given(changeset, user, authorize, schema_module, [:create, :export]),
         {:ok, url} <-
           store_pinned(schema_module, changeset, user, updated_entry_assocs, target, expires_at, %{}, authorize) do
      {:ok, url, expiry_days}
    end
  end

  @proposal_snapshot_ttl_minutes 15

  @doc """
  A short-lived public link to a proposal's page, for a connected AI tool:
  stored and served as `share/5`'s snapshots are, pinned to the same asset
  set, and kept with `proposal_id`, the proposal version it shows, so it
  opens only while that version is under review
  (`Brando.Sites.get_shared_preview/1`). It lives 15 minutes.

  It takes the permission to edit the entry as `changeset` leaves it (to
  create it, for a new entry), as a private live preview does, but not the
  export permission `share/5` takes: the link lives minutes and dies with
  the proposal. `changeset` may be a builder, as `share/5` takes it.
  Returns `{:ok, url, expires_at}`.
  """
  @spec share_proposal(
          module(),
          Ecto.Changeset.t() | function(),
          Brando.Users.User.t(),
          Ecto.UUID.t(),
          atom() | String.t() | nil
        ) ::
          {:ok, String.t(), DateTime.t()} | {:error, term()}
  @decorate span("brando.preview.share_proposal", schema: :schema_module, preview_target: :target)
  def share_proposal(schema_module, changeset, user, proposal_id, target \\ nil) when is_binary(proposal_id) do
    # Stored to the second
    expires_at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(@proposal_snapshot_ttl_minutes, :minute)

    authorize = &Brando.Authorization.Preview.authorize_snapshot/2

    with :ok <- authorize_given(changeset, user, authorize, schema_module, [:create]),
         {:ok, shared_from} <- proposal_shared_from(),
         attrs = Map.put(shared_from, :proposal_id, proposal_id),
         {:ok, url} <- store_pinned(schema_module, changeset, user, %{}, target, expires_at, attrs, authorize) do
      {:ok, url, expires_at}
    end
  end

  # In multi-site mode a proposal's snapshot opens only under the site and
  # environment it was shared from, so it is not stored without both
  defp proposal_shared_from do
    case {Brando.Tenant.mode(), shared_from()} do
      {:multi, %{site_id: site_id, environment_id: environment_id}} when is_nil(site_id) or is_nil(environment_id) ->
        {:error, :missing_site_context}

      {_mode, shared_from} ->
        {:ok, shared_from}
    end
  end

  # A changeset is authorized before the asset set is pinned; a builder's
  # (`share/5`) as it builds it, after what holds for any new entry of the
  # type (`actions` on it) is checked before the set is pinned.
  defp authorize_given(%Ecto.Changeset{} = changeset, user, authorize, _schema, _actions),
    do: authorize.(user, changeset)

  defp authorize_given(build, user, _authorize, schema_module, actions) when is_function(build, 1),
    do: Brando.Authorization.Preview.authorize_type(user, Module.concat([schema_module]), actions)

  defp with_changeset(%Ecto.Changeset{} = changeset, _user, _authorize, fun), do: fun.(changeset)

  defp with_changeset(build, user, authorize, fun),
    do: build.(fn changeset -> with :ok <- authorize.(user, changeset), do: fun.(changeset) end)

  defp store_pinned(schema_module, changeset, user, updated_entry_assocs, target, expires_at, attrs, authorize) do
    render = &{:ok, render_snapshot(schema_module, &1, updated_entry_assocs, target)}

    with {:ok, scope} <- preview_asset_scope(),
         {:ok, result} <-
           SiteAssets.with_preview_set(scope, SiteAssets.current_environment(), fn asset_set ->
             changeset
             |> with_changeset(user, authorize, render)
             |> store_preview(user, asset_set, expires_at, attrs)
           end) do
      result
    end
  end

  defp preview_asset_scope do
    case SiteAssets.current_scope() do
      {:ok, scope} -> {:ok, scope}
      :error -> {:error, :missing_site_context}
    end
  end

  defp render_snapshot(schema_module, changeset, updated_entry_assocs, target) do
    cache_key = build_cache_key(:erlang.system_time())
    entry_struct = prepare_entry_struct(changeset, updated_entry_assocs)

    schema_module
    |> render(entry_struct, cache_key, include_meta: true, target: target, cache_assigns: false)
    |> Utils.term_to_binary()
  end

  defp store_preview({:error, _} = error, _user, _asset_set, _expires_at, _attrs), do: error

  defp store_preview({:ok, html}, user, asset_set, expires_at, attrs) do
    key = Utils.random_string(12)

    preview = %{
      html: html,
      preview_key: Brando.Sites.Preview.hash_key(key),
      expires_at: expires_at,
      creator_id: user.id,
      asset_set_id: asset_set.id
    }

    preview = preview |> Map.merge(shared_from()) |> Map.merge(attrs)

    with {:ok, preview} <- Brando.Sites.create_preview(preview, :system) do
      SiteAssets.invalidate_pinned(asset_set)

      %{id: preview.id}
      |> Brando.Tenant.Job.attach()
      |> Worker.PreviewPurger.new(scheduled_at: expires_at, tags: [:preview_purger])
      |> Oban.insert()

      {:ok, Brando.Sites.Preview.__absolute_url__(%{preview | preview_key: key})}
    end
  end

  # The site and environment the preview is shared from, which its link opens
  # under (`Brando.Plug.Tenant`, `BrandoWeb.PreviewController`). Empty without
  # tenancy.
  defp shared_from do
    site_key = Brando.Tenant.current_site_key()

    with %Brando.Sites.Site{id: site_id} <- site_key && Brando.Tenant.Cache.get_site(site_key),
         %Brando.Environments.Environment{id: environment_id} <-
           Brando.Tenant.Cache.get_env(site_key, Brando.Tenant.current_environment_key()) do
      %{site_id: site_id, environment_id: environment_id}
    else
      _no_tenant -> %{site_id: nil, environment_id: nil}
    end
  end

  defp resolve_cached_var(nil, key, value_fn), do: {key, value_fn.()}

  defp resolve_cached_var(cache_key, key, value_fn) do
    case get_var(cache_key, key) do
      :not_set -> {key, set_var(cache_key, key, value_fn.())}
      value -> {key, value}
    end
  end

  def get_var(cache_key, key) do
    case Cachex.get(:cache, "#{cache_key}__VAR__#{key}") do
      {:ok, nil} -> :not_set
      {:ok, val} -> val
    end
  end

  def set_var(cache_key, key, value) do
    Cachex.put(:cache, "#{cache_key}__VAR__#{key}", value, expire: :timer.seconds(120))
    value
  end

  def invalidate_var(cache_key, key) do
    Cachex.del(:cache, "#{cache_key}__VAR__#{key}")
  end

  @doc "All declared preview targets in declaration order."
  def all_targets, do: Spark.Dsl.Extension.get_entities(Brando.live_preview(), [:live_preview])

  @doc "All configured views for a schema, in declaration order."
  def get_targets(schema_module), do: Enum.filter(all_targets(), &(&1.schema == schema_module))

  @doc "Resolve a declared target safely from its atom or browser string name."
  def get_target_config(schema_module, name \\ nil) do
    targets = get_targets(schema_module)

    target =
      if is_nil(name) do
        Enum.find(targets, &(&1.name == :default)) || List.first(targets)
      else
        Enum.find(targets, &(to_string(&1.name) == to_string(name)))
      end

    target ||
      raise LivePreviewError,
        message: "No preview target #{inspect(name)} found for #{inspect(schema_module)}"
  end

  def has_live_preview_target(schema_module), do: get_targets(schema_module) != []

  defp prepare_entry_struct(changeset, updated_entry_assocs) do
    changeset
    |> Brando.Utils.apply_changes_recursively()
    |> Map.merge(updated_entry_assocs)
    |> Brando.Villain.StoredMedia.read()
  end
end
