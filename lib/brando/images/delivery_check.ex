defmodule Brando.Images.DeliveryCheck do
  @moduledoc "Checks the configured origin and public edge independently. Never changes bucket contents."

  alias Brando.CDN
  alias Brando.Images
  alias Brando.Images.Delivery

  @doc "Probe the exact public URLs before making a candidate current."
  def check_edge(cdn, %{"source" => key, "public" => public?, "keys" => sizes}) do
    with :ok <- edge(cdn, key, public?), do: check_edge(cdn, sizes)
  end

  def check_edge(cdn, keys) when is_list(keys) do
    Enum.reduce_while(keys, :ok, fn key, :ok ->
      case edge(cdn, key, true) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  def verify(%{delivery: %{"active" => active}} = image, cfg) do
    with :ok <- destination(active, cfg),
         :ok <- check_source(image, cfg, active) do
      check_sizes(active["keys"], cfg)
    end
  end

  def verify(_, _), do: {:error, :undelivered}

  defp destination(%{"bucket" => bucket}, %{cdn: %{enabled: true, versioned: true, bucket: bucket}}), do: :ok
  defp destination(_, _), do: {:error, :destination_changed}

  defp check_source(image, cfg, active) do
    with true <- active["path"] == image.path,
         {:ok, _} <- Delivery.read_remote(image, cfg) do
      edge(cfg.cdn, active["source"], active["public"])
    else
      {:error, :original_checksum_mismatch} = error -> error
      _ -> {:error, :source_unavailable}
    end
  end

  defp check_sizes(keys, cfg) do
    Enum.reduce_while(keys, :ok, fn key, :ok ->
      with {:ok, _} <- CDN.head_object(key, cfg),
           :ok <- edge(cfg.cdn, key, true) do
        {:cont, :ok}
      else
        {:error, :edge_unavailable} = error -> {:halt, error}
        _ -> {:halt, {:error, :size_unavailable}}
      end
    end)
  end

  # Only the configured edge, never a redirect or a host from an image row.
  defp edge(%{media_url: url}, key, public?) when is_binary(url) do
    case URI.new(url) do
      {:ok, %{scheme: scheme, host: host, query: nil, fragment: nil, userinfo: nil}}
      when scheme in ["http", "https"] and is_binary(host) ->
        probe(String.trim_trailing(url, "/") <> "/" <> key, public?)

      _ ->
        {:error, :edge_unavailable}
    end
  end

  defp edge(_, _, _), do: {:error, :edge_unavailable}

  defp probe(url, public?) do
    opts = Brando.RuntimeConfig.get_or(:image_cdn_probe_opts, [])

    case Req.head(url, Keyword.merge(opts, redirect: false, retry: false, receive_timeout: 10_000)) do
      {:ok, %{status: 200} = response} when public? ->
        case Req.Response.get_header(response, "content-type") do
          ["image/" <> _] -> :ok
          _ -> {:error, :edge_unavailable}
        end

      {:ok, %{status: status}} when not public? and status in [403, 404] ->
        :ok

      {:ok, %{status: 200}} ->
        {:error, :source_public}

      _ ->
        {:error, :edge_unavailable}
    end
  end

  @doc "Restore a complete generation to its local paths, without changing which URLs are served."
  def restore(%{delivery: %{"active" => active}} = image, cfg) do
    staging = Images.Utils.media_path("brando-private/restore-" <> Ecto.UUID.generate())

    try do
      with :ok <- destination(active, cfg),
           true <- active["path"] == image.path,
           :ok <- File.mkdir_p(staging),
           {:ok, source} <- Delivery.read_remote(image, cfg),
           :ok <- File.write(Path.join(staging, "source"), source, [:exclusive]),
           {:ok, sizes} <- stage_sizes(active["keys"], cfg, staging) do
        # Cleanup takes the same row lock. It either finishes before we install
        # the files, or sees the restored flag. No network I/O under the lock.
        files = [{Path.join(staging, "source"), image.path} | sizes]
        Delivery.record(image, %{"restored" => true}, fn -> install(files) end)
      else
        false -> {:error, :source_changed}
        error -> error
      end
    after
      File.rm_rf(staging)
    end
  end

  defp stage_sizes(keys, cfg, staging) do
    keys
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {"media/" <> path = key, index}, {:ok, files} ->
      file = Path.join(staging, Integer.to_string(index))

      with {:ok, data} <- CDN.get_object(key, cfg),
           :ok <- File.write(file, data, [:exclusive]) do
        {:cont, {:ok, [{file, path} | files]}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp install([]), do: :ok

  defp install([{staged, path} | rest]) do
    file = Images.Utils.media_path(path)

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.rename(staged, file) do
      install(rest)
    end
  end
end
