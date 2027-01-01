defmodule Brando.Test.ScopedEnvTest do
  # The configuration keys a test sets for itself (`Brando.Test.ScopedEnv`):
  # two tests that set one each read their own value, through the function in
  # lib/ that reads it, and a process outside both reads the node's.
  use ExUnit.Case, async: true

  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.Exception.BlueprintError
  alias Brando.Test.ScopedEnv
  alias Brando.Trait.Translatable

  # {key, a value, another value, the read in lib/ that the key reaches}. Where
  # that read is private, the row reads the key itself, and the comment names
  # the test that fails when the read in lib/ bypasses the lookup.
  @cases [
    {Brando.Pages.Page, [translatable: [mode: :synchronized, source_controlled_fields: [:template]]],
     [translatable: [mode: :synchronized, source_controlled_fields: [:is_homepage]]], &__MODULE__.page_config/0},
    {Brando.Pages.Fragment, [translatable: [mode: :synchronized]],
     [translatable: [mode: :synchronized, source_controlled_fields: [:title]]], &__MODULE__.fragment_config/0},
    {Brando.Pages.Page, [module_sets: [blocks: "A"]], [module_sets: [blocks: "B"]], &__MODULE__.page_module_set/0},
    {Brando.Webhooks, [retention_days: 1], [retention_days: 2], &Brando.Webhooks.retention_days/0},
    {Brando.ContentEvents, [debounce_seconds: 1], [debounce_seconds: 2], &Brando.ContentEvents.debounce_seconds/0},
    {Brando.Notifications, [failed_job_interval: 1], [failed_job_interval: 2],
     &Brando.Notifications.Routing.failed_job_interval/0},
    {Brando.IndexNow, [batch_seconds: 1], [batch_seconds: 2], &Brando.IndexNow.batch_seconds/0},
    {Brando.Search, [enabled: false], [enabled: true, index: :b], &__MODULE__.search/0},
    {Brando.MCP, [requests_per_minute: 1], [requests_per_minute: 2], &__MODULE__.mcp_rate/0},
    {Brando.Figma, [guidance: "a"], [guidance: "b"], &__MODULE__.figma/0},
    {Brando.Crypto, [secret: String.duplicate("a", 32)], [secret: String.duplicate("b", 32)], &__MODULE__.hmac/0},
    # BrandoAdmin.FieldActionsLiveTest "an action whose blocks do not come in
    # time says so, without asking the model"
    {:ai_blocks_collect_ms, 1, 2, &__MODULE__.ai_blocks_collect_ms/0},
    # BrandoAdmin.EntryPlacesSweepTest and BrandoAdmin.WorkingCopyDocumentsTest
    {:blocks_in_turn, {1, 1}, {2, 2}, &__MODULE__.blocks_in_turn/0},
    # BrandoAdmin.BlocksInTurnTest
    {:remote_refresh_ms, 1, 2, &__MODULE__.remote_refresh_ms/0},
    {:default_site_frontend, A, B, &Brando.Site.Frontend.current/0},
    {:site_frontends, %{"a" => A}, %{"b" => B}, &__MODULE__.site_frontends/0},
    {:page_html_module, A, B, &Brando.Site.Frontend.page_html/0},
    {:media_url, "/a", "/b", &Brando.Utils.media_url/0},
    # Brando.Villain.RenderSourceQueryTest "Brando.Villain.render_modules/1 caches
    # its list when the test turns the query cache on"
    {:villain_query_cache, false, true, &__MODULE__.villain_query_cache/0},
    {:mailer, A, B, &Brando.Mailer.mailer/0},
    {Brando.Mailer, [from: "a@brandocms.com"], [from: "b@brandocms.com"], &Brando.Mailer.sender/0},
    # Brando.Forms.SubmitTest "a visitor is limited per window" and "with
    # Turnstile configured, the token must be confirmed",
    # Brando.Forms.StaticDeliveryTest "a static site posts to the configured
    # submit URL", Brando.Forms.FormTagTest "the configured component renders
    # the form"
    {Brando.Forms, [submit_url: "https://a.test"], [submit_url: "https://b.test"], &__MODULE__.forms/0},
    {Brando.FrontendEdit, [enabled: true], [enabled: false, x: 1], &__MODULE__.frontend_edit/0}
  ]

  test "two tests that set a key each read their own value; a process outside both reads the node's" do
    for {key, a, b, read} <- @cases do
      node_value = outside(read)
      owner_a = owner(key, a)
      owner_b = owner(key, b)

      # Both values are set, and stay set while all three processes read
      read_a = read_in(owner_a, read)
      read_b = read_in(owner_b, read)
      read_outside = outside(read)

      release(owner_a)
      release(owner_b)

      assert read_a != node_value, "#{inspect(key)}: #{inspect(a)} reads as the node's value"
      assert read_b != node_value, "#{inspect(key)}: #{inspect(b)} reads as the node's value"
      assert read_a != read_b, "#{inspect(key)}: both owners read #{inspect(read_a)}"
      assert read_outside == node_value, "#{inspect(key)}: a process outside both reads #{inspect(read_outside)}"
      assert outside(read) == node_value
    end
  end

  describe "Brando.Trait.Translatable.check_runtime_config!/0" do
    test "checks a policy the test sets for a schema the node does not configure, not outside the test" do
      assert Application.fetch_env(:brando, Brando.Pages.Page) == :error
      put_test_env(Brando.Pages.Page, translatable: [mode: :synchronized, source_controlled_fields: [:nope]])

      assert_raise BlueprintError, ~r/are not attributes/, &Translatable.check_runtime_config!/0
      assert %BlueprintError{message: message} = Task.await(Task.async(&check/0))
      assert message =~ "are not attributes"
      assert outside(&check/0) == :ok
    end

    test "checks a per-site policy the test sets, not outside the test" do
      put_test_env(Brando.Pages.Fragment,
        translatable: [mode: :independent],
        translatable_sites: %{"acme" => [mode: :shared]}
      )

      assert_raise BlueprintError, ~r/mode must be one of/, &Translatable.check_runtime_config!/0
      assert outside(&check/0) == :ok
    end
  end

  def page_config, do: Brando.Pages.Page.__translatable_config__()
  def fragment_config, do: Brando.Pages.Fragment.__translatable_config__()
  def page_module_set, do: Brando.Content.Proposals.configured_module_set(Brando.Pages.Page, :blocks)
  def search, do: {Brando.Search.enabled?(), Brando.config(Brando.Search)}
  def mcp_rate, do: Brando.MCP.config(:requests_per_minute, nil)
  def figma, do: Brando.AI.Agent.Guidance.code_figma_guidance()
  def hmac, do: Brando.Crypto.hmac("data", "scoped env test")
  def ai_blocks_collect_ms, do: Brando.RuntimeConfig.get_or(:ai_blocks_collect_ms, nil)
  def blocks_in_turn, do: Brando.RuntimeConfig.get_or(:blocks_in_turn, nil)
  def remote_refresh_ms, do: Brando.RuntimeConfig.get_or(:remote_refresh_ms, nil)

  def site_frontends do
    Brando.Site.Frontend.validate_config!()
  rescue
    e in Brando.Exception.ConfigError -> e.message
  end

  def villain_query_cache, do: Brando.RuntimeConfig.get_or(:villain_query_cache, :absent)
  def forms, do: Brando.RuntimeConfig.get_or(Brando.Forms, [])
  def frontend_edit, do: {Brando.FrontendEdit.enabled?(), Brando.config(Brando.FrontendEdit)}

  defp check do
    Translatable.check_runtime_config!()
  rescue
    e in BlueprintError -> e
  end

  # A process that sets `key` for itself, as a test does, and holds it until
  # `release/1`: it reads when `read_in/2` asks, then removes what it set
  defp owner(key, value) do
    test = self()

    pid =
      spawn_link(fn ->
        :ok = ScopedEnv.put(key, value)
        send(test, {:set, self()})
        serve(key, test)
      end)

    assert_receive {:set, ^pid}
    pid
  end

  defp serve(key, test) do
    receive do
      {:read, read} ->
        send(test, {:read, self(), read.()})
        serve(key, test)

      :release ->
        :ok = ScopedEnv.delete(self(), key)
        send(test, {:released, self()})
    end
  end

  defp read_in(owner, read) do
    send(owner, {:read, read})
    assert_receive {:read, ^owner, value}
    value
  end

  defp release(owner) do
    send(owner, :release)
    assert_receive {:released, ^owner}
  end

  # A process that sets nothing and does not carry the test in its `$callers`
  defp outside(read) do
    test = self()
    ref = make_ref()
    spawn_link(fn -> send(test, {:outside, ref, read.()}) end)
    assert_receive {:outside, ^ref, value}
    value
  end
end
