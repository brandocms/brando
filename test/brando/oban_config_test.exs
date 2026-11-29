defmodule Brando.ObanConfigTest do
  use ExUnit.Case, async: true

  alias Brando.ObanConfig
  alias Brando.Worker.SitemapGenerator
  alias Brando.Worker.SiteUsage
  alias Brando.Worker.SoftDeletePurger

  defmodule SiteWorker do
    use Oban.Worker
    @impl Oban.Worker
    def perform(_job), do: :ok
  end

  @brando_crontab [
    {"0 2 * * *", SitemapGenerator},
    {"0 3 * * *", SoftDeletePurger},
    {"45 5 * * *", SiteUsage, args: %{"all" => true}}
  ]
  @default [
    repo: Brando.Repo.repo(),
    queues: [default: [limit: 1], webhooks: [limit: 5]],
    cron: [crontab: @brando_crontab, timezone: "Etc/UTC"],
    pruner: [max_age: 300],
    lifeline: [rescue_after: :timer.minutes(60)]
  ]

  defp merge(site, cron_jobs \\ []), do: ObanConfig.merge(@default, site, cron_jobs)

  defp plugins(site) do
    config = Oban.Config.new(merge(site))
    Enum.group_by(config.plugins, &elem(&1, 0), &elem(&1, 1))
  end

  describe "queues" do
    test "join Brando's by name, and the application's value wins" do
      assert merge(queues: [default: 10, mailers: [limit: 2]])[:queues] ==
               [webhooks: [limit: 5], default: 10, mailers: [limit: 2]]
    end

    test "left out or empty are Brando's, false is none, and Oban's dynamic queues are the application's" do
      assert merge([])[:queues] == @default[:queues]
      assert merge(queues: [])[:queues] == @default[:queues]
      assert merge(queues: false)[:queues] == false
      assert merge(queues: {Oban.Pro.Plugins.DynamicQueues, []})[:queues] == {Oban.Pro.Plugins.DynamicQueues, []}
    end
  end

  test "every other key is the application's" do
    merged = merge(repo: MyApp.Repo, testing: :manual, prefix: "jobs", pruner: [max_age: 60], lifeline: false)

    assert merged[:repo] == MyApp.Repo
    assert merged[:testing] == :manual
    assert merged[:prefix] == "jobs"
    assert merged[:pruner] == [max_age: 60]
    assert merged[:lifeline] == false
  end

  # Oban takes a service under its key, as a plugin, and cron also as
  # top-level `crontab:` and `timezone:`. Two of one fail Oban's validation,
  # or run it twice.
  describe "one of each Oban service, whatever the spelling" do
    test "cron: Brando's entries join the application's, with its timezone" do
      own = [{"0 6 * * *", SiteWorker}]

      for site <- [
            [cron: [crontab: own, timezone: "Europe/Oslo"]],
            [cron: {Oban.Plugins.Cron, crontab: own, timezone: "Europe/Oslo"}],
            [crontab: own, timezone: "Europe/Oslo"],
            [plugins: [{Oban.Plugins.Cron, crontab: own, timezone: "Europe/Oslo"}]],
            [plugins: [{Oban.Cron, crontab: own, timezone: "Europe/Oslo"}]]
          ] do
        assert %{Oban.Cron => [opts]} = plugins(site), inspect(site)
        assert opts[:timezone] == "Europe/Oslo"
        assert opts[:crontab] == @brando_crontab ++ own
      end
    end

    test "cron as a plugin without options runs Brando's entries" do
      assert %{Oban.Cron => [opts]} = plugins(plugins: [Oban.Plugins.Cron])
      assert opts[:crontab] == @brando_crontab
    end

    test "pruner and lifeline: the application's options" do
      for site <- [
            [pruner: [max_age: 60], lifeline: [rescue_after: 1000]],
            [plugins: [{Oban.Plugins.Pruner, max_age: 60}, {Oban.Plugins.Lifeline, rescue_after: 1000}]],
            [plugins: [{Oban.Pruner, max_age: 60}, {Oban.Lifeline, rescue_after: 1000}]]
          ] do
        assert %{Oban.Pruner => [[max_age: 60]], Oban.Lifeline => [[rescue_after: 1000]]} = plugins(site), inspect(site)
      end

      assert %{Oban.Pruner => [[]], Oban.Lifeline => [[]]} =
               plugins(plugins: [Oban.Plugins.Pruner, Oban.Plugins.Lifeline])
    end

    test "Oban Pro's pruner and lifeline take the place of Brando's" do
      merged =
        merge(plugins: [{Oban.Pro.Plugins.DynamicPruner, mode: {:max_age, {7, :days}}}, Oban.Pro.Plugins.DynamicLifeline])

      assert merged[:pruner] == {Oban.Pro.Plugins.DynamicPruner, mode: {:max_age, {7, :days}}}
      assert merged[:lifeline] == {Oban.Pro.Plugins.DynamicLifeline, []}
      assert merged[:plugins] == []
    end

    test "a plugin of the application's own stays beside them" do
      plugins = plugins(plugins: [{Oban.Plugins.Reindexer, schedule: "@weekly"}])
      assert %{Oban.Reindexer => [[schedule: "@weekly"]], Oban.Cron => [_], Oban.Pruner => [_]} = plugins
    end

    test "switched off, none of Brando's" do
      for site <- [[cron: false], [crontab: false]] do
        assert merge(site)[:cron] == false
        refute Map.has_key?(plugins(site), Oban.Cron), inspect(site)
      end

      assert plugins(plugins: false) == %{}
      assert merge(plugins: false)[:plugins] == false
    end
  end

  describe "cron entries from config :my_app, :cron_jobs and the Oban configuration" do
    test "one written in both runs once, and the application's own worker keeps each of its entries" do
      own = [{"0 6 * * *", SiteWorker}, {"0 18 * * *", SiteWorker, args: %{"evening" => true}}]

      assert merge([cron: [crontab: own]], [{"0 6 * * *", SiteWorker}, {"30 12 * * *", SiteWorker}])[:cron][:crontab] ==
               @brando_crontab ++ own ++ [{"30 12 * * *", SiteWorker}]
    end

    test "one for a worker Brando schedules replaces Brando's, from either" do
      assert merge([cron: [crontab: [{"0 6 * * *", SitemapGenerator}]]], [{"0 4 * * *", SoftDeletePurger}])[:cron][
               :crontab
             ] ==
               [
                 {"45 5 * * *", SiteUsage, args: %{"all" => true}},
                 {"0 6 * * *", SitemapGenerator},
                 {"0 4 * * *", SoftDeletePurger}
               ]

      # Twice for the same Brando worker: both, and Brando's not at all
      assert merge([], [{"0 1 * * *", SitemapGenerator}, {"0 13 * * *", SitemapGenerator}])[:cron][:crontab] ==
               [
                 {"0 3 * * *", SoftDeletePurger},
                 {"45 5 * * *", SiteUsage, args: %{"all" => true}},
                 {"0 1 * * *", SitemapGenerator},
                 {"0 13 * * *", SitemapGenerator}
               ]
    end

    test "a schedule alone keeps the options of Brando's entry, and options of its own replace them" do
      assert {"0 6 * * *", SiteUsage, args: %{"all" => true}} in merge([], [{"0 6 * * *", SiteUsage}])[:cron][:crontab]

      crontab = merge([], [{"0 6 * * *", SiteUsage, args: %{"all" => true}, priority: 3}])[:cron][:crontab]
      assert {"0 6 * * *", SiteUsage, args: %{"all" => true}, priority: 3} in crontab
      refute Enum.any?(crontab, &match?({"45 5 * * *", SiteUsage, _}, &1))
    end

    test "Brando's list copied into the application's runs each once" do
      assert merge([cron: @default[:cron]], @brando_crontab)[:cron] == @default[:cron]
    end
  end

  describe "crontab/1" do
    test "the entries Oban runs, in any spelling" do
      own = [{"0 6 * * *", SiteWorker}]

      for options <- [[cron: [crontab: own]], [crontab: own], [plugins: [{Oban.Plugins.Cron, crontab: own}]]] do
        assert ObanConfig.crontab(options) == own, inspect(options)
      end
    end

    test "none in a testing mode, with plugins: false or with cron off" do
      own = [cron: [crontab: [{"0 6 * * *", SiteWorker}]]]

      for off <- [[testing: :inline], [testing: :manual], [plugins: false], [cron: false]] do
        assert ObanConfig.crontab(Keyword.merge(own, off)) == [], inspect(off)
      end

      assert ObanConfig.crontab(crontab: false) == []
      assert ObanConfig.crontab([]) == []
    end
  end
end
