defmodule Brando.Doctor.Checks.Configuration do
  @moduledoc """
  Required configuration: the endpoint's URL, the mailer and its sender,
  Google Workspace settings when sign-in is configured, the
  media CDN settings when a CDN is enabled, the optional `:req_llm`
  dependency when AI is configured, the Assistant's model and key when the
  Assistant is configured, and the deploy target settings: entries
  of the wrong form and, with several sites, destinations that more than one
  site may use, from config or the sites' own allowed targets.
  """
  use Brando.Doctor.Check
  use Gettext, backend: Brando.Gettext

  alias Brando.Doctor.Result
  alias Brando.Mailer
  alias Brando.Sites.DeployConfig

  @cdn_contexts [Brando.Images, Brando.Files]

  @impl true
  def id, do: "configuration"

  @impl true
  def label, do: dgettext("doctor", "Configuration")

  @impl true
  def run(context) do
    evaluate(
      [endpoint_url(), mailer(context.superuser?), google_sign_in()] ++
        Enum.map(@cdn_contexts, &cdn/1) ++ [ai_dependency(), assistant()] ++ deploy_targets(context.superuser?)
    )
  end

  @doc """
  Turns findings into a result. Each finding is `{status, item, problem}`:
  the status of one setting, the line `--verbose` shows for it, and the
  short problem for the summary (nil when it is fine). A finding may add a
  fourth element, the fix for its problem; problems without one point at
  the guides.
  """
  def evaluate(findings) do
    items = Enum.map(findings, &elem(&1, 1))
    problems = Enum.filter(findings, &(elem(&1, 0) in [:warning, :error]))
    status = findings |> Enum.map(&elem(&1, 0)) |> Enum.reduce(:ok, &Result.worst/2)

    case problems do
      [] ->
        ok(dgettext("doctor", "URL, mailer and media settings in place"), items: items)

      problems ->
        summary = Enum.map_join(problems, ", ", &elem(&1, 2))
        fix = problems |> Enum.map(&finding_fix/1) |> Enum.uniq() |> Enum.join("; ")
        apply(Result, status, [summary, [fix: fix, items: items]])
    end
  end

  defp finding_fix({_status, _item, _problem, fix}), do: fix
  defp finding_fix(_finding), do: dgettext("doctor", "see the guides for email, CDN delivery and the content assistant")

  @doc """
  The site's URL from the endpoint, or nil when the endpoint is not running
  or has no URL.
  """
  def site_url do
    Brando.endpoint().url()
  rescue
    # The endpoint's config table is not there until it starts
    ArgumentError -> nil
  end

  @doc "The endpoint URL as a finding (see `evaluate/1`)."
  def endpoint_url do
    url = site_url()
    host = url && URI.parse(url).host

    cond do
      host in [nil, ""] ->
        {:error, dgettext("doctor", "Endpoint URL: not set"), dgettext("doctor", "no endpoint URL")}

      host == "localhost" and Brando.env() == :prod ->
        {:warning, dgettext("doctor", "Endpoint URL: %{url}", url: url), dgettext("doctor", "endpoint URL is localhost")}

      true ->
        {:ok, dgettext("doctor", "Endpoint URL: %{url}", url: url), nil}
    end
  end

  @doc "Google sign-in uses the same configuration check as the login page, without exposing credentials."
  def google_sign_in do
    case Brando.Users.Google.status() do
      :off ->
        {:ok, dgettext("doctor", "Google sign-in is off"), nil}

      :ready ->
        {:ok, dgettext("doctor", "Google sign-in is configured"), nil}

      {:incomplete, keys} ->
        {:warning,
         dgettext("doctor", "Google sign-in is off. Missing or invalid settings include %{keys}.",
           keys: Enum.join(keys, ", ")
         ), dgettext("doctor", "incomplete Google sign-in settings"),
         dgettext(
           "doctor",
           "set client_id, client_secret and a list of Workspace domains in config :brando, Brando.Users.Google"
         )}
    end
  end

  @doc """
  The mailer and its sender as a finding, with the fix (see `evaluate/1`):
  a placeholder sender on an `example.com` domain is an error, since Brando
  sends nothing from it outside development, and a development adapter (or
  none) in production is a warning.

  With several sites and `superuser?` false, a site's sender with a problem
  is not named, nor its site: it may be another site's.
  """
  def mailer(superuser? \\ true) do
    mailer = Mailer.mailer()

    cond do
      is_nil(mailer) ->
        {:warning, dgettext("doctor", "Mailer: not set"), dgettext("doctor", "no mailer"),
         dgettext(
           "doctor",
           "run `mix brando.gen.mail`, then set `config :brando, Brando.Mailer, from: …` and the mailer's production adapter in runtime.exs"
         )}

      not Code.ensure_loaded?(mailer) ->
        {:error, dgettext("doctor", "Mailer: %{mailer} does not exist", mailer: inspect(mailer)),
         dgettext("doctor", "mailer module missing")}

      true ->
        sender_finding(mailer, superuser? or Brando.Tenant.mode() != :multi)
    end
  end

  # The first sender with a problem, else the first, and the adapter.
  defp sender_finding(mailer, named?) do
    senders = senders()

    # The worst first: a placeholder is an error, a missing sender a warning.
    {site, from} =
      Enum.find(senders, &Mailer.placeholder?(elem(&1, 1))) || Enum.find(senders, &is_nil(elem(&1, 1))) || hd(senders)

    cond do
      is_nil(from) ->
        {:warning, no_sender_item(mailer, site, named?), dgettext("doctor", "no sender address"),
         dgettext("doctor", "set the address Brando sends from: `config :brando, Brando.Mailer, from: …`")}

      Mailer.placeholder?(from) ->
        {:error, placeholder_item(mailer, from, site, named?), dgettext("doctor", "placeholder sender address"),
         dgettext(
           "doctor",
           "set `config :brando, Brando.Mailer, from: …` to an address your mail provider sends for"
         )}

      Brando.env() == :prod and development_adapter?(mailer) ->
        {:warning,
         dgettext("doctor", "Mailer: %{mailer}, adapter %{adapter}",
           mailer: inspect(mailer),
           adapter: inspect(adapter(mailer))
         ), dgettext("doctor", "no production mail adapter"),
         dgettext("doctor", "configure the mailer's production adapter and credentials in config/runtime.exs")}

      true ->
        {:ok, dgettext("doctor", "Mailer: %{mailer}, from %{from}", mailer: inspect(mailer), from: format_from(from)),
         nil}
    end
  end

  # `{site_key | nil, from}` for each sender Brando sends from, as
  # configured: `Brando.Mailer.sender/0` drops a placeholder outside
  # development. The general one sends account email outside any site (a
  # password reset from the login page), and each site sends from its own,
  # or else the general one.
  defp senders do
    config = Brando.RuntimeConfig.get_or(Mailer, [])
    sites = if is_map(config[:sites]), do: config[:sites], else: %{}

    [{nil, config[:from]} | for(key <- site_keys(sites), do: {key, (sites[key] || [])[:from] || config[:from]})]
  end

  defp site_keys(sites) do
    case Brando.Tenant.mode() do
      :single -> [Brando.config(:site_key)]
      :multi -> sites |> Map.keys() |> Enum.sort()
      _none -> []
    end
  rescue
    _error -> []
  end

  defp no_sender_item(mailer, nil, _named?),
    do: dgettext("doctor", "Mailer: %{mailer}, no sender", mailer: inspect(mailer))

  defp no_sender_item(mailer, site, true),
    do: dgettext("doctor", "Mailer: %{mailer}, no sender for site %{site}", mailer: inspect(mailer), site: site)

  defp no_sender_item(mailer, _site, false),
    do: dgettext("doctor", "Mailer: %{mailer}, a site has no sender; a superuser can see which", mailer: inspect(mailer))

  defp placeholder_item(mailer, from, nil, _named?),
    do:
      dgettext("doctor", "Mailer: %{mailer}, placeholder sender %{from}",
        mailer: inspect(mailer),
        from: format_from(from)
      )

  defp placeholder_item(mailer, _from, _site, false),
    do:
      dgettext("doctor", "Mailer: %{mailer}, a site's sender is a placeholder; a superuser can see which",
        mailer: inspect(mailer)
      )

  defp placeholder_item(mailer, from, site, true),
    do:
      dgettext("doctor", "Mailer: %{mailer}, placeholder sender %{from} for site %{site}",
        mailer: inspect(mailer),
        from: format_from(from),
        site: site
      )

  defp development_adapter?(mailer), do: adapter(mailer) in [nil, Swoosh.Adapters.Local, Swoosh.Adapters.Test]

  defp adapter(mailer), do: (Application.get_env(Brando.otp_app(), mailer) || [])[:adapter]

  defp format_from({name, address}), do: "#{name} <#{address}>"
  defp format_from(address), do: to_string(address)

  @doc "The CDN settings of a media context as a finding (see `evaluate/1`)."
  def cdn(context) do
    name = context |> Module.split() |> List.last()

    if Brando.CDN.enabled?(context) do
      config = Brando.CDN.config(context)

      missing =
        [bucket: blank?(config_value(config, :bucket)), media_url: blank?(config_value(config, :media_url))]
        |> Enum.filter(&elem(&1, 1))
        |> Enum.map(&to_string(elem(&1, 0)))
        |> Kernel.++(missing_s3(config_value(config, :s3)))

      cond do
        missing == [] and invalid_delivery_url?(config) ->
          {:error,
           dgettext(
             "doctor",
             "%{context} CDN needs a public HTTPS base URL without /media. Use the CDN endpoint or a custom domain.",
             context: name
           ), dgettext("doctor", "%{context} CDN incomplete", context: name)}

        missing == [] ->
          {:ok, dgettext("doctor", "%{context} CDN: %{bucket}", context: name, bucket: config_value(config, :bucket)),
           nil}

        true ->
          list = Enum.join(missing, ", ")

          {:error, dgettext("doctor", "%{context} CDN: missing %{settings}", context: name, settings: list),
           dgettext("doctor", "%{context} CDN incomplete", context: name)}
      end
    else
      {:ok, dgettext("doctor", "%{context} CDN: off", context: name), nil}
    end
  end

  defp invalid_delivery_url?(%{versioned: true, media_url: url}) do
    uri = URI.parse(url)

    origin =
      is_binary(uri.host) && String.ends_with?(uri.host, ".digitaloceanspaces.com") &&
        !String.ends_with?(uri.host, ".cdn.digitaloceanspaces.com")

    uri.scheme != "https" || !uri.host || uri.path not in [nil, "", "/"] || origin ||
      !is_nil(uri.userinfo || uri.query || uri.fragment)
  end

  defp invalid_delivery_url?(_), do: false

  defp missing_s3(:default) do
    case Brando.config(Brando.CDN.S3Config) do
      nil -> ["Brando.CDN.S3Config"]
      s3 -> missing_s3(s3)
    end
  end

  defp missing_s3(nil), do: ["s3"]

  defp missing_s3(s3) do
    for key <- [:access_key_id, :secret_access_key, :host], blank?(config_value(s3, key)), do: "s3.#{key}"
  end

  defp config_value(config, key) when is_map(config), do: Map.get(config, key)
  defp config_value(config, key) when is_list(config), do: Keyword.get(config, key)
  defp config_value(_config, _key), do: nil

  defp blank?(value), do: value in [nil, ""]

  @doc """
  The optional `:req_llm` dependency as a finding (see `evaluate/1`). Every
  AI feature needs it, so AI settings without it are a warning: the admin
  shows no AI actions and no Assistant then.
  """
  def ai_dependency, do: ai_dependency(Brando.AI.available?(), Brando.AI.settings())

  @doc "The finding for whether `:req_llm` is loaded and the AI settings that are set."
  def ai_dependency(true, _settings), do: {:ok, dgettext("doctor", "AI: req_llm installed"), nil}

  def ai_dependency(false, []), do: {:ok, dgettext("doctor", "AI: not installed (no req_llm dependency)"), nil}

  def ai_dependency(false, settings) do
    {:warning,
     dgettext("doctor", "AI: %{settings} set, but the req_llm dependency is missing",
       settings: Enum.join(settings, ", ")
     ), dgettext("doctor", "AI configured without req_llm"),
     dgettext("doctor", "add %{dependency} to deps in mix.exs and run mix deps.get, or remove the AI settings",
       dependency: inspect(Brando.AI.dependency())
     )}
  end

  @doc "The Assistant's model and key as a finding (see `evaluate/1`)."
  def assistant do
    agent = Brando.config(Brando.AI.Agent) || []

    cond do
      not Brando.AI.available?() ->
        {:ok, dgettext("doctor", "Assistant: needs the req_llm dependency"), nil}

      not Brando.AI.enabled?() ->
        {:ok, dgettext("doctor", "Assistant: AI turned off"), nil}

      is_nil(agent[:model]) ->
        {:ok, dgettext("doctor", "Assistant: not configured"), nil}

      Brando.AI.Agent.available?() ->
        {:ok, dgettext("doctor", "Assistant: %{model}", model: agent[:model]), nil}

      true ->
        {:warning, dgettext("doctor", "Assistant: %{model} has no API key", model: agent[:model]),
         dgettext("doctor", "no API key for the Assistant")}
    end
  end

  @doc """
  The operator's deploy target settings as findings (see `evaluate/1`). With
  several sites, a list entry without `{site_key}` grants every site, and
  entries of two sites that reach the same destination, in config's per-site
  map, in a list entry with `{site_key}` as it reads for each site, or in the
  sites' own allowed targets, let either replace the other's files; each
  entry says where it is set. A setting with an entry, key or value of the wrong form
  refuses the targets it would have allowed.

  A list entry that puts `{site_key}` in the rsync user alone gives every
  site the same path under its own account (`DeployConfig.account_bound_destinations/0`),
  safe only when each account is confined to its own directory: it is named
  once, however many sites there are.

  With `superuser?` false, entries every site may use, those told apart only
  by account and overlapping ones are counted, not named: they are other
  sites' destinations too, which a site's administrator could choose on
  Publishing.
  """
  def deploy_targets(superuser? \\ true) do
    multi? = Brando.Tenant.mode() == :multi

    shared = if multi?, do: shared_deploy_findings(superuser?), else: []

    findings = Enum.reject(shared ++ [unreadable_deploy_targets(DeployConfig.unreadable_settings())], &is_nil/1)

    cond do
      findings != [] -> findings
      multi? -> [{:ok, dgettext("doctor", "Deploy targets: none shared between sites"), nil}]
      true -> [{:ok, dgettext("doctor", "Deploy targets: one site"), nil}]
    end
  end

  defp shared_deploy_findings(superuser?) do
    overlapping = DeployConfig.overlapping_destinations(Brando.Tenant.Registry.list_sites())

    [shared_deploy_targets(DeployConfig.shared_destinations(), superuser?)] ++
      account_bound_deploy_targets(DeployConfig.account_bound_destinations(), superuser?) ++
      [overlapping_deploy_targets(overlapping, superuser?)]
  end

  defp shared_deploy_targets([], _superuser?), do: nil

  defp shared_deploy_targets(shared, superuser?) do
    {:warning, shared_item(shared, superuser?), dgettext("doctor", "deploy targets shared by every site"),
     dgettext(
       "doctor",
       "bind each deploy target to one site with `{site_key}`, or list each site's own under its key: %{example}",
       example: ~s(`s3_targets: %{"acme" => ["s3://acme-www"]}`)
     )}
  end

  defp shared_item(shared, true) do
    entries = Enum.map_join(shared, ", ", fn {setting, entry} -> "#{setting} #{entry}" end)
    dgettext("doctor", "Deploy targets: every site may use %{entries}", entries: entries)
  end

  defp shared_item(shared, false) do
    dngettext(
      "doctor",
      "Deploy targets: %{count} entry every site may use; a superuser can see which",
      "Deploy targets: %{count} entries every site may use; a superuser can see which",
      length(shared)
    )
  end

  # One finding for each entry, or one counting them without superuser
  defp account_bound_deploy_targets([], _superuser?), do: []

  defp account_bound_deploy_targets(entries, true) do
    for {setting, entry} <- entries do
      account_bound_finding(
        dgettext(
          "doctor",
          "Deploy targets: %{setting} %{entry} gives every site the same path under its own account. That is safe only if each account is confined to its own directory (chroot).",
          setting: setting,
          entry: entry
        )
      )
    end
  end

  defp account_bound_deploy_targets(entries, false) do
    [
      account_bound_finding(
        dngettext(
          "doctor",
          "Deploy targets: %{count} entry gives every site the same path under its own account; a superuser can see which. That is safe only if each account is confined to its own directory (chroot).",
          "Deploy targets: %{count} entries give every site the same path under its own account; a superuser can see which. That is safe only if each account is confined to its own directory (chroot).",
          length(entries)
        )
      )
    ]
  end

  defp account_bound_finding(item) do
    {:warning, item, dgettext("doctor", "deploy targets told apart only by account"),
     dgettext(
       "doctor",
       "confine each site's rsync account to its own directory (chroot), or put `{site_key}` in the path as well: %{example}",
       example: "`{site_key}@static.example.com:/www/{site_key}`"
     )}
  end

  defp overlapping_deploy_targets([], _superuser?), do: nil

  defp overlapping_deploy_targets(pairs, superuser?) do
    {:warning, overlap_item(pairs, superuser?), dgettext("doctor", "deploy targets shared between sites"),
     dgettext(
       "doctor",
       "give each site destinations apart from the other sites', in the deploy target map and in each site's allowed deploy targets under Sites"
     )}
  end

  defp overlap_item(pairs, true) do
    pairs =
      Enum.map_join(pairs, ", ", fn {setting, first, second} ->
        dgettext("doctor", "%{entry} and %{other_entry}",
          entry: deploy_entry(setting, first),
          other_entry: deploy_entry(setting, second)
        )
      end)

    dgettext("doctor", "Deploy targets: %{pairs} reach the same destination", pairs: pairs)
  end

  defp overlap_item(pairs, false) do
    dngettext(
      "doctor",
      "Deploy targets: %{count} pair of sites' entries reaches the same destination; a superuser can see which",
      "Deploy targets: %{count} pairs of sites' entries reach the same destination; a superuser can see which",
      length(pairs)
    )
  end

  # Where the entry is set, so the fix is made there
  defp deploy_entry(setting, {key, entry, :config}),
    do: dgettext("doctor", "%{setting} %{entry} for %{site}", setting: setting, entry: entry, site: key)

  defp deploy_entry(_setting, {key, entry, :site}),
    do: dgettext("doctor", "%{entry} in %{site}'s allowed deploy targets under Sites", entry: entry, site: key)

  defp unreadable_deploy_targets([]), do: nil

  defp unreadable_deploy_targets(settings) do
    {:warning,
     dgettext("doctor", "Deploy targets: %{settings} have entries no target can pass",
       settings: Enum.join(settings, ", ")
     ), dgettext("doctor", "deploy target entries that allow nothing"),
     dgettext(
       "doctor",
       "write each deploy target setting as a list of destinations, or as a map from each site key, a string, to a list of destinations"
     )}
  end
end
