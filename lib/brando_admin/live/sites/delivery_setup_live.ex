defmodule BrandoAdmin.Sites.DeliverySetupLive do
  @moduledoc false

  use BrandoAdmin, :live_view
  use BrandoAdmin.Toast
  use Gettext, backend: Brando.Gettext

  # Changing where a site deploys to (its target and options, its SSH key
  # and accepted host keys) or what a deploy may delete there asks for the
  # password, a code or a passkey when the session has not confirmed lately
  on_mount(
    {BrandoAdmin.Reauth,
     events:
       ~w(save_target save_options make_deploy_key rotate_deploy_key accept_host_keys confirm_target_review delete_unknown_files remove_keep_path)}
  )

  alias Brando.Sites.DeployConfig
  alias Brando.Sites.Site
  alias Brando.SSG.Builds
  alias Brando.SSG.DeliverySetup
  alias Brando.SSG.DeployFiles
  alias Brando.SSG.SSH
  alias Brando.SSG.TargetPaths
  alias Brando.SSG.TargetReview
  alias Brando.Tenant.Registry

  @publishing "/admin/config/publishing"

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    site = socket.assigns[:current_site]

    cond do
      is_nil(site) or site.delivery_mode != :static ->
        {:ok, redirect(socket, to: "/admin")}

      not Builds.can_configure?(socket.assigns.current_user, site) ->
        {:ok, redirect(socket, to: @publishing)}

      connected?(socket) ->
        Phoenix.PubSub.subscribe(Brando.pubsub(), Builds.topic(site))

        {:ok,
         socket
         |> attach_hook(:may_configure, :handle_event, &may_configure/3)
         |> assign(:socket_connected, true)
         |> assign(:site, site)
         |> assign(:opened, if(params["step"] == "review", do: MapSet.new([:review]), else: MapSet.new()))
         |> assign(:test, nil)
         |> assign(:test_ref, nil)
         |> assign(:test_step, nil)
         |> assign(:listing, false)
         |> assign(:review_error, nil)
         |> assign(:ticked, MapSet.new())
         |> assign(:sandbox, sandbox_owner(socket))
         |> refresh()
         |> assign_strategy()}

      true ->
        {:ok, assign(socket, :socket_connected, false)}
    end
  end

  @impl Phoenix.LiveView
  def render(%{socket_connected: false} = assigns) do
    ~H"""
    """
  end

  def render(assigns) do
    assigns =
      assign(
        assigns,
        :ctx,
        Map.take(
          assigns,
          ~w(site strategy public_key key_problem accepted connection test test_step target ticked review_error listing)a
        )
      )

    ~H"""
    <div class="delivery-setup">
      <header class="delivery-heading">
        <div>
          <span class="delivery-eyebrow">{gettext("Configuration")}</span>
          <h1>{gettext("Delivery setup")}</h1>
          <p>
            {gettext("How %{site}'s builds reach the host. This is set up once; building and deploying happen on Publishing.",
              site: @site.name
            )}
          </p>
        </div>
        <.link class="btn" navigate="/admin/config/publishing">{gettext("Open Publishing")}</.link>
      </header>

      <section :if={@status.strategy == :rsync} id="delivery-steps">
        <div class="delivery-section-head">
          <h2>
            {gettext("Rsync deploy")}
            <span class={["badge", if(@status.done == 5, do: "badge--success", else: "badge--attention")]}>
              {gettext("%{done} of %{total} steps done", done: @status.done, total: 5)}
            </span>
          </h2>
          <p>{gettext("Each step needs the one before it. Deploys start working when all five are done.")}</p>
        </div>

        <ol class="delivery-list delivery-steps">
          <.step
            :for={{{step, state}, index} <- Enum.with_index(@status.steps, 1)}
            step={step}
            number={index}
            state={state}
            open={state == :current or MapSet.member?(@opened, step)}
            ctx={@ctx}
          />
        </ol>
      </section>

      <section :if={@status.strategy != :rsync} id="delivery-target">
        <div class="delivery-section-head">
          <h2>{strategy_label(@site)}</h2>
          <p :if={@status.next == :unavailable}>{gettext("Deploys refuse this delivery on this installation.")}</p>
        </div>
        <div class="delivery-list delivery-plain">
          <.target_form strategy={@strategy} site={@site} cancel={false} />
        </div>
      </section>

      <.options site={@site} strategy={@site.deploy_config && @site.deploy_config.strategy} />
    </div>
    """
  end

  attr :step, :atom, required: true
  attr :number, :integer, required: true
  attr :state, :atom, required: true
  attr :open, :boolean, required: true
  attr :ctx, :map, required: true, doc: "what the screen shows of the site, for every step"

  # One numbered step; what it shows is the step's own (`step_body/1`)
  defp step(assigns) do
    ~H"""
    <li class={["delivery-step", "is-#{@state}", !@open && "is-folded"]} id={"setup-step-#{@step}"} data-state={@state}>
      <span class="delivery-step-number" aria-hidden="true">
        {if @state != :done, do: String.pad_leading(to_string(@number), 2, "0")}
      </span>
      <div class="delivery-step-body">
        <.step_body step={@step} state={@state} open={@open} ctx={@ctx} />
      </div>
    </li>
    """
  end

  attr :title, :string, required: true
  attr :state, :atom, required: true
  slot :action

  defp step_head(assigns) do
    ~H"""
    <div class="delivery-step-head">
      <h3>
        {@title}
        <span class="visually-hidden">{step_state_label(@state)}</span>
      </h3>
      <div :if={@action != []}>{render_slot(@action)}</div>
    </div>
    """
  end

  defp step_body(assigns), do: body(assign(assigns, assigns.ctx))

  defp body(%{step: :target} = assigns) do
    ~H"""
    <.step_head title={gettext("Target")} state={@state}>
      <:action :if={!@open}>
        <button type="button" class="btn btn--sm btn--quiet" phx-click="open_step" phx-value-step="target">
          {gettext("Change")}
        </button>
      </:action>
    </.step_head>
    <p :if={!@open}>
      {coded(
        gettext("Rsync to %{target}, port %{port}.", target: mark(:target), port: @site.deploy_config.port || 22),
        %{"target" => @site.deploy_config.target}
      )}
    </p>
    <.target_form :if={@open} strategy={@strategy} site={@site} cancel={@state == :done} />
    """
  end

  defp body(%{step: :key} = assigns) do
    ~H"""
    <.step_head title={gettext("SSH key")} state={@state}>
      <:action :if={@public_key || @key_problem == :unreadable_key}>
        <button
          type="button"
          class={["btn btn--sm", if(@public_key, do: "btn--quiet", else: "btn--primary")]}
          phx-click="rotate_deploy_key"
          data-confirm={
            gettext(
              "Replace the site's key with a new one? Deploys use the new key at once: add it to the host before the next deploy. The old key stays authorized on the host until you remove it from authorized_keys there."
            )
          }
          data-confirm-ok={gettext("Rotate key")}
        >
          {gettext("Rotate key")}
        </button>
      </:action>
    </.step_head>
    <div :if={@key_problem} class="delivery-notice delivery-notice--error" role="alert">
      <p>{key_problem_message(@key_problem)}</p>
    </div>
    <p :if={@state == :waiting && is_nil(@key_problem)}>
      {gettext("The site's own key, which deploys sign in with. Needs a saved target.")}
    </p>
    <div :if={@public_key} id="delivery-public-key" class="delivery-inline" phx-hook="Brando.CopyText">
      <input
        type="text"
        class="delivery-input is-mono"
        readonly
        value={@public_key}
        spellcheck="false"
        autocomplete="off"
        aria-label={gettext("Public key")}
        data-copy-source
      />
      <button type="button" class="btn" data-copy-button data-copied={gettext("Copied")}>{gettext("Copy")}</button>
    </div>
    <p :if={@public_key} class="delivery-hint">
      {coded(
        gettext(
          "Add the key to %{file} for %{user} on the host. On cPanel, import it under SSH Access → Manage SSH Keys, and Authorize it there.",
          file: mark(:file),
          user: mark(:user)
        ),
        %{"file" => "authorized_keys", "user" => target_user(@site)}
      )}
    </p>
    <div :if={@state == :current && is_nil(@public_key) && is_nil(@key_problem)} class="delivery-actions">
      <button type="button" class="btn btn--primary" phx-click="make_deploy_key">{gettext("Make key")}</button>
    </div>
    """
  end

  defp body(%{step: :host_key} = assigns) do
    assigns =
      assign(assigns,
        scanned:
          case assigns.test do
            {:ok, %{host_key_state: state} = test} when state != :accepted -> test
            _none -> nil
          end,
        failed:
          case assigns.test do
            {:error, reason} when assigns.test_step == :host_key -> reason
            _none -> nil
          end
      )

    ~H"""
    <.step_head title={gettext("Host key")} state={@state}>
      <:action :if={@state == :done && @accepted != []}>
        <button
          type="button"
          class="btn btn--sm btn--quiet"
          phx-click={if @open, do: "close_step", else: "open_step"}
          phx-value-step="host_key"
          aria-expanded={to_string(@open)}
        >
          {if @open, do: gettext("Hide keys"), else: gettext("Show keys")}
        </button>
      </:action>
    </.step_head>

    <%= cond do %>
      <% @state == :done -> %>
        <p>{accepted_summary(@accepted, @site)}</p>
        <.host_keys :if={@open} keys={@accepted} />
      <% @state == :waiting -> %>
        <p>{gettext("Fetches the host's keys for you to compare and accept. Needs the site's key.")}</p>
      <% @scanned -> %>
        <p :if={@scanned.host_key_state == :new}>
          {gettext(
            "%{host} answered with these keys. Compare the fingerprints with the host's own before you accept them: deploys then connect only to a host that has these keys.",
            host: host_label(@site)
          )}
        </p>
        <div :if={@scanned.host_key_state == :changed} class="delivery-notice" role="alert">
          <p>
            {gettext(
              "The host's keys are not the ones accepted for %{host}. Accept them only if you know why the host changed, such as a rebuilt server.",
              host: host_label(@site)
            )}
          </p>
        </div>
        <.host_keys keys={@scanned.host_keys} />
        <div :if={@scanned.host_key_state == :changed} class="delivery-sub">
          <h4>{gettext("Accepted keys")}</h4>
          <.host_keys keys={@scanned.accepted_keys} />
        </div>
        <div class="delivery-actions">
          <button
            type="button"
            class="btn btn--primary"
            phx-click="accept_host_keys"
            data-confirm={gettext("Accept these host keys for %{host}?", host: host_label(@site))}
            data-confirm-ok={gettext("Accept host key")}
          >
            {gettext("Accept host key")}
          </button>
          <.test_button step="host_key" test={@test} label={gettext("Scan again")} primary={false} />
        </div>
      <% true -> %>
        <div :if={@failed} class="delivery-notice delivery-notice--error" role="alert" data-testid="connection-result">
          <p>{connection_error(@failed, @site)}</p>
        </div>
        <div :if={!@failed && @connection == :host_keys_changed} class="delivery-notice" role="alert">
          <p>
            {gettext(
              "The last test found other keys than the ones accepted for %{host}. Scan the host to compare them.",
              host: host_label(@site)
            )}
          </p>
        </div>
        <p :if={!@failed && @connection != :host_keys_changed}>
          {gettext("Fetches the keys %{host} answers with, for you to compare and accept.", host: host_label(@site))}
        </p>
        <div class="delivery-actions">
          <.test_button
            step="host_key"
            test={@test}
            label={if @failed, do: gettext("Scan again"), else: gettext("Scan host key")}
            primary
          />
        </div>
    <% end %>
    """
  end

  defp body(%{step: :connection} = assigns) do
    assigns =
      assign(assigns,
        failure:
          case assigns.test do
            {:ok, %{dry_run: {:error, reason}}} -> reason
            {:error, reason} when assigns.test_step == :connection -> reason
            _none -> nil
          end
      )

    ~H"""
    <.step_head title={gettext("Connection")} state={@state}>
      <:action :if={@state == :done}>
        <.test_button step="connection" test={@test} label={gettext("Test again")} primary={false} small />
      </:action>
    </.step_head>

    <%= cond do %>
      <% @state == :done -> %>
        <p :if={match?({:connected, _at}, @connection)} data-testid="dry-run-ok">
          {coded(gettext("Connected %{time}: ssh, the site's key and rsync on the host work.", time: mark(:time)), %{
            "time" => format_datetime(elem(@connection, 1))
          })}
        </p>
        <p :if={!match?({:connected, _at}, @connection)} data-testid="dry-run-ok">
          {gettext("Connected: ssh, the site's key and rsync on the host work.")}
        </p>
        <div :if={@failure} class="delivery-notice delivery-notice--error" role="alert" data-testid="dry-run-failed">
          <p>{connection_error(@failure, @site)}</p>
        </div>
      <% @state == :waiting -> %>
        <p>
          {gettext("Signs in with the site's key and runs rsync without changing anything. Needs an accepted host key.")}
        </p>
      <% true -> %>
        <p :if={!@failure}>{gettext("Signs in with the site's key and runs rsync without changing anything.")}</p>
        <div :if={@failure} class="delivery-notice delivery-notice--error" role="alert" data-testid="dry-run-failed">
          <p>{connection_error(@failure, @site)}</p>
        </div>
        <div class="delivery-actions">
          <.test_button
            step="connection"
            test={@test}
            label={if @failure, do: gettext("Test again"), else: gettext("Test connection")}
            primary
          />
        </div>
    <% end %>
    """
  end

  defp body(%{step: :review} = assigns) do
    assigns =
      assign(assigns,
        entries:
          if(assigns.target && assigns.target.found,
            do: TargetPaths.top_level(assigns.target.found.paths, assigns.target.keep),
            else: []
          )
      )

    ~H"""
    <.step_head title={gettext("Files on the target")} state={@state}>
      <:action :if={@state == :done && @target}>
        <button
          type="button"
          class="btn btn--sm btn--quiet"
          phx-click={if @open, do: "close_step", else: "open_step"}
          phx-value-step="review"
          aria-expanded={to_string(@open)}
        >
          {if @open, do: gettext("Hide files and keep list"), else: gettext("Show files and keep list")}
        </button>
      </:action>
    </.step_head>

    <%= cond do %>
      <% @state == :waiting -> %>
        <p>
          {gettext(
            "Lists what the target holds, so the first deploy deletes only what you allow. Needs a working connection."
          )}
        </p>
      <% @state == :done -> %>
        <p data-testid="target-reviewed">{reviewed_summary(@target)}</p>
        <div :if={@review_error} class="delivery-notice delivery-notice--error" role="alert" data-testid="review-error">
          <p>{review_error(@review_error, @site)}</p>
        </div>
        <.unknown_files
          :if={@open && @target && @target.found && @entries != []}
          target={@target}
          entries={@entries}
          ticked={@ticked}
          can_deploy?={BrandoAdmin.Authorization.allowed?(:deploy, :publishing)}
        />
        <.keep_list :if={@open && @target} keep={@target.keep} />
      <% @target && @target.found -> %>
        <.review_files target={@target} entries={@entries} ticked={@ticked} review_error={@review_error} site={@site} />
      <% true -> %>
        <p :if={!@review_error}>
          {gettext("Lists what the target holds, so the first deploy deletes only what you allow.")}
        </p>
        <div :if={@review_error} class="delivery-notice delivery-notice--error" role="alert" data-testid="review-error">
          <p>{review_error(@review_error, @site)}</p>
        </div>
        <div class="delivery-actions">
          <button type="button" class="btn btn--primary" phx-click="list_target" disabled={@listing}>
            {cond do
              @listing -> gettext("Listing…")
              @review_error -> gettext("List the target again")
              true -> gettext("List the target")
            end}
          </button>
        </div>
    <% end %>
    """
  end

  attr :step, :string, required: true
  attr :test, :any, required: true
  attr :label, :string, required: true
  attr :primary, :boolean, default: false
  attr :small, :boolean, default: false

  # Steps 3 and 4 run the one connection test: it scans, and with accepted
  # keys goes on to the dry run
  defp test_button(assigns) do
    ~H"""
    <button
      type="button"
      class={["btn", @primary && "btn--primary", @small && "btn--sm btn--quiet"]}
      phx-click="test_connection"
      phx-value-step={@step}
      disabled={@test == :running}
    >
      {if @test == :running, do: gettext("Testing…"), else: @label}
    </button>
    """
  end

  attr :keys, :list, required: true

  defp host_keys(assigns) do
    ~H"""
    <dl class="delivery-keys">
      <div :for={key <- @keys}>
        <dt>{key.type}</dt>
        <dd>{key.fingerprint}</dd>
      </div>
    </dl>
    """
  end

  attr :strategy, :string, required: true
  attr :site, Site, required: true
  attr :cancel, :boolean, required: true

  # Strategy, target and port, saved apart from the options
  defp target_form(assigns) do
    assigns = assign(assigns, :field, target_field(assigns.strategy, assigns.site))

    ~H"""
    <form id="delivery-target-form" class="delivery-target" phx-change="change_target" phx-submit="save_target">
      <p>{gettext("Where the site's builds go.")}</p>
      <div class={["delivery-fields", @strategy == "rsync" && "delivery-fields--rsync"]}>
        <div class="delivery-field">
          <label for="delivery-strategy">{gettext("Delivery")}</label>
          <select id="delivery-strategy" class="admin-select" name="target[strategy]">
            <option value="">{gettext("Build and preview only")}</option>
            <option :if={local_delivery_offered?(@site)} value="local" selected={@strategy == "local"}>
              {gettext("Served by this installation")}
            </option>
            <option value="rsync" selected={@strategy == "rsync"}>Rsync</option>
            <option value="s3" selected={@strategy == "s3"}>Amazon S3</option>
            <option :if={@strategy == "cloudflare_pages"} value="cloudflare_pages" selected>Cloudflare Pages</option>
          </select>
        </div>
        <div :if={@strategy in ["rsync", "s3"]} class="delivery-field">
          <label for="delivery-target-input">{gettext("Target")}</label>
          <%= case @field do %>
            <% {:fixed, entry} -> %>
              <input
                id="delivery-target-input"
                class="delivery-input is-mono"
                name="target[target]"
                value={entry}
                readonly
              />
            <% {:choice, entries, saved} -> %>
              <select id="delivery-target-input" class="admin-select" name="target[target]">
                <option :if={saved} value={saved} selected>
                  {gettext("%{target} (no longer allowed)", target: saved)}
                </option>
                <option :for={entry <- entries} value={entry} selected={entry == deploy_value(@site, :target)}>
                  {entry}
                </option>
              </select>
            <% {:free, _entries} -> %>
              <input
                id="delivery-target-input"
                class="delivery-input"
                name="target[target]"
                value={deploy_value(@site, :target)}
                placeholder={target_placeholder(@strategy)}
                spellcheck="false"
                autocomplete="off"
              />
          <% end %>
          <small>{target_hint(@field)}</small>
        </div>
        <div :if={@strategy == "rsync"} class="delivery-field delivery-field--port">
          <label for="delivery-port">{gettext("SSH port")}</label>
          <input
            id="delivery-port"
            class="delivery-input"
            type="number"
            min="1"
            max="65535"
            name="target[port]"
            value={deploy_value(@site, :port) || 22}
          />
        </div>
      </div>
      <div :if={saved_not_allowed?(@strategy, @site)} class="delivery-notice" role="alert">
        <p>{gettext("The saved target is not one this site may deploy to.")}</p>
      </div>
      <div :if={@strategy == "local"} class="delivery-notice delivery-notice--quiet">
        <p>{local_delivery_note(@site)}</p>
      </div>
      <div :if={@strategy == "local" && !DeployConfig.local_delivery_allowed?()} class="delivery-notice" role="alert">
        <p>{gettext("This installation no longer serves builds itself: deploys refuse this delivery.")}</p>
      </div>
      <div :if={@strategy == "cloudflare_pages"} class="delivery-notice" role="alert">
        <p>{gettext("Brando does not deploy to Cloudflare Pages: deploys refuse this delivery.")}</p>
      </div>
      <div class="delivery-actions">
        <button type="submit" class="btn btn--primary">{gettext("Save target")}</button>
        <button :if={@cancel} type="button" class="btn" phx-click="close_step" phx-value-step="target">
          {gettext("Cancel")}
        </button>
      </div>
    </form>
    """
  end

  attr :site, Site, required: true
  attr :strategy, :atom, default: nil

  # Saved apart from the target: a save writes these fields alone
  defp options(assigns) do
    ~H"""
    <section id="delivery-options">
      <div class="delivery-section-head">
        <h2>{gettext("Options")}</h2>
      </div>
      <form id="delivery-options-form" class="delivery-list delivery-options" phx-submit="save_options">
        <div :if={@strategy == :rsync} class="delivery-option">
          <div>
            <h3><label for="delivery-htaccess">{gettext("The host is Apache or LiteSpeed")}</label></h3>
            <p>
              {gettext(
                "Each deploy writes the redirects, the 404 page and caching into Brando's block in the target's .htaccess, and leaves _redirects.json out. The host's own lines stay. Open the site after the first deploy: a host that forbids these directives answers 500."
              )}
            </p>
          </div>
          <div>
            <input type="hidden" name="options[htaccess]" value="false" />
            <input
              id="delivery-htaccess"
              type="checkbox"
              name="options[htaccess]"
              value="true"
              checked={deploy_value(@site, :htaccess)}
            />
          </div>
        </div>
        <div class="delivery-option">
          <div>
            <h3><label for="delivery-public-url">{gettext("Public URL")}</label></h3>
            <p>
              {gettext(
                "The address the live site is linked by. Empty means the live environment's domain. A change applies to builds made from then on."
              )}
            </p>
          </div>
          <div>
            <input
              id="delivery-public-url"
              class="delivery-input"
              name="options[cdn_url]"
              value={deploy_value(@site, :cdn_url)}
              placeholder="https://www.example.com"
            />
          </div>
        </div>
        <div :if={Builds.deploy_target?(@site)} class="delivery-option">
          <div>
            <h3><label for="delivery-auto-deploy">{gettext("Deploy new builds automatically")}</label></h3>
            <p>{gettext("The default for Build now and scheduled builds. It can be changed for each build.")}</p>
          </div>
          <div>
            <input type="hidden" name="options[auto_deploy]" value="false" />
            <input
              id="delivery-auto-deploy"
              type="checkbox"
              name="options[auto_deploy]"
              value="true"
              checked={deploy_value(@site, :auto_deploy)}
            />
          </div>
        </div>
        <div class="delivery-option">
          <div>
            <h3><label for="delivery-retention">{gettext("Builds to keep")}</label></h3>
            <p>
              {gettext(
                "After each build, this many of the newest builds keep their files, and the deployed build always does. An older build stays in the list, but its files are removed: it can no longer be previewed, deployed or rolled back to."
              )}
            </p>
          </div>
          <div>
            <input
              id="delivery-retention"
              class="delivery-input delivery-input--number"
              type="number"
              min="1"
              max="100"
              name="options[retention_count]"
              value={deploy_value(@site, :retention_count) || 10}
            />
          </div>
        </div>
        <div class="delivery-option">
          <div>
            <h3><label for="delivery-webhook">{gettext("Completion webhook")}</label></h3>
            <p>
              {gettext(
                "Optional. After a deploy or rollback succeeds, Brando posts the build's version to this address as JSON. A change applies to builds made from then on."
              )}
            </p>
          </div>
          <div>
            <input
              id="delivery-webhook"
              class="delivery-input"
              name="options[webhook_url]"
              value={deploy_value(@site, :webhook_url)}
              placeholder="https://hooks.example.com/static-published"
            />
          </div>
        </div>
        <div class="delivery-option delivery-option--foot">
          <button type="submit" class="btn btn--primary">{pgettext("delivery setup", "Save options")}</button>
        </div>
      </form>
    </section>
    """
  end

  attr :target, :map, required: true
  attr :entries, :list, required: true
  attr :ticked, :any, required: true
  attr :review_error, :any, required: true
  attr :site, Site, required: true

  # The listing before the first deploy, to confirm (`Brando.SSG.TargetReview`)
  defp review_files(assigns) do
    assigns = assign(assigns, :deleted, for(entry <- assigns.entries, !kept?(entry, assigns.ticked), do: entry.name))

    ~H"""
    <p>
      {gettext(
        "The target holds these entries. Tick what to keep: the first deploy deletes the rest. After that, a deploy deletes only files Brando uploaded."
      )}
    </p>
    <div :if={@review_error} class="delivery-notice delivery-notice--error" role="alert" data-testid="review-error">
      <p>{review_error(@review_error, @site)}</p>
    </div>
    <form id="target-files" phx-change="tick_target_files" data-kind="review">
      <div :if={@entries == []} class="delivery-list delivery-empty">{gettext("The target is empty.")}</div>
      <.entries :if={@entries != []} entries={@entries} ticked={@ticked} />
    </form>
    <details :if={@target.found[:htaccess]} class="delivery-htaccess">
      <summary>.htaccess</summary>
      <.htaccess value={@target.found.htaccess} />
    </details>
    <.keep_list keep={@target.keep} />
    <div class="delivery-actions">
      <button
        type="button"
        class="btn btn--primary"
        phx-click="confirm_target_review"
        phx-value-digest={@target.found.digest}
        data-confirm={gettext("Confirm? The first deploy deletes every entry you did not tick.")}
        data-confirm-ok={gettext("Confirm review")}
      >
        {gettext("Confirm review")}
      </button>
      <span class="delivery-hint">{deletes_hint(@deleted)}</span>
    </div>
    """
  end

  attr :target, :map, required: true
  attr :entries, :list, required: true
  attr :ticked, :any, required: true
  attr :can_deploy?, :boolean, required: true

  # What a deploy found on a reviewed target that Brando did not put there
  defp unknown_files(assigns) do
    ~H"""
    <div class="delivery-sub" id="delivery-unknown">
      <h4>{gettext("The target holds files Brando did not put there")}</h4>
      <p>
        {gettext("Deploys leave them. Keep the ticked ones, or delete the rest with a new deploy of the deployed build.")}
      </p>
      <form id="target-files" phx-change="tick_target_files" data-kind="unknown">
        <.entries entries={@entries} ticked={@ticked} />
      </form>
      <div class="delivery-actions">
        <button type="button" class="btn" phx-click="keep_unknown_files">{gettext("Keep ticked")}</button>
        <button
          type="button"
          class="btn btn--danger"
          disabled={!@can_deploy?}
          phx-click="delete_unknown_files"
          phx-value-digest={@target.found.digest}
          data-confirm={gettext("Delete the entries you did not tick? A deploy of the deployed build deletes them.")}
          data-confirm-ok={gettext("Delete")}
        >
          {gettext("Delete the rest")}
        </button>
      </div>
    </div>
    """
  end

  attr :entries, :list, required: true
  attr :ticked, :any, required: true

  defp entries(assigns) do
    ~H"""
    <ul class="delivery-list delivery-files">
      <li :for={entry <- @entries}>
        <input
          type="checkbox"
          id={"keep-#{TargetPaths.digest(entry.name)}"}
          name="keep[]"
          value={entry.name}
          checked={kept?(entry, @ticked)}
          disabled={entry.kept}
        />
        <label for={"keep-#{TargetPaths.digest(entry.name)}"}><code>{TargetReview.display(entry.name)}</code></label>
        <small>{ngettext("%{count} file", "%{count} files", entry.files)}</small>
        <span :if={entry.kept} class="badge">{gettext("On the keep list")}</span>
        <small :if={!entry.kept && !TargetPaths.keep_entry?(entry.name)} class="delivery-entry-note">
          {gettext("cannot go on the keep list: tick it to leave it on the target")}
        </small>
      </li>
    </ul>
    """
  end

  attr :keep, :list, required: true

  defp keep_list(assigns) do
    ~H"""
    <div class="delivery-sub" id="delivery-keep">
      <h4>{gettext("Keep list")}</h4>
      <p>{gettext("Paths a deploy never deletes, relative to the target. A directory ends in /.")}</p>
      <ul :if={@keep != []} class="delivery-list delivery-files">
        <li :for={path <- @keep}>
          <code>{path}</code>
          <button type="button" class="btn btn--sm btn--quiet" phx-click="remove_keep_path" phx-value-path={path}>
            {gettext("Remove")}
          </button>
        </li>
      </ul>
      <form id="add-keep-path" class="delivery-inline delivery-keep-add" phx-submit="add_keep_path">
        <input
          class="delivery-input"
          name="keep_path"
          placeholder="uploads/"
          autocomplete="off"
          spellcheck="false"
          aria-label={gettext("Path to keep")}
        />
        <button type="submit" class="btn">{gettext("Add path")}</button>
      </form>
    </div>
    """
  end

  attr :value, :any

  defp htaccess(%{value: {:ok, text}} = assigns) do
    assigns = assign(assigns, :text, if(String.valid?(text), do: text, else: inspect(text)))

    ~H"""
    <pre>{@text}</pre>
    """
  end

  defp htaccess(%{value: :too_large} = assigns) do
    ~H"""
    <p>{gettext("It is larger than 256 KB and is not shown.")}</p>
    """
  end

  defp htaccess(assigns) do
    ~H"""
    <p>{gettext("It could not be fetched.")}</p>
    """
  end

  # A translated sentence with values in code: each binding was given as
  # `mark/1`, and its value goes in its place
  defp coded(text, values) do
    parts =
      text
      |> String.split("\u0001")
      |> Enum.with_index()
      |> Enum.map(fn
        {name, index} when rem(index, 2) == 1 -> ["<code>", escape(values[name]), "</code>"]
        {part, _index} -> escape(part)
      end)

    {:safe, parts}
  end

  defp escape(value), do: value |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  defp mark(name), do: "\u0001#{name}\u0001"

  defp accepted_summary([key], site),
    do:
      coded(gettext("Accepted for %{host}: %{key}.", host: host_label(site), key: mark(:key)), %{"key" => key_label(key)})

  defp accepted_summary([key | more], site) do
    coded(
      ngettext(
        "Accepted for %{host}: %{key} and %{count} more.",
        "Accepted for %{host}: %{key} and %{count} more.",
        length(more),
        host: host_label(site),
        key: mark(:key)
      ),
      %{"key" => key_label(key)}
    )
  end

  @impl Phoenix.LiveView
  def handle_event("open_step", %{"step" => step}, socket),
    do: {:noreply, update(socket, :opened, &MapSet.put(&1, step_name(step)))}

  def handle_event("close_step", %{"step" => step}, socket),
    do: {:noreply, socket |> update(:opened, &MapSet.delete(&1, step_name(step))) |> assign_strategy()}

  # The target field shows for the strategy chosen, before it is saved
  def handle_event("change_target", %{"target" => params}, socket),
    do: {:noreply, assign(socket, :strategy, params["strategy"] || "")}

  def handle_event("save_target", %{"target" => params}, socket) do
    strategy = deploy_strategy(params["strategy"])
    user = socket.assigns.current_user

    attrs =
      case strategy do
        :rsync -> %{strategy: :rsync, target: blank_to_nil(params["target"]), port: parse_integer(params["port"], 22)}
        :s3 -> %{strategy: :s3, target: blank_to_nil(params["target"])}
        # Offered only as the saved one, which the save leaves as it is
        :cloudflare_pages -> %{}
        strategy -> %{strategy: strategy}
      end

    case Builds.update_deploy_config(socket.assigns.site, attrs, user) do
      {:ok, site} ->
        # The key is made with the first rsync settings; where it may not be
        # kept, or one is there that cannot be read, the step says why
        with true <- site.deploy_config.strategy == :rsync,
             {:error, reason} when reason not in [:served, :unsafe_path, :unreadable_key] <- SSH.ensure_key(site, user),
             do: toast_error(socket, key_error(reason))

        send(self(), {:toast, gettext("Target saved")})

        {:noreply,
         socket |> update(:opened, &MapSet.delete(&1, :target)) |> forget_test() |> refresh() |> assign_strategy()}

      {:error, %Ecto.Changeset{} = changeset} ->
        toast_error(socket, BrandoAdmin.Utils.format_changeset_errors(changeset))

      {:error, reason} ->
        socket = refresh(socket)
        toast_error(socket, connection_error(reason, socket.assigns.site))
    end
  end

  def handle_event("save_options", %{"options" => params}, socket) do
    attrs =
      params
      |> Map.take(~w(htaccess cdn_url auto_deploy retention_count webhook_url))
      |> Map.new(fn
        {key, value} when key in ~w(htaccess auto_deploy) -> {String.to_existing_atom(key), value == "true"}
        {"retention_count", value} -> {:retention_count, parse_integer(value, 10)}
        {key, value} -> {String.to_existing_atom(key), blank_to_nil(value)}
      end)

    case Builds.update_deploy_config(socket.assigns.site, attrs, socket.assigns.current_user) do
      {:ok, _site} ->
        send(self(), {:toast, gettext("Options saved")})
        {:noreply, refresh(socket)}

      {:error, %Ecto.Changeset{} = changeset} ->
        toast_error(socket, BrandoAdmin.Utils.format_changeset_errors(changeset))

      {:error, reason} ->
        socket = refresh(socket)
        toast_error(socket, connection_error(reason, socket.assigns.site))
    end
  end

  # Keeps a key made since the screen showed none
  def handle_event("make_deploy_key", _params, socket) do
    case SSH.ensure_key(socket.assigns.site, socket.assigns.current_user) do
      {:ok, _public_key} -> {:noreply, socket |> forget_test() |> refresh()}
      {:error, reason} -> toast_error(socket, key_error(reason))
    end
  end

  def handle_event("rotate_deploy_key", _params, socket) do
    case SSH.rotate_key(socket.assigns.site, socket.assigns.current_user) do
      {:ok, _public_key} ->
        send(self(), {:toast, gettext("The site has a new SSH key")})
        {:noreply, socket |> forget_test() |> refresh()}

      {:error, reason} ->
        toast_error(socket, key_error(reason))
    end
  end

  # Runs beside the screen: the host may take its time to answer
  def handle_event("test_connection", _params, %{assigns: %{test: :running}} = socket), do: {:noreply, socket}

  def handle_event("test_connection", params, socket) do
    site = socket.assigns.site
    user = socket.assigns.current_user
    sandbox = socket.assigns.sandbox
    ref = make_ref()

    # Once it connects, an unreviewed target is listed for its review
    {:noreply,
     socket
     |> assign(test: :running, test_ref: ref, test_step: step_name(params["step"]), review_error: nil)
     |> start_async(:connection_test, fn ->
       if sandbox, do: Phoenix.Ecto.SQL.Sandbox.allow(sandbox, Ecto.Adapters.SQL.Sandbox)

       result =
         case SSH.test_connection(site, user) do
           {:ok, %{dry_run: :ok}} = result -> {result, TargetReview.review(site, user)}
           result -> {result, nil}
         end

       {ref, result}
     end)}
  end

  # What is accepted is what the test showed, not a second fetch
  def handle_event("accept_host_keys", _params, %{assigns: %{test: {:ok, test}}} = socket) do
    case SSH.accept_host_keys(socket.assigns.site, socket.assigns.current_user, test) do
      :ok ->
        send(self(), {:toast, gettext("Host key accepted")})
        handle_event("test_connection", %{"step" => "connection"}, refresh(socket))

      {:error, reason} ->
        toast_error(socket, connection_error(reason, socket.assigns.site))
    end
  end

  def handle_event("accept_host_keys", _params, socket), do: toast_error(socket, gettext("Scan the host first."))

  def handle_event("list_target", _params, %{assigns: %{listing: true}} = socket), do: {:noreply, socket}

  # Again after a listing that failed once the connection worked
  def handle_event("list_target", _params, socket) do
    site = socket.assigns.site
    user = socket.assigns.current_user
    sandbox = socket.assigns.sandbox

    {:noreply,
     socket
     |> assign(listing: true, review_error: nil)
     |> start_async(:listing, fn ->
       if sandbox, do: Phoenix.Ecto.SQL.Sandbox.allow(sandbox, Ecto.Adapters.SQL.Sandbox)
       TargetReview.review(site, user)
     end)}
  end

  # The ticks are the server's: Confirm, Keep and Delete act on them
  def handle_event("tick_target_files", params, socket),
    do: {:noreply, assign(socket, :ticked, MapSet.new(List.wrap(params["keep"])))}

  def handle_event("confirm_target_review", %{"digest" => digest}, socket) do
    socket.assigns.site
    |> TargetReview.confirm(socket.assigns.current_user, :review, digest, MapSet.to_list(socket.assigns.ticked))
    |> target_changed(socket, gettext("The target is reviewed. Deploys delete only what Brando uploads from now on."))
  end

  def handle_event("keep_unknown_files", _params, socket) do
    socket.assigns.site
    |> TargetReview.keep(socket.assigns.current_user, MapSet.to_list(socket.assigns.ticked))
    |> target_changed(socket, gettext("The ticked entries are on the keep list"))
  end

  def handle_event("delete_unknown_files", %{"digest" => digest}, socket) do
    socket.assigns.site
    |> TargetReview.delete_unknown(socket.assigns.current_user, digest, MapSet.to_list(socket.assigns.ticked))
    |> target_changed(
      socket,
      gettext("A deploy of the deployed build is queued: it deletes the entries you did not tick")
    )
  end

  def handle_event("add_keep_path", %{"keep_path" => path}, socket) do
    socket.assigns.site
    |> TargetReview.add_keep_path(socket.assigns.current_user, String.trim(path))
    |> target_changed(socket, gettext("Path added to the keep list"))
  end

  def handle_event("remove_keep_path", %{"path" => path}, socket) do
    socket.assigns.site
    |> TargetReview.remove_keep_path(socket.assigns.current_user, path)
    |> target_changed(socket, gettext("Path removed from the keep list"))
  end

  @impl Phoenix.LiveView
  def handle_info({:ssg_build_updated, _build}, socket), do: {:noreply, refresh(socket)}

  # Every event first asks whether the user may still configure the site's
  # publishing: without groups, the event classes stop only the role `user`.
  # What each event writes asks again where it writes.
  defp may_configure(_event, _params, socket) do
    if Builds.can_configure?(socket.assigns.current_user, socket.assigns.site),
      do: {:cont, socket},
      else: {:halt, push_navigate(socket, to: @publishing)}
  end

  # A grant changed while the screen is open (`BrandoAdmin.Authorization`)
  def refresh_authorization(%{assigns: %{socket_connected: true}} = socket) do
    if Builds.can_configure?(socket.assigns.current_user, socket.assigns.site),
      do: refresh(socket),
      else: push_navigate(socket, to: @publishing)
  end

  def refresh_authorization(socket), do: socket

  # A result for a test this screen no longer waits on is dropped; one for
  # settings changed while it ran comes back as `:settings_changed`
  @impl Phoenix.LiveView
  def handle_async(:connection_test, {:ok, {ref, {result, review}}}, %{assigns: %{test_ref: ref}} = socket) do
    review_error =
      case review do
        {:error, reason} -> reason
        _listed -> nil
      end

    {:noreply, socket |> assign(test: result, review_error: review_error) |> refresh()}
  end

  def handle_async(:connection_test, {:ok, _dropped}, socket), do: {:noreply, socket}

  def handle_async(:connection_test, {:exit, _reason}, %{assigns: %{test: :running}} = socket),
    do: {:noreply, assign(socket, :test, {:error, :test_failed})}

  def handle_async(:connection_test, {:exit, _reason}, socket), do: {:noreply, socket}

  def handle_async(:listing, {:ok, {:error, reason}}, socket),
    do: {:noreply, socket |> assign(listing: false, review_error: reason) |> refresh()}

  def handle_async(:listing, {:ok, _listed}, socket), do: {:noreply, socket |> assign(:listing, false) |> refresh()}

  def handle_async(:listing, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, listing: false, review_error: :test_failed)}

  # The screen shows what is stored now, whichever way it went
  defp target_changed(result, socket, done) do
    case result do
      {:error, reason} ->
        socket = refresh(socket)
        toast_error(socket, review_error(reason, socket.assigns.site))

      _done ->
        send(self(), {:toast, done})
        {:noreply, socket |> assign(ticked: MapSet.new(), review_error: nil) |> refresh()}
    end
  end

  # A site deleted, or switched to dynamic delivery, while the screen is open
  # goes where the mount sends it
  defp refresh(socket) do
    case Registry.get_site(socket.assigns.site.id) do
      %Site{delivery_mode: :static} = site ->
        socket
        |> assign(:site, site)
        |> assign(:status, DeliverySetup.status(site))
        |> assign(:connection, SSH.connection(site))
        |> forget_other_scan(site)
        |> assign_key(site)
        |> assign_accepted(site)
        |> assign_target(site)

      _gone ->
        redirect(socket, to: "/admin")
    end
  end

  defp assign_accepted(socket, %{deploy_config: %{strategy: :rsync, target: target, port: port}} = site)
       when is_binary(target) do
    accepted = if DeployConfig.rsync_host(target), do: SSH.accepted_keys(site, target, port || 22), else: []
    assign(socket, :accepted, accepted)
  end

  defp assign_accepted(socket, _site), do: assign(socket, :accepted, [])

  defp assign_target(socket, site) do
    target =
      case TargetReview.status(site, socket.assigns.current_user) do
        {:ok, %{} = target} -> target
        _none -> nil
      end

    # Ticks are for the list they were made on; files a deploy found on the
    # target are shown without asking
    if digest(target) == digest(socket.assigns[:target]) do
      assign(socket, target: target)
    else
      socket
      |> assign(target: target, ticked: default_ticked(target))
      |> update(:opened, &if(match?(%{reviewed: true, found: %{}}, target), do: MapSet.put(&1, :review), else: &1))
    end
  end

  defp digest(%{found: %{digest: digest}}), do: digest
  defp digest(_target), do: nil

  # The host's .htaccess is kept unless the admin says otherwise
  defp default_ticked(%{reviewed: false, found: %{paths: paths}}),
    do: if(".htaccess" in paths, do: MapSet.new([".htaccess"]), else: MapSet.new())

  defp default_ticked(_target), do: MapSet.new()

  # The private key stays in its file
  defp assign_key(socket, %{deploy_config: %{strategy: :rsync}} = site) do
    {public_key, problem} =
      case DeployFiles.check_location(site) do
        :ok -> site |> SSH.public_key() |> key_or_problem()
        {:error, problem} -> {nil, problem}
      end

    assign(socket, public_key: public_key, key_problem: problem)
  end

  defp assign_key(socket, _site), do: assign(socket, public_key: nil, key_problem: nil)

  defp key_or_problem({:ok, public_key}), do: {public_key, nil}
  defp key_or_problem({:error, :no_key}), do: {nil, nil}
  defp key_or_problem({:error, :unreadable_key}), do: {nil, :unreadable_key}

  defp forget_test(socket), do: assign(socket, test: nil, test_ref: nil, test_step: nil)

  # A scan shown is of the target and port it scanned
  defp forget_other_scan(%{assigns: %{test: {:ok, %{target: target, port: port}}}} = socket, site) do
    if match?(%{strategy: :rsync, target: ^target}, site.deploy_config) and (site.deploy_config.port || 22) == port,
      do: socket,
      else: forget_test(socket)
  end

  defp forget_other_scan(socket, _site), do: socket

  defp assign_strategy(socket) do
    strategy = deploy_value(socket.assigns.site, :strategy)
    assign(socket, :strategy, if(strategy, do: Atom.to_string(strategy), else: ""))
  end

  defp step_name("target"), do: :target
  defp step_name("host_key"), do: :host_key
  defp step_name("connection"), do: :connection
  defp step_name("review"), do: :review
  defp step_name(_other), do: nil

  # The field for the strategy chosen (`Brando.Sites.DeployConfig.target_choice/2`):
  # one allowed target filled in, a choice of several, or free text. A saved
  # target no longer allowed is never replaced without a choice.
  defp target_field(strategy, site) when strategy in ["rsync", "s3"] do
    strategy = String.to_existing_atom(strategy)
    saved = if deploy_value(site, :strategy) == strategy, do: deploy_value(site, :target)

    case DeployConfig.target_choice(strategy, site) do
      {:exact, [entry]} when saved in [nil, entry] -> {:fixed, entry}
      {:exact, [_ | _] = entries} -> {:choice, entries, if(saved not in entries, do: saved)}
      {:exact, []} -> {:free, []}
      {:within, entries} -> {:free, entries}
      :any -> {:free, []}
    end
  end

  defp target_field(_strategy, _site), do: nil

  defp saved_not_allowed?(strategy, site) when strategy in ["rsync", "s3"] do
    strategy = String.to_existing_atom(strategy)
    saved = deploy_value(site, :target)

    deploy_value(site, :strategy) == strategy and is_binary(saved) and
      not DeployConfig.allowed_target?(strategy, saved, site)
  end

  defp saved_not_allowed?(_strategy, _site), do: false

  defp target_hint({:fixed, _entry}), do: gettext("The one target this site may deploy to.")

  defp target_hint({:choice, _entries, _saved}),
    do: gettext("The targets this site may deploy to. A superuser changes the list under Sites.")

  defp target_hint({:free, []}) do
    if Brando.Tenant.mode() == :multi,
      do: gettext("A superuser sets the targets this site may deploy to under Sites."),
      else: nil
  end

  defp target_hint({:free, entries}),
    do: gettext("Allowed: %{entries}. An entry ending in / allows what lies under it.", entries: Enum.join(entries, ", "))

  defp target_placeholder("s3"), do: "s3://bucket/prefix"
  defp target_placeholder(_rsync), do: "deploy@example.com:/srv/www"

  defp step_state_label(:done), do: gettext("(done)")
  defp step_state_label(:current), do: gettext("(next)")
  defp step_state_label(:waiting), do: gettext("(waiting)")

  defp kept?(entry, ticked), do: entry.kept or MapSet.member?(ticked, entry.name)

  defp deletes_hint([]), do: gettext("The first deploy deletes nothing on the target.")

  defp deletes_hint(names),
    do: gettext("The first deploy deletes %{names}.", names: names |> Enum.map(&TargetReview.display/1) |> join())

  defp reviewed_summary(%{confirmed: [_ | _] = confirmed, keep: keep}) do
    deletes =
      ngettext(
        "Reviewed. The next deploy deletes %{count} entry you confirmed.",
        "Reviewed. The next deploy deletes %{count} entries you confirmed.",
        confirmed |> Enum.map(&TargetPaths.top/1) |> Enum.uniq() |> length()
      )

    Enum.join([deletes, kept_summary(keep)], " ")
  end

  defp reviewed_summary(%{keep: keep}),
    do: Enum.join([gettext("Reviewed. Deploys delete only files Brando uploaded."), kept_summary(keep)], " ")

  defp reviewed_summary(nil), do: gettext("Reviewed.")

  defp kept_summary([]), do: gettext("Nothing is on the keep list.")
  defp kept_summary(keep), do: gettext("Kept: %{paths}.", paths: join(keep))

  defp join([one]), do: one

  defp join(items) do
    {items, [last]} = Enum.split(items, -1)
    gettext("%{items} and %{last}", items: Enum.join(items, ", "), last: last)
  end

  defp target_user(%{deploy_config: %{target: target}}) when is_binary(target) do
    case String.split(target, "@", parts: 2) do
      [user, _rest] -> user
      _none -> gettext("the target's user")
    end
  end

  defp host_label(%{deploy_config: %{target: target, port: port}}) do
    gettext("%{host}, port %{port}", host: DeployConfig.rsync_host(target), port: port || 22)
  end

  defp key_label(key), do: "#{key.type} #{key.fingerprint}"

  defp key_problem_message(:served),
    do:
      gettext(
        "Brando keeps no SSH key for this site: its deploy directory is inside a directory the installation serves (media or static files). Set :sites_path in the config outside them."
      )

  defp key_problem_message(:unsafe_path),
    do:
      gettext(
        "Brando keeps no SSH key for this site: the path of its deploy directory has characters ssh reads specially. Set :sites_path in the config to a path of letters, digits and . _ + @ - /."
      )

  defp key_problem_message(:unreadable_key),
    do: gettext("The site's SSH key could not be read. Rotate it to make a new one.")

  # What ssh, rsync or the host said is escaped and cut (`Brando.SSG.SSH.remote_output/1`)
  defp connection_error(:forbidden, _site), do: gettext("You may not change this site's deployment settings.")
  defp connection_error(:not_static, _site), do: gettext("The site no longer has static delivery.")
  defp connection_error(:site_not_found, _site), do: gettext("The site no longer exists.")
  defp connection_error(:not_rsync, _site), do: gettext("Save an rsync target first.")
  defp connection_error(:no_key, _site), do: gettext("The site has no SSH key yet.")
  defp connection_error(:unreadable_key, _site), do: key_problem_message(:unreadable_key)
  defp connection_error(:deploy_files_served, _site), do: key_problem_message(:served)
  defp connection_error(:deploy_files_unsafe_path, _site), do: key_problem_message(:unsafe_path)
  defp connection_error({:error, reason}, site), do: connection_error(reason, site)
  defp connection_error(:invalid_deploy_target, _site), do: gettext("The target is not one this site may deploy to.")

  defp connection_error(:settings_changed, _site), do: gettext("The settings changed while the test ran. Test again.")

  defp connection_error(:deploy_target_lookup_failed, _site),
    do: gettext("The target's host could not be looked up. Try again in a moment.")

  defp connection_error(:target_changed, _site),
    do: gettext("The deployment settings changed after the test. Test the connection again.")

  defp connection_error(:host_keys_changed, _site),
    do: gettext("Other host keys were accepted after the test. Test the connection again.")

  defp connection_error(:deploy_running, _site), do: gettext("A deploy is running. Try again when it has finished.")

  defp connection_error(:host_key_not_accepted, _site),
    do: gettext("No host key is accepted for the target's host and port.")

  defp connection_error(:host_key_rejected, _site),
    do: gettext("The host's key is not the one accepted for it. Scan the host to compare the fingerprints.")

  defp connection_error({:program_missing, program}, _site),
    do: gettext("%{program} is not installed on this server.", program: program)

  defp connection_error(:host_did_not_answer, _site),
    do:
      gettext(
        "The host did not answer in time, or refused the scan. Try again. If it keeps failing, the host may need to allow this server's address."
      )

  defp connection_error({:no_host_keys, output}, _site),
    do: gettext("The host answered with no SSH host keys: %{output}", output: output)

  defp connection_error({:connection_not_recorded, _reason}, _site),
    do: gettext("The test's outcome could not be written to the site's deploy files.")

  defp connection_error({:rsync_failed, status, output}, site) do
    if String.contains?(output, "Permission denied (publickey"),
      do:
        gettext(
          "The host refused the site's key (Permission denied, publickey). Check that the key from step 2 is in authorized_keys for %{user}. On cPanel the key must also be Authorized under SSH Access → Manage SSH Keys.",
          user: target_user(site)
        ),
      else: gettext("rsync exited with status %{status}: %{output}", status: status, output: SSH.remote_output(output))
  end

  defp connection_error(_reason, _site), do: gettext("Could not test the connection.")

  # Making or rotating the key
  defp key_error(reason) when reason in [:served, :unsafe_path], do: key_problem_message(reason)
  defp key_error(reason) when reason in [:forbidden, :not_static], do: connection_error(reason, nil)
  defp key_error(_reason), do: gettext("The site's SSH key could not be written.")

  defp review_error(reason, site) when reason in [:forbidden, :not_rsync, :not_static, :deploy_running],
    do: connection_error(reason, site)

  defp review_error(:stale_listing, _site),
    do: gettext("What the target holds changed since this page showed it. Look at the current list before you confirm.")

  defp review_error(:target_changed, _site),
    do: gettext("The target, port or accepted host keys changed. Test the connection again.")

  defp review_error({:listing_cut_short, count, limit}, _site),
    do:
      gettext("The target holds %{count} paths, more than the %{limit} Brando lists, so it cannot be reviewed here.",
        count: count,
        limit: limit
      )

  defp review_error(:invalid_keep_path, _site),
    do: gettext("A path to keep is relative, of letters, digits and . _ ~ + @ , - and spaces, with no . or .. segment.")

  defp review_error({:invalid_keep_paths, changeset}, _site), do: BrandoAdmin.Utils.format_changeset_errors(changeset)

  defp review_error({:target_state_unreadable, _reason}, _site),
    do: gettext("The target's state could not be read. Test the connection to review the target again.")

  defp review_error(reason, site),
    do: gettext("Could not list the target: %{reason}", reason: connection_error(reason, site))

  # An E2E test's SQL sandbox, for the reads of the connection test's task
  defp sandbox_owner(socket) do
    if Application.get_env(Brando.otp_app(), :sql_sandbox, false), do: get_connect_info(socket, :user_agent)
  end

  defp toast_error(socket, message) do
    BrandoAdmin.Toast.send_to(socket.assigns.current_user, message, %{level: :error, type: :notification})
    {:noreply, socket}
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp deploy_strategy("local"), do: :local
  defp deploy_strategy("rsync"), do: :rsync
  defp deploy_strategy("s3"), do: :s3
  defp deploy_strategy("cloudflare_pages"), do: :cloudflare_pages
  defp deploy_strategy(_none), do: nil

  defp parse_integer(value, default) do
    case Integer.parse(to_string(value)) do
      {integer, ""} -> integer
      _invalid -> default
    end
  end

  defp deploy_value(%{deploy_config: nil}, _field), do: nil
  defp deploy_value(%{deploy_config: config}, field), do: Map.get(config, field)

  # Offered while the installation allows it, and kept for a site that has it
  defp local_delivery_offered?(site),
    do: DeployConfig.local_delivery_allowed?() or deploy_value(site, :strategy) == :local

  defp strategy_label(site) do
    case deploy_value(site, :strategy) do
      :local -> gettext("Served by this installation")
      :rsync -> "Rsync"
      :s3 -> "Amazon S3"
      :cloudflare_pages -> "Cloudflare Pages"
      nil -> gettext("Build and preview only")
    end
  end

  defp local_delivery_note(%{published_build: version} = site) when is_binary(version) do
    if Site.local_delivery?(site),
      do: gettext("The live environment's domain answers from %{version}, the published build.", version: version),
      else: local_delivery_note(%{site | published_build: nil})
  end

  defp local_delivery_note(_site),
    do:
      gettext(
        "The live environment's domain answers from the published build. Until a build is deployed, it answers as it does now."
      )

  defp format_datetime(datetime), do: BrandoAdmin.Dates.short(datetime)
end
