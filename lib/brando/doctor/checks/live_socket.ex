defmodule Brando.Doctor.Checks.LiveSocket do
  @moduledoc """
  Checks the compiled LiveView WebSocket together with each Bandit listener
  after runtime configuration. WebSockAdapter supplies its own frame limit
  when the socket does not set one, overriding the listener.
  """
  use Brando.Doctor.Check
  use Gettext, backend: Brando.Gettext

  # Bandit defaults to 8,000,000 bytes and 25:1. Repeated form submissions
  # can compress much further, so reduce both input limits in proportion.
  @budget 8_000_000 * 25
  @ratio 200
  @bytes div(@budget, @ratio)

  @impl true
  def id, do: "live_socket"

  @impl true
  def label, do: dgettext("doctor", "LiveView WebSocket")

  @doc "Options for the endpoint's /live WebSocket, as written by the installer."
  def socket_options, do: [compress: true, max_frame_size: @bytes]

  @doc "Bandit websocket_options for every listener serving that socket."
  def listener_options, do: [max_fragmented_message_size: @bytes, max_inflate_ratio: @ratio]

  @doc "Bandit 1.15 also checks the first fragment against the message limit."
  def supported?(version) when is_binary(version) or is_list(version) do
    case Version.parse(to_string(version)) do
      {:ok, version} -> Version.match?(version, "~> 1.15")
      :error -> false
    end
  end

  def supported?(_version), do: false

  @impl true
  def run(_context) do
    endpoint = Brando.endpoint()
    evaluate(endpoint.__sockets__(), config(endpoint), Application.spec(:bandit, :vsn))
  end

  # The endpoint's configuration table exists only after it starts.
  defp config(endpoint) do
    for key <- [:adapter, :http, :https], do: {key, endpoint.config(key)}
  rescue
    ArgumentError -> Application.get_env(Brando.otp_app(), endpoint, [])
  end

  @doc "Checks the endpoint's sockets and final configuration without reading its source."
  @spec evaluate(list(), keyword(), term()) :: Brando.Doctor.Result.t()
  def evaluate(sockets, config, version) do
    compressed =
      for {path, module, opts} <- sockets,
          ws = opts[:websocket],
          is_list(ws) and ws[:compress],
          do: {path, module, ws}

    with Bandit.PhoenixAdapter <- config[:adapter],
         true <- Enum.any?(compressed, &match?({"/live", Phoenix.LiveView.Socket, _}, &1)),
         [_ | _] = listeners <- listeners(config) do
      if supported?(version) do
        check_limits(compressed, listeners)
      else
        warning(dgettext("doctor", "compression on /live needs Bandit 1.x from 1.15"),
          fix: dgettext("doctor", "upgrade Bandit or turn off compression on /live")
        )
      end
    else
      _ -> skipped(dgettext("doctor", "Bandit compression on /live is off"))
    end
  end

  defp listeners(config) do
    for scheme <- [:http, :https],
        listener = config[scheme],
        options = listener[:websocket_options] || [],
        Keyword.get(options, :enabled, true) and Keyword.get(options, :compress, true),
        do: {scheme, options}
  end

  defp check_limits(sockets, listeners) do
    problems =
      for {scheme, opts} <- listeners,
          {path, _, ws} <- sockets,
          problem = problem(ws, opts),
          do: {scheme, "#{scheme} #{path} #{problem}"}

    if problems == [] do
      ok(dgettext("doctor", "compression and message limits configured on /live"))
    else
      warning(
        dgettext("doctor", "check WebSocket compression limits on %{listeners}",
          listeners: problems |> Keyword.keys() |> Enum.uniq() |> Enum.join(", ")
        ),
        items: Keyword.values(problems),
        fix:
          dgettext(
            "doctor",
            "Bandit can disconnect an editor during a save or allow oversized messages. Set %{socket} on /live and websocket_options: %{listener} on each listener together. Check the frame limits of other compressed sockets too.",
            socket: inspect(socket_options()),
            listener: inspect(listener_options())
          )
      )
    end
  end

  # Negotiation uses the listener's ratio. For sizes the upgrade wins,
  # including WebSockAdapter's own default when the socket omits the frame.
  defp problem(ws, opts) do
    frame = Keyword.get(ws, :max_frame_size, :default)
    listener = Keyword.get(opts, :max_fragmented_message_size, 8_000_000)
    fragments = Keyword.get(ws, :max_fragmented_message_size, listener)
    ratio = Keyword.get(opts, :max_inflate_ratio, 25)

    unless is_integer(ratio) and ratio > 25 and Enum.all?([frame, fragments, listener], &bounded?(&1, ratio)) do
      limits =
        "max_frame_size=#{inspect(frame)}, max_fragmented_message_size=#{inspect(fragments)}, max_inflate_ratio=#{inspect(ratio)}"

      if fragments == listener,
        do: limits,
        else: limits <> ", websocket_options.max_fragmented_message_size=#{inspect(listener)}"
    end
  end

  defp bounded?(size, ratio), do: is_integer(size) and size > 0 and size * ratio <= @budget
end
