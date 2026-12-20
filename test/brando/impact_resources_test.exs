defmodule Brando.Impact.ResourcesTest do
  # Not async: sets the installation's media root.
  use ExUnit.Case, async: false

  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.Impact.{Photos, Resources, Visual}

  @tag :tmp_dir
  test "cloned pages share photo identities but authorize their own image requests", %{tmp_dir: root} do
    put_test_env(:media_path, root)
    File.write!(Path.join(root, "logo.jpg"), "logo")
    File.write!(Path.join(root, "cover.jpg"), "cover")

    html = """
    <img src="/media/logo.jpg">
    <img srcset="/media/logo.jpg 400w, /media/cover.jpg 1600w">
    <video poster="/media/logo.jpg"></video>
    <div style="background-image:url(/media/cover.jpg)"></div>
    """

    photos = Photos.new(URI.parse("https://admin.test"), %{id: 1})
    records = [{Brando.Pages.Page, 2}]
    {live, photos} = Visual.preview(html, "/", Resources.index({1, 10}, records), photos)
    {staging, _} = Visual.preview(html, "/", Resources.index({1, 11}, records), photos)

    assert [logo, logo, cover, logo, cover] = photo_ids(live)
    refute logo == cover
    assert photo_ids(live) == photo_ids(staging)
    assert MapSet.disjoint?(photo_urls(live), photo_urls(staging))
    refute live.html =~ root
  end

  @tag :tmp_dir
  test "a photo number cannot replace or modify the signed URL", %{tmp_dir: root} do
    put_test_env(:media_path, root)
    path = Path.join(root, "logo.jpg")
    File.write!(path, "logo")
    user = %{id: 7}
    photos = Photos.new(URI.parse("https://admin.test"), user)
    {url, _} = Resources.url(photos, {:classic, []}, "media/logo.jpg")
    token = Path.basename(url)

    assert {:ok, ^path} = Photos.resolve(token, user, nil)
    assert :error = Photos.resolve(token, %{id: 8}, nil)
    assert :error = Photos.resolve(String.replace_prefix(token, "d-", "d-1"), user, nil)
    assert :error = Photos.resolve("d-0", user, nil)
  end

  defp photo_ids(frame) do
    for [_, id] <- Regex.scan(~r|/review-image/d-(\d+)\.|, frame.html), do: id
  end

  defp photo_urls(frame) do
    MapSet.new(Regex.scan(~r|/review-image/d-[\w.-]+|, frame.html))
  end
end
