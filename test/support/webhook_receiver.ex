defmodule Brando.WebhookReceiver do
  @moduledoc """
  A fake webhook receiver for tests, like Bypass: a small HTTP/1.1 server on
  a random loopback port. Every request it gets is sent to the test process
  as `{:webhook_request, %{method, path, headers, body}}`, and `respond`
  decides the answer: `{status, body}`, `{status, headers, body}`, or
  `{:sleep, ms}` to answer nothing for that long. `start(respond, {0, 0, 0, 0, 0, 0, 0, 1})`
  listens on IPv6 loopback.

      receiver = Brando.WebhookReceiver.start(fn _request -> {200, "ok"} end)
      url = Brando.WebhookReceiver.url(receiver, "/hook")
  """

  def start(respond \\ fn _request -> {200, "ok"} end, ip \\ {127, 0, 0, 1}) do
    test = self()
    family = if tuple_size(ip) == 8, do: [:inet6], else: []
    {:ok, socket} = :gen_tcp.listen(0, family ++ [:binary, packet: :raw, active: false, reuseaddr: true, ip: ip])
    {:ok, port} = :inet.port(socket)
    pid = spawn(fn -> accept(socket, test, respond) end)
    :gen_tcp.controlling_process(socket, pid)
    ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)
    %{port: port, pid: pid}
  end

  def url(%{port: port}, path \\ "/hook"), do: "http://127.0.0.1:#{port}#{path}"

  defp accept(socket, test, respond) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        handler = spawn(fn -> serve(client, test, respond) end)
        :gen_tcp.controlling_process(client, handler)
        send(handler, :go)
        accept(socket, test, respond)

      {:error, _} ->
        :ok
    end
  end

  defp serve(client, test, respond) do
    receive do
      :go -> :ok
    end

    with {:ok, request} <- read_request(client) do
      send(test, {:webhook_request, request})
      reply(client, respond.(request))
    end

    :gen_tcp.close(client)
  end

  defp read_request(client), do: read_head(client, "")

  defp read_head(client, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        [request_line | header_lines] = String.split(head, "\r\n")
        [method, path, _version] = String.split(request_line, " ")

        headers =
          Map.new(header_lines, fn line ->
            [key, value] = String.split(line, ":", parts: 2)
            {String.downcase(key), String.trim(value)}
          end)

        length = String.to_integer(Map.get(headers, "content-length", "0"))
        {:ok, body} = read_body(client, rest, length)
        {:ok, %{method: method, path: path, headers: headers, body: body}}

      [_incomplete] ->
        case :gen_tcp.recv(client, 0, 5_000) do
          {:ok, data} -> read_head(client, buffer <> data)
          error -> error
        end
    end
  end

  defp read_body(_client, buffer, length) when byte_size(buffer) >= length, do: {:ok, binary_part(buffer, 0, length)}

  defp read_body(client, buffer, length) do
    case :gen_tcp.recv(client, 0, 5_000) do
      {:ok, data} -> read_body(client, buffer <> data, length)
      error -> error
    end
  end

  defp reply(client, {:sleep, ms}), do: Process.sleep(ms) && :gen_tcp.close(client)
  defp reply(client, {status, body}), do: reply(client, {status, [], body})

  defp reply(client, {status, headers, body}) do
    head =
      Enum.map_join(
        [{"content-length", Integer.to_string(byte_size(body))}, {"connection", "close"} | headers],
        fn {key, value} -> "#{key}: #{value}\r\n" end
      )

    :gen_tcp.send(client, "HTTP/1.1 #{status} Status\r\n#{head}\r\n#{body}")
  end
end

defmodule Brando.WebhookTestResolver do
  @moduledoc """
  DNS for webhook tests (`config :brando, Brando.Webhooks, resolver: ...`):
  `*.example.com`, `hooks.slack.com` and one Teams host are public, `*.internal.test` private, `pinned.test` is
  loopback, `rebind.test` answers what `rebind/1` set last, anything else is
  not found. For video lookups (`Brando.Videos.Metadata`), the providers'
  hosts and `*.b-cdn.net` are public, except `private-*.b-cdn.net`, which is
  the cloud metadata address.
  """

  @video_hosts ~w(vimeo.com i.vimeocdn.com www.youtube.com i.ytimg.com stream.mux.com image.mux.com)

  def resolve(host) do
    host = to_string(host)

    cond do
      # Before the other b-cdn.net hosts, which are public
      String.starts_with?(host, "private-") and String.ends_with?(host, ".b-cdn.net") -> {:ok, [{169, 254, 169, 254}]}
      public_host?(host) -> {:ok, [{93, 184, 216, 34}]}
      String.ends_with?(host, ".internal.test") -> {:ok, [{10, 0, 0, 5}]}
      host == "pinned.test" -> {:ok, [{127, 0, 0, 1}]}
      host == "mixed.test" -> {:ok, [{93, 184, 216, 34}, {192, 168, 1, 1}]}
      host == "rebind.test" -> {:ok, [:persistent_term.get({__MODULE__, :rebind}, {93, 184, 216, 34})]}
      true -> {:error, :nxdomain}
    end
  end

  defp public_host?(host) do
    host == "example.com" or String.ends_with?(host, ".example.com") or
      host in ["hooks.slack.com", "prod-01.westeurope.logic.azure.com"] or
      host in @video_hosts or String.ends_with?(host, ".b-cdn.net")
  end

  def rebind(address), do: :persistent_term.put({__MODULE__, :rebind}, address)

  @doc """
  The same names for `Brando.Sites.DeployConfig`'s deploy hosts, which it
  resolves per address family (`config :brando, Brando.Sites.DeployConfig,
  resolver: ...`): a test never waits on real DNS for a made-up host.
  """
  def resolve(host, :inet), do: resolve(host)
  def resolve(_host, :inet6), do: {:error, :nxdomain}
end

defmodule Brando.ServedHostsTestResolver do
  @moduledoc """
  DNS for `Brando.Tenant.ServedHosts` in tests (config/test.exs): a host
  answers what `answer/2` set for it, anything else does not resolve. Global,
  so a test that sets answers is `async: false` and calls `reset/0` on exit.
  """

  @behaviour Brando.Tenant.ServedHosts.Resolver

  @key {__MODULE__, :answers}
  @held_key {__MODULE__, :held}

  @impl true
  def lookup(host) do
    case Map.fetch(:persistent_term.get(@held_key, %{}), host) do
      {:ok, pid} ->
        send(pid, {:looking_up, host, self()})

        receive do
          :answer -> answer(host)
        end

      :error ->
        answer(host)
    end
  end

  defp answer(host), do: Map.get(:persistent_term.get(@key, %{}), host, {:error, :nxdomain})

  @doc """
  Holds every lookup of `host`: each sends `{:looking_up, host, lookup}` to
  `pid` and answers once `lookup` is sent `:answer`.
  """
  def hold(host, pid), do: :persistent_term.put(@held_key, Map.put(:persistent_term.get(@held_key, %{}), host, pid))

  @doc """
  Makes `host` resolve to `addresses` (strings), fail with `{:error, reason}`,
  or answer `{:incomplete, addresses, families}` or
  `{:incomplete, addresses, families, reasons}`: `addresses` (strings) for
  the families read, `families` unread, and `reasons` why.
  """
  def answer(host, {:error, _reason} = error), do: put(host, error)

  def answer(host, {:incomplete, addresses, families}),
    do: put(host, {:incomplete, Enum.map(addresses, &parse!/1), families})

  def answer(host, {:incomplete, addresses, families, reasons}),
    do: put(host, {:incomplete, Enum.map(addresses, &parse!/1), families, reasons})

  def answer(host, addresses) when is_list(addresses) do
    put(host, {:ok, Enum.map(addresses, &parse!/1)})
  end

  def reset do
    :persistent_term.erase(@key)
    :persistent_term.erase(@held_key)
  end

  defp put(host, answer), do: :persistent_term.put(@key, Map.put(:persistent_term.get(@key, %{}), host, answer))

  defp parse!(address) do
    {:ok, address} = :inet.parse_strict_address(String.to_charlist(address))
    address
  end
end
