defmodule Brando.ObanConfig do
  @moduledoc """
  Lays an application's `config :brando, Oban` over Brando's default
  (`Brando.Supervisor.default_oban_config/0`).

  - Queues join Brando's by name, and a queue Brando also has takes the
    application's value. `queues: false` runs no queue.
  - Cron entries, from the application's Oban configuration and from
    `config :my_app, :cron_jobs`, join Brando's. An entry for a worker
    Brando schedules replaces Brando's entry for it: with a schedule only
    (`{"0 6 * * *", Brando.Worker.SitemapGenerator}`) it keeps the options
    of Brando's entry, with options of its own it has those. Cron switched
    off (`cron: false` or `crontab: false`) runs none of Brando's entries.
    The application's cron options, `timezone:` among them, apply to
    Brando's entries too.
  - Every other key, the pruner, the lifeline and `plugins:` among them,
    replaces the default's.

  Oban takes the cron, pruner and lifeline services under their key
  (`cron: [crontab: …]`), as plugins (`{Oban.Plugins.Cron, crontab: …}`)
  and, for cron, as top-level `crontab:` and `timezone:`. Whichever the
  application writes, the result has each service once, under its key.
  """

  @service_plugins %{
    Oban.Cron => :cron,
    Oban.Plugins.Cron => :cron,
    Oban.Pruner => :pruner,
    Oban.Plugins.Pruner => :pruner,
    Oban.Lifeline => :lifeline,
    Oban.Plugins.Lifeline => :lifeline,
    # Oban Pro's take the place of Oban's: beside Brando's pruner, the
    # application's would keep nothing longer than Brando's five minutes
    Oban.Pro.Plugins.DynamicPruner => :pruner,
    Oban.Pro.Plugins.DynamicLifeline => :lifeline
  }

  @pro_plugins [Oban.Pro.Plugins.DynamicPruner, Oban.Pro.Plugins.DynamicLifeline]

  @doc """
  The options Oban starts with, from the application's `config :brando,
  Oban` (`site`, nil without one), its `config :brando, :oban_defaults` and
  its `:cron_jobs`: `site` as it is with `oban_defaults` false, otherwise
  `merge/3` over Brando's default.
  """
  def resolve(site, false, _cron_jobs) when is_list(site), do: site

  def resolve(site, _oban_defaults, cron_jobs),
    do: merge(Brando.Supervisor.default_oban_config(), site || [], cron_jobs)

  @doc """
  Has Oban start with `options` as they are: for a task that narrows what
  Oban would start with (`Brando.Supervisor.oban_config/0`) before it starts
  the application. Sets `config :brando, Oban` and `:oban_defaults`.
  """
  def put(options) do
    Application.put_env(:brando, Oban, options)
    Application.put_env(:brando, :oban_defaults, false)
  end

  @doc "`site`'s Oban options and `cron_jobs` laid over `default`, as the moduledoc says."
  def merge(default, site, cron_jobs) do
    site = lift_services(site)

    default
    |> Keyword.merge(site)
    |> Keyword.put(:queues, merge_queues(default[:queues], Keyword.fetch(site, :queues)))
    |> Keyword.put(:cron, merge_cron(default[:cron], site[:cron], cron_jobs))
  end

  @doc """
  The cron entries Oban runs with `options`: none in a testing mode, with
  `plugins: false` or with cron switched off.
  """
  def crontab(options) do
    options = lift_services(options)

    with false <- options[:testing] in [:inline, :manual] or options[:plugins] == false,
         cron when cron not in [nil, false] <- options[:cron],
         {_module, opts} <- service(cron),
         crontab when is_list(crontab) <- opts[:crontab] do
      crontab
    else
      _ -> []
    end
  end

  defp merge_queues(default, :error), do: default
  defp merge_queues(default, {:ok, site}) when is_list(default) and is_list(site), do: Keyword.merge(default, site)
  defp merge_queues(_default, {:ok, site}), do: site

  defp merge_cron(_default, false, _cron_jobs), do: false

  defp merge_cron(default, site, cron_jobs) do
    {_module, default_opts} = service(default)
    {module, site_opts} = service(site || [])
    crontab = merge_crontab(default_opts[:crontab] || [], (site_opts[:crontab] || []) ++ cron_jobs)
    opts = default_opts |> Keyword.merge(site_opts) |> Keyword.put(:crontab, crontab)

    if module == Oban.Cron, do: opts, else: {module, opts}
  end

  # The site's entries replace Brando's for the same worker, and a schedule
  # alone takes the options of Brando's entry. An entry written twice (in
  # Oban's configuration and in `:cron_jobs`) runs once.
  defp merge_crontab(brando, site) do
    brando_opts = for {_schedule, _worker, opts} = entry <- brando, into: %{}, do: {worker(entry), opts}

    site =
      Enum.map(site, fn
        {schedule, worker} = entry -> if opts = brando_opts[worker(entry)], do: {schedule, worker, opts}, else: entry
        entry -> entry
      end)

    replaced = MapSet.new(site, &worker/1)
    Enum.uniq(Enum.reject(brando, &(worker(&1) in replaced)) ++ site)
  end

  # Oban takes a worker module only. An entry it rejects passes through as it is.
  defp worker({_schedule, worker}), do: worker
  defp worker({_schedule, worker, _opts}), do: worker
  defp worker(entry), do: entry

  # Moves the cron, pruner and lifeline the site writes as plugins, or as
  # top-level `crontab:` and `timezone:`, to their key
  defp lift_services(site) do
    {services, site} =
      case site[:plugins] do
        plugins when is_list(plugins) ->
          {services, plugins} = Enum.split_with(plugins, &service_key/1)
          {Enum.map(services, &{service_key(&1), service_value(&1)}), Keyword.put(site, :plugins, plugins)}

        _plugins ->
          {[], site}
      end

    {crontab, site} = Keyword.split(site, [:crontab, :timezone])
    cron = if crontab[:crontab] == false, do: false, else: crontab
    services = if crontab == [], do: services, else: services ++ [cron: cron]

    Enum.reduce(services, site, fn {key, value}, site -> Keyword.put_new(site, key, value) end)
  end

  defp service_key({module, _opts}), do: service_key(module)
  defp service_key(module), do: @service_plugins[module]

  # Oban's own plugin is the service's default module, so its options are
  # enough; Oban Pro's is named with them
  defp service_value({module, opts}) when module in @pro_plugins, do: {module, opts}
  defp service_value(module) when module in @pro_plugins, do: {module, []}
  defp service_value({_module, opts}), do: opts
  defp service_value(_module), do: []

  defp service({module, opts}) when is_atom(module) and is_list(opts), do: {rename(module), opts}
  defp service(module) when is_atom(module), do: {rename(module), []}
  defp service(opts) when is_list(opts), do: {Oban.Cron, opts}

  defp rename(Oban.Plugins.Cron), do: Oban.Cron
  defp rename(module), do: module
end
