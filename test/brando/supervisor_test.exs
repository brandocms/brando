defmodule Brando.SupervisorTest do
  # Deletes and restores `config :brando, Oban`, which is global.
  # Not async: changes the application environment
  use ExUnit.Case, async: false

  # Every environment that runs a test sets `testing:` in `config :brando,
  # Oban`, so Oban starts none of the cron, pruner and lifeline setup that
  # every production Brando runs. These put it through `Oban.Config.new/1`,
  # so an Oban major that drops a compatibility shim fails here rather than
  # in a release.
  # Boot loads these so a server that cannot load their native code fails to
  # start, in interactive releases too. A module a dependency renamed would be
  # skipped there without a word.
  test "every module whose native code boot loads exists" do
    for module <- Brando.Supervisor.native_modules() do
      assert {:module, ^module} = Code.ensure_loaded(module)
    end
  end

  # Stopping, Oban lets a job it is running finish within its
  # `shutdown_grace_period`. A worker's default shutdown of five seconds
  # would kill the tree first, and leave the job executing until Lifeline
  # rescues it (brandocms/brando#3611).
  test "the application waits for Brando's tree to stop" do
    spec = Supervisor.child_spec(Brando, [])
    assert spec.type == :supervisor
    assert Map.get(spec, :shutdown, :infinity) == :infinity
  end

  # Children stop last first. Oban, waiting out its grace period, stops
  # before the edit sessions and the 404 flusher the node still serves with
  test "Oban is the last child, so it stops first" do
    [last | _] = Enum.reverse(Brando.Supervisor.children())
    assert %{id: Oban} = Supervisor.child_spec(last, [])
  end

  # `config :brando, Oban`, `:oban_defaults` and (`otp_app: :brando` in the
  # tests) `:cron_jobs`, as they were
  defp keep_oban_env(_context) do
    previous = for key <- [Oban, :oban_defaults, :cron_jobs], do: {key, Application.fetch_env(:brando, key)}

    on_exit(fn -> Enum.each(previous, &restore_env/1) end)
  end

  defp restore_env({key, {:ok, value}}), do: Application.put_env(:brando, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:brando, key)

  describe "oban_config/0" do
    setup :keep_oban_env

    setup do
      Application.delete_env(:brando, Oban)
      Application.delete_env(:brando, :oban_defaults)
    end

    test "is a configuration Oban accepts" do
      assert %Oban.Config{} = Oban.Config.new(Brando.Supervisor.oban_config())
    end

    test "schedules Brando's workers through the cron service" do
      config = Oban.Config.new(Brando.Supervisor.oban_config())

      assert {Oban.Cron, cron_opts} = List.keyfind(config.plugins, Oban.Cron, 0)
      assert {Oban.Pruner, max_age: 300} = List.keyfind(config.plugins, Oban.Pruner, 0)
      assert {Oban.Lifeline, _} = List.keyfind(config.plugins, Oban.Lifeline, 0)

      workers =
        Enum.map(cron_opts[:crontab], fn
          {_schedule, worker} -> worker
          {_schedule, worker, _opts} -> worker
        end)

      assert Brando.Worker.SitemapGenerator in workers
      assert Brando.Worker.SoftDeletePurger in workers
      assert Brando.Worker.RevisionPurger in workers
      assert Brando.Worker.ActivityPurger in workers
      assert Brando.Worker.VideoUploadReaper in workers
      assert Brando.Worker.UploadIntentReaper in workers
      assert Brando.Worker.MediaOrphanCleanup in workers
      assert Brando.Worker.FormSubmissionPurger in workers
      assert Brando.Worker.NotFoundPurger in workers
      assert Brando.Worker.WebhookDeliveryPurger in workers
      assert {"*/10 * * * *", Brando.Worker.ScheduledPublishingSweep} in cron_opts[:crontab]
      assert Brando.Doctor.Checks.Oban.sweep_scheduled?(Brando.Supervisor.oban_config())
    end

    test "measures each site's usage only with tenancy_mode: :multi" do
      for mode <- [:none, :single] do
        Brando.Test.Support.put_test_env(:tenancy_mode, mode)
        config = Oban.Config.new(Brando.Supervisor.oban_config())
        refute Keyword.has_key?(config.queues, :site_usage)
        refute Brando.Doctor.Checks.Oban.scheduled?(Brando.Supervisor.oban_config(), Brando.Worker.SiteUsage)
      end

      Brando.Test.Support.put_test_env(:tenancy_mode, :multi)
      assert %Oban.Config{} = Oban.Config.new(Brando.Supervisor.oban_config())
      assert Brando.Doctor.Checks.Oban.site_usage_scheduled?(Brando.Supervisor.oban_config())
    end

    test "gives every queue Brando serializes a limit" do
      config = Oban.Config.new(Brando.Supervisor.oban_config())

      for queue <- [:default, :environment_operations, :ssg_builds, :image_processing, :upload_reaping] do
        assert config.queues[queue] == [limit: 1]
      end
    end

    test "runs content events in order and limits webhook deliveries" do
      config = Oban.Config.new(Brando.Supervisor.oban_config())

      assert config.queues[:content_events] == [limit: 1]
      assert config.queues[:webhooks] == [limit: 5]
      assert config.queues[:search_index] == [limit: 2]
      assert config.queues[:notifications] == [limit: 2]
    end
  end

  # An application's `config :brando, Oban` is laid over Brando's default
  # (brandocms/brando#4047)
  describe "oban_config/0 with the application's config :brando, Oban" do
    setup :keep_oban_env

    setup do
      Application.delete_env(:brando, :oban_defaults)
      %{default: Brando.Supervisor.default_oban_config()}
    end

    defp site(oban), do: Application.put_env(:brando, Oban, Keyword.put(oban, :repo, Brando.Repo.repo()))

    defp crontab(config) do
      {Oban.Cron, opts} = List.keyfind(config.plugins, Oban.Cron, 0)
      opts[:crontab]
    end

    test "a queue of its own keeps every queue and cron job of Brando's", %{default: default} do
      site(queues: [mailers: 5])
      config = Oban.Config.new(Brando.Supervisor.oban_config())

      assert config.queues[:mailers] == [limit: 5]

      for {queue, opts} <- default[:queues] do
        assert config.queues[queue] == opts
      end

      assert Enum.sort(crontab(config)) == Enum.sort(default[:cron][:crontab])
    end

    test "a queue Brando has takes the application's limit", %{default: default} do
      site(queues: [default: 10])
      config = Oban.Config.new(Brando.Supervisor.oban_config())

      assert config.queues[:default] == [limit: 10]
      assert Keyword.keys(config.queues) |> Enum.sort() == default[:queues] |> Keyword.keys() |> Enum.sort()
    end

    test "a Brando cron job it moves runs once, at its hour" do
      site(cron: [crontab: [{"0 6 * * *", Brando.Worker.SitemapGenerator}]])
      config = Oban.Config.new(Brando.Supervisor.oban_config())

      assert for({_schedule, Brando.Worker.SitemapGenerator} = entry <- crontab(config), do: entry) ==
               [{"0 6 * * *", Brando.Worker.SitemapGenerator}]

      assert {"0 3 * * *", Brando.Worker.SoftDeletePurger} in crontab(config)
    end

    test "Brando's whole list, copied into the application's, runs as before", %{default: default} do
      site(queues: default[:queues], cron: default[:cron])
      assert Map.new(Brando.Supervisor.oban_config()) == Map.new(default)
    end

    test "with :oban_defaults false, the application's configuration is all there is" do
      site(queues: [mailers: 5], cron: [crontab: [{"0 6 * * *", Brando.Worker.SitemapGenerator}]])
      oban = Application.get_env(:brando, Oban)
      Application.put_env(:brando, :cron_jobs, [{"0 7 * * *", Brando.Worker.DraftPurger}])

      Application.put_env(:brando, :oban_defaults, false)
      assert Brando.Supervisor.oban_config() == oban

      # Any other value merges
      for value <- [true, nil, :no, "false"] do
        Application.put_env(:brando, :oban_defaults, value)
        assert Brando.Supervisor.oban_config()[:queues][:webhooks] == [limit: 5], inspect(value)
      end
    end

    test "with :oban_defaults false and no config :brando, Oban, Brando's default", %{default: default} do
      Application.delete_env(:brando, Oban)
      Application.put_env(:brando, :oban_defaults, false)
      assert Map.new(Brando.Supervisor.oban_config()) == Map.new(default)
    end

    test "switched off as Oban reads it, Brando's queues, plugins or cron jobs stay off" do
      site(queues: false)
      assert Oban.Config.new(Brando.Supervisor.oban_config()).queues == []

      site(plugins: false)
      assert Oban.Config.new(Brando.Supervisor.oban_config()).plugins == []

      for off <- [[crontab: false], [cron: false]] do
        site(off)
        config = Oban.Config.new(Brando.Supervisor.oban_config())
        refute List.keymember?(config.plugins, Oban.Cron, 0), inspect(off)
        assert List.keymember?(config.plugins, Oban.Pruner, 0)
      end
    end

    # `config/test.exs`, the E2E app's and the one `mix brando.install` writes
    test "a test configuration starts no queue, cron or plugin" do
      for oban <- [
            [crontab: false, queues: false, plugins: false, testing: :inline],
            [queues: false, plugins: false, testing: :inline],
            Brando.Doctor.Checks.TestOban.config(Brando.Repo.repo())
          ] do
        site(oban)
        config = Oban.Config.new(Brando.Supervisor.oban_config())
        assert {config.queues, config.plugins, config.stager} == {[], [], false}, inspect(oban)
      end
    end

    test "a cron job from config :my_app, :cron_jobs joins Brando's" do
      Application.put_env(:brando, :cron_jobs, [{"0 7 * * *", Brando.Worker.DraftPurger}])
      site(queues: [mailers: 5])
      config = Oban.Config.new(Brando.Supervisor.oban_config())

      assert {"0 7 * * *", Brando.Worker.DraftPurger} in crontab(config)
      refute {"15 4 * * *", Brando.Worker.DraftPurger} in crontab(config)
      assert {"0 2 * * *", Brando.Worker.SitemapGenerator} in crontab(config)
    end
  end
end
