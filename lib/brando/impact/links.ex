defmodule Brando.Impact.Links do
  @moduledoc """
  Resolve references against an artifact, without making requests. Follow
  concrete paths through the build's own ordered, language-specific rules.
  External destinations are outside the check.
  """
  alias Brando.SSG.BuildPath
  alias Brando.SSG.LocalDelivery
  alias Brando.SSG.RedirectList

  def base(index, path, href) do
    uri = %URI{scheme: "https", host: hd(index.hosts), path: path}
    if href, do: URI.merge(uri, href), else: uri
  rescue
    ArgumentError -> nil
  end

  # Compare the internal path the browser requests. The same relative URL
  # can point elsewhere under another document base or stylesheet directory.
  def resolve(_index, nil, ref), do: {ref, :unverified}
  def resolve(_index, _base, ""), do: {"", :missing}

  def resolve(index, base, ref) do
    case URI.merge(base, ref) do
      %URI{scheme: scheme, host: host} = url when scheme in ["http", "https"] and is_binary(host) ->
        host = String.downcase(host)

        cond do
          host == hd(index.hosts) -> {url.path || "/", follow(index, url, [])}
          host in index.hosts -> {"//" <> host <> (url.path || "/"), follow(index, url, [])}
          true -> {URI.to_string(url), :external}
        end

      _other ->
        {ref, :external}
    end
  rescue
    ArgumentError -> {ref, :unverified}
  end

  defp follow(index, uri, visited) do
    parts = String.split(uri.path || "/", "/", trim: true)
    segments = Enum.map(parts, &URI.decode/1)
    path = "/" <> Enum.join(segments, "/")

    cond do
      path in visited -> :loop
      length(visited) >= 20 -> :unverified
      not String.valid?(path) -> :unverified
      true -> lookup(index, uri, segments, [path | visited])
    end
  end

  defp lookup(%{dynamic: _}, _uri, segments, _visited), do: Brando.Impact.Resources.lookup(segments)

  defp lookup(index, uri, segments, visited) do
    case BuildPath.relative(segments) do
      {:ok, file} ->
        exists? = MapSet.member?(index.files, file)
        dynamic? = index.local? and LocalDelivery.dynamic_path?(%Plug.Conn{host: uri.host, path_info: segments})

        cond do
          dynamic? and not exists? -> :unverified
          segments == ["health"] and index.local? -> :unverified
          true -> dispatch(RedirectList.lookup(index.rules, segments, index.site), exists?, file, {index, uri, visited})
        end

      :error ->
        :unverified
    end
  end

  defp dispatch({false, _, _}, true, file, _context), do: {:file, file}
  defp dispatch(nil, true, file, _context), do: {:file, file}
  defp dispatch(nil, false, _file, _context), do: :missing
  defp dispatch({_, 410, _}, _, _file, _context), do: :gone

  defp dispatch({_, _, target}, _, _file, {index, uri, visited}) do
    next = URI.merge(uri, target)

    if is_binary(next.host) and String.downcase(next.host) in index.hosts,
      do: follow(index, next, visited),
      else: :unverified
  end
end
