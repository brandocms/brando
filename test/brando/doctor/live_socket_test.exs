defmodule Brando.Doctor.Checks.LiveSocketTest do
  use ExUnit.Case, async: true

  alias Brando.Doctor.Checks.LiveSocket
  alias Brando.Doctor.Result

  @socket [compress: true, max_frame_size: 1_000_000]
  @limits [max_fragmented_message_size: 1_000_000, max_inflate_ratio: 200]
  @http [:inet6, port: 4000, websocket_options: @limits]
  @config [adapter: Bandit.PhoenixAdapter, http: @http]

  defp evaluate(ws, config, version \\ ~c"1.16.0") do
    LiveSocket.evaluate([{"/live", Phoenix.LiveView.Socket, websocket: ws}], config, version)
  end

  test "checks each enabled listener, including an HTTPS-only site and bounded custom limits" do
    assert %Result{status: :ok} = evaluate(@socket, @config, "1.15.0")
    https = [websocket_options: [max_fragmented_message_size: 2_000_000, max_inflate_ratio: 100]]
    config = [adapter: Bandit.PhoenixAdapter, http: false, https: https]
    assert %Result{status: :ok} = evaluate([compress: true, max_frame_size: 2_000_000], config)

    for listener <- [false, [websocket_options: [enabled: false]], [websocket_options: [compress: false]]] do
      assert %Result{status: :ok} = evaluate(@socket, Keyword.put(@config, :https, listener))
    end
  end

  test "a default ratio on just one listener names it and gives the coordinated fix" do
    https = [websocket_options: [max_fragmented_message_size: 1_000_000]]

    assert %Result{status: :warning, summary: summary, items: [item], fix: fix} =
             evaluate(@socket, Keyword.put(@config, :https, https))

    assert summary =~ "https"
    assert item =~ "max_inflate_ratio=25"
    assert fix =~ "compress: true"
    assert fix =~ "max_frame_size"
    assert fix =~ "max_fragmented_message_size"
    assert fix =~ "max_inflate_ratio: 200"
  end

  test "WebSockAdapter's frame default overrides the listener and either input can exceed the budget" do
    opts = Keyword.put(@limits, :max_frame_size, 1_000_000)
    config = [adapter: Bandit.PhoenixAdapter, http: [websocket_options: opts]]
    assert %Result{status: :warning} = evaluate([compress: true], config)

    for size <- [0, 1_000_001, nil] do
      for key <- [:max_frame_size, :max_fragmented_message_size] do
        assert %Result{status: :warning} = evaluate(Keyword.put(@socket, key, size), config)
      end

      ws = Keyword.put(@limits, :max_fragmented_message_size, size)
      assert %Result{status: :warning} = evaluate(@socket, put_in(config, [:http, :websocket_options], ws))
    end

    assert %Result{status: :warning} =
             evaluate(@socket, put_in(config, [:http, :websocket_options], max_inflate_ratio: 200))

    assert %Result{status: :warning} =
             evaluate(@socket, put_in(config, [:http, :websocket_options, :max_inflate_ratio], 201))
  end

  test "the listener's ratio applies to other compressed sockets too" do
    sockets = [
      {"/live", Phoenix.LiveView.Socket, websocket: @socket},
      {"/other", Other.Socket, websocket: [compress: true]},
      {"/uncompressed", Other.Socket, websocket: true}
    ]

    assert %Result{status: :warning, items: [item]} = LiveSocket.evaluate(sockets, @config, "1.15.0")
    assert item =~ "/other"
  end

  test "warns if Bandit cannot be verified and skips other adapters and uncompressed sites" do
    for version <- [nil, "unknown", "1.14.1"] do
      assert %Result{status: :warning, fix: fix} = evaluate(@socket, @config, version)
      assert fix =~ "upgrade Bandit"
    end

    for websocket <- [false, true, [], [compress: false]] do
      assert %Result{status: :skipped} = evaluate(websocket, @config)
    end

    assert %Result{status: :skipped} = evaluate(@socket, adapter: Phoenix.Endpoint.Cowboy2Adapter, http: true)
    assert %Result{status: :skipped} = evaluate(@socket, adapter: Bandit.PhoenixAdapter, https: false)
  end
end
