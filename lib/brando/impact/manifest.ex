defmodule Brando.Impact.Manifest do
  @moduledoc """
  A private, in-memory index of one static build. Scan HTML once and stream
  each referenced asset once, even if it appears on every page. All paths
  read from disk come from a walk of the site's own regular files.
  """
  alias Brando.Impact.Links
  alias Brando.Impact.Page
  alias Brando.SSG.BuildPath
  alias Brando.SSG.PreviewRewrite
  alias Brando.SSG.RedirectList

  def read(site, build, files, progress) do
    {index, redirects} = index(site, build, files)
    pages = files |> Enum.filter(&(&1 in ["404.html", "robots.txt"] or page?(&1))) |> Enum.sort()
    total = length(pages)

    {entries, _cache} =
      pages
      |> Enum.with_index(1)
      |> Enum.map_reduce(%{}, fn {file, n}, cache ->
        if rem(n, 25) == 0 or n == total, do: progress.(build.version, n, total)
        page(index, file, cache)
      end)

    %{index: index, pages: Map.new(entries), redirects: redirects, checks: redirect_checks(index, redirects)}
  end

  def index(site, build, files) do
    root = build.build_path
    redirects = redirect_list(root, files)

    index = %{
      site: site,
      root: root,
      hosts: hosts(site, build),
      local?: build.deploy_config["strategy"] == "local",
      files: MapSet.delete(files, Brando.SSG.redirects_file()),
      rules: RedirectList.compile(redirects)
    }

    {index, redirects}
  end

  defp hosts(site, build) do
    live = Enum.find(site.environments, & &1.live)
    cdn = URI.parse(build.deploy_config["cdn_url"] || "")
    domains = [live && live.domain, build.environment && build.environment.domain, cdn.host]

    case Enum.reject(domains, &(&1 in [nil, ""])) do
      [] -> [Brando.endpoint().host()]
      hosts -> hosts |> Enum.map(&String.downcase/1) |> Enum.uniq()
    end
  end

  def page?(file) do
    file != "404.html" and not String.starts_with?(file, ["media/", "assets/"]) and
      Path.extname(file) in [".html", ".htm"]
  end

  def url("index.html"), do: "/"
  def url(file), do: "/" <> (file |> String.replace_suffix("/index.html", "") |> URI.encode(&path_char?/1))

  def review_path(url) do
    case String.trim_trailing(URI.decode(url), "/") do
      "" -> "/"
      path -> URI.encode(path, &path_char?/1)
    end
  end

  defp path_char?(char), do: char == ?/ or URI.char_unreserved?(char)

  defp page(index, file, cache) do
    path = url(file)
    page = load(index.root, file)
    base = Links.base(index, path, page.base)
    refs = for {kind, ref} <- page.refs, do: reference(index, base, kind, ref)
    checks = Enum.flat_map(refs, &reference_check/1) ++ page_checks(index, base, page.checks)
    {digests, checks, cache} = assets(index, asset_files(refs), %{}, checks, cache)

    layers = Map.new(page.layers, fn {key, lines} -> {key, Page.fingerprint(lines)} end)
    refs = layers.assets
    layers = Map.put(layers, :assets, Page.fingerprint({refs, digests}))

    entry = %{
      file: file,
      layers: layers,
      html: Page.fingerprint(page.document),
      checks: checks,
      alternates: page.alternates,
      refs: refs,
      assets: digests
    }

    {{path, entry}, cache}
  end

  defp page_checks(index, base, checks) do
    Enum.map(checks, fn
      {:alt, src} when is_binary(src) ->
        {target, _result} = Links.resolve(index, base, String.trim(src))
        {:alt, target}

      check ->
        check
    end)
  end

  def load(root, file) do
    contents = root |> checked_path!(file) |> File.read!()

    case file do
      "robots.txt" ->
        %{
          document: contents,
          layers: %{text: [contents], assets: []},
          base: nil,
          refs: [],
          checks: [],
          alternates: MapSet.new()
        }

      "404.html" ->
        # The error page can intentionally lack a canonical or disallow indexing.
        page = Page.analyze(contents)
        refs = Enum.reject(page.refs, fn {kind, _} -> kind in [:canonical, :alternate] end)
        %{page | checks: [], refs: refs, alternates: MapSet.new()}

      _ ->
        Page.analyze(contents)
    end
  end

  def checked_path!(root, file) do
    if BuildPath.relative(Path.split(file)) == {:ok, file} and BuildPath.regular_file?(root, file) do
      Path.join(root, file)
    else
      raise File.Error, reason: :enoent, action: "read", path: file
    end
  end

  defp asset_files(refs) do
    for {kind, _, {:file, file}} <- refs, kind == :asset or (kind == :link and not page?(file)), do: file
  end

  # A shared stylesheet can itself be unchanged while a font or image it
  # names is replaced. Cache its dependencies and visit each file once per
  # page, including in a cycle of stylesheets.
  defp assets(_index, [], seen, checks, cache), do: {seen, checks, cache}

  defp assets(index, [file | rest], seen, checks, cache) when is_map_key(seen, file),
    do: assets(index, rest, seen, checks, cache)

  defp assets(index, [file | rest], seen, checks, cache) do
    {hash, files, issues} = entry = Map.get_lazy(cache, file, fn -> asset(index, file) end)
    assets(index, files ++ rest, Map.put(seen, file, hash), issues ++ checks, Map.put(cache, file, entry))
  end

  defp asset(index, file) do
    path = checked_path!(index.root, file)

    if Path.extname(file) == ".css" do
      css = File.read!(path)
      base = Links.base(index, url(file), nil)
      refs = for ref <- PreviewRewrite.css_urls(css), do: reference(index, base, :asset, ref)
      {:crypto.hash(:sha256, css), asset_files(refs), Enum.flat_map(refs, &reference_check/1)}
    else
      hash =
        path
        |> File.stream!(64 * 1024)
        |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
        |> :crypto.hash_final()

      {hash, [], []}
    end
  end

  defp redirect_list(root, files) do
    name = Brando.SSG.redirects_file()
    if MapSet.member?(files, name), do: root |> checked_path!(name) |> File.read!() |> Jason.decode!(), else: %{}
  end

  defp redirect_checks(index, list) do
    for %{"source" => "/" <> _ = path, "status" => code} <- Map.get(list, "redirects", []),
        code != 410,
        not String.contains?(path, ":"),
        {kind, target} <- reference_check(reference(index, Links.base(index, "/", nil), :redirect, path)),
        do: {path, kind, target}
  end

  defp reference(index, base, kind, ref) do
    {target, result} = Links.resolve(index, base, ref)
    {kind, target, result}
  end

  defp reference_check({_, ref, :loop}), do: [{:loop, ref}]
  defp reference_check({_, ref, :unverified}), do: [{:unverified, ref}]
  defp reference_check({kind, ref, state}) when state in [:missing, :gone], do: [{kind, ref}]
  defp reference_check(_), do: []
end
