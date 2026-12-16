defmodule Brando.Impact do
  @moduledoc """
  Review a ready static build against the same site's deployed build, or
  against an empty site on first publication. Read only retained artifacts.
  Findings are compared independently of page changes: a link on an unchanged
  page can break when its destination disappears.
  """
  alias Brando.HTML.Tree
  alias Brando.Impact.Links
  alias Brando.Impact.Manifest
  alias Brando.Sites.Site
  alias Brando.SSG.Build
  alias Brando.SSG.BuildPath

  @empty %{pages: %{}, checks: [], redirects: %{}}
  @layers [:text, :metadata, :links, :assets, :structure]

  def compare(site, baseline, candidate, progress \\ fn _, _, _ -> :ok end) do
    with true <- reviewable?(site, baseline, candidate),
         {:ok, before} <- manifest(site, baseline, progress),
         {:ok, proposed} <- manifest(site, candidate, progress) do
      {:ok, report(before, proposed)}
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _error in [File.Error, Jason.DecodeError] -> {:error, :unavailable}
  end

  defp manifest(_site, nil, _progress), do: {:ok, @empty}

  defp manifest(site, build, progress) do
    with {:ok, files} <- BuildPath.retained_files(site, build) do
      {:ok, Manifest.read(site, build, files, progress)}
    end
  end

  def reviewable?(%Site{id: id, delivery_mode: :static, status: :active}, baseline, %Build{site_id: id, status: :ready}) do
    is_nil(baseline) or match?(%Build{site_id: ^id, status: :deployed}, baseline)
  end

  def reviewable?(_site, _baseline, _candidate), do: false

  defp report(before, proposed) do
    paths = Map.keys(before.pages) |> Enum.concat(Map.keys(proposed.pages)) |> Enum.uniq() |> Enum.sort()
    pages = Enum.flat_map(paths, &change(&1, before.pages[&1], proposed.pages[&1]))
    previous = before |> checks() |> Enum.reject(&unverified?/1) |> MapSet.new()
    {unchecked, findings} = proposed |> checks() |> Enum.split_with(&unverified?/1)
    current = MapSet.new(findings)
    unknown = MapSet.new(unchecked, fn {path, _, target} -> {path, target} end)

    resolved =
      for {path, kind, target} = issue <- MapSet.difference(previous, current),
          kind not in [:link, :asset, :alternate, :canonical, :redirect, :loop] or
            not MapSet.member?(unknown, {path, target}),
          do: issue

    regressions =
      for {path, page} <- before.pages,
          Manifest.page?(page.file),
          issue <- regressions(path, page, proposed.pages[path], proposed.index),
          do: issue

    %{
      checked: Enum.count(proposed.pages, fn {_, page} -> Manifest.page?(page.file) end),
      pages: pages,
      shared: shared_changes(pages),
      counts: Enum.frequencies_by(pages, & &1.state),
      redirects: redirect_changes(before.redirects, proposed.redirects),
      findings: %{
        introduced: MapSet.difference(current, previous) |> Enum.concat(regressions) |> group(),
        existing: MapSet.intersection(current, previous) |> group(),
        resolved: group(resolved),
        unverified: group(unchecked)
      }
    }
  end

  # Keep the page indexes as well as the paths so the first and last page
  # of a shared change can be opened even beyond the current page limit.
  defp shared_changes(pages) do
    pages
    |> Enum.with_index()
    |> Enum.flat_map(fn {row, index} ->
      for file <- row.dependencies, do: {file, {row.path, index}}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.filter(fn {_, affected} -> length(affected) > 1 end)
    |> Enum.sort_by(fn {file, affected} -> {-length(affected), file} end)
  end

  defp unverified?({_, kind, _}), do: kind == :unverified

  defp checks(manifest) do
    manifest.checks ++
      for {path, page} <- manifest.pages, {kind, ref} <- page.checks, do: {path, kind, ref}
  end

  defp group(checks) do
    checks
    |> Enum.group_by(fn {_, kind, ref} -> {kind, ref} end, &elem(&1, 0))
    |> Enum.map(fn {{kind, ref}, paths} -> %{kind: kind, target: ref, paths: Enum.sort(Enum.uniq(paths))} end)
    |> Enum.sort_by(&{&1.kind, &1.target})
  end

  defp regressions(path, _before, nil, index) do
    case Links.resolve(index, Links.base(index, "/", nil), path) do
      {_, :missing} -> [{path, :removed, nil}]
      {_, :loop} -> [{path, :loop, path}]
      _other -> []
    end
  end

  defp regressions(path, before, proposed, _index) do
    for lang <- MapSet.difference(before.alternates, proposed.alternates), do: {path, :language, lang}
  end

  defp change(path, nil, page), do: [row(path, :added, nil, page, @layers)]
  defp change(path, page, nil), do: [row(path, :removed, page, nil, @layers)]

  defp change(path, before, proposed) do
    layers = Enum.filter(@layers, &(before.layers[&1] != proposed.layers[&1]))

    cond do
      layers != [] -> [row(path, :modified, before, proposed, layers)]
      before.html != proposed.html -> [row(path, :modified, before, proposed, [:markup])]
      true -> []
    end
  end

  defp row(path, state, before, proposed, layers) do
    %{
      path: path,
      state: state,
      layers: layers,
      before: before && before.file,
      proposed: proposed && proposed.file,
      replaced: replacements(before, proposed),
      dependencies: changed_dependencies(before, proposed),
      files: file_changes(before, proposed, layers)
    }
  end

  # Same references, different files available. The textual URL diff alone
  # would be empty, for instance when an image was deleted from media.
  defp file_changes(%{assets: old, refs: refs}, %{assets: new, refs: refs}, layers) do
    if :assets in layers do
      before = Map.keys(old) |> Enum.sort()
      proposed = Map.keys(new) |> Enum.sort()
      if before != proposed, do: {before, proposed}
    end
  end

  defp file_changes(_, _, _), do: nil

  defp changed_dependencies(%{assets: old}, %{assets: new}) do
    for file <- Enum.uniq(Map.keys(old) ++ Map.keys(new)), old[file] != new[file], do: "/" <> file
  end

  defp changed_dependencies(nil, proposed), do: changed_dependencies(%{assets: %{}}, proposed)
  defp changed_dependencies(before, nil), do: changed_dependencies(before, %{assets: %{}})

  defp replacements(%{assets: old}, %{assets: new}) do
    for {file, hash} <- old, Map.has_key?(new, file), new[file] != hash, do: "/" <> file
  end

  defp replacements(_, _), do: []

  defp redirect_changes(before, proposed) do
    old = redirect_lines(before)
    new = redirect_lines(proposed)
    if old != new, do: {old, new}
  end

  defp redirect_lines(list) do
    settings = for key <- ~w(default_language languages), value = list[key], do: Enum.join([key | List.wrap(value)], " ")

    settings ++
      Enum.map(Map.get(list, "redirects", []), fn rule ->
        [rule["language"], redirect_source(rule), rule["status"], rule["target"]]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" ")
      end)
  end

  # Listed paths are compiled to regexes. A custom rule already stores what the editor typed.
  defp redirect_source(%{"kind" => "listed", "source" => path}) when is_binary(path), do: path
  defp redirect_source(rule), do: rule["pattern"]

  @doc "Read a row returned by compare/4, never a path from the browser."
  def details(site, baseline, candidate, row) do
    with true <- reviewable?(site, baseline, candidate),
         true <- BuildPath.retained_directory?(site, candidate),
         true <- is_nil(baseline) or BuildPath.retained_directory?(site, baseline) do
      old = layers(baseline, row.before, row.layers)
      new = layers(candidate, row.proposed, row.layers)

      changes =
        for(
          layer <- row.layers,
          Map.get(old, layer, "") != Map.get(new, layer, ""),
          do: {layer, old[layer] || [], new[layer] || []}
        )

      {:ok, file_diff(row.files) ++ changes}
    else
      false -> {:error, :unavailable}
    end
  rescue
    _error in File.Error -> {:error, :unavailable}
  end

  defp file_diff(nil), do: []
  defp file_diff({before, proposed}), do: [{:assets, Enum.join(before, "\n"), Enum.join(proposed, "\n")}]

  defp layers(_build, nil, _layers), do: %{}

  defp layers(build, file, [:markup]) do
    page = Manifest.load(build.build_path, file)
    %{markup: page.document |> Tree.to_html() |> String.replace("><", ">\n<")}
  end

  defp layers(build, file, _layers) do
    page = Manifest.load(build.build_path, file)
    Map.new(page.layers, fn {key, lines} -> {key, Enum.join(lines, "\n")} end)
  end
end
