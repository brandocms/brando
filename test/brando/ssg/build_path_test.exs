defmodule Brando.SSG.BuildPathTest do
  # Not async: a test here changes the VM's current directory
  use ExUnit.Case, async: false

  alias Brando.SSG.BuildPath
  alias Brando.Test.ReleaseCwd

  doctest BuildPath

  setup do
    root = Path.join(System.tmp_dir!(), "brando-build-path-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  test "a path is the build's whatever the current directory holds under its name", %{root: root} do
    release = ReleaseCwd.make!(root)

    assert ReleaseCwd.within(release, fn -> BuildPath.relative(~w(media images a.jpg)) end) ==
             {:ok, "media/images/a.jpg"}

    assert ReleaseCwd.within(release, fn -> BuildPath.relative(["media"]) end) == {:ok, "media/index.html"}

    assert ReleaseCwd.within(release, fn -> BuildPath.relative_encoded(~w(media images a%20b.jpg)) end) ==
             {:ok, "media/images/a b.jpg"}
  end

  test "refuses a segment that is empty, a dot or two, or holds a slash, a backslash or a NUL" do
    for segments <- [
          [".."],
          ["..", "etc", "passwd"],
          ["assets", "..", "..", "etc"],
          ["."],
          [""],
          ["assets", "", "app.js"],
          ["a/b.js"],
          ["..\\secret.txt"],
          ["a" <> <<0>> <> ".js"],
          [:atom]
        ] do
      assert BuildPath.relative(segments) == :error, inspect(segments)
    end

    assert BuildPath.relative_encoded(["%2E%2E", "etc"]) == :error
    assert BuildPath.relative_encoded(["a%2Fb.js"]) == :error
    assert BuildPath.relative_encoded(["a%5Cb.js"]) == :error
    assert BuildPath.relative_encoded(["a%00b.js"]) == :error
  end

  test "a file reached through a symbolic link is no file of the build", %{root: root} do
    build = Path.join(root, "build")
    outside = Path.join(root, "outside")
    File.mkdir_p!(Path.join(build, "media/images"))
    File.mkdir_p!(outside)
    File.write!(Path.join(build, "media/images/a.jpg"), "a")
    File.write!(Path.join(outside, "secret.txt"), "secret")
    File.ln_s!(Path.join(outside, "secret.txt"), Path.join(build, "linked.txt"))
    File.ln_s!(outside, Path.join(build, "linked"))

    assert BuildPath.regular_file?(build, "media/images/a.jpg")
    refute BuildPath.regular_file?(build, "linked.txt")
    refute BuildPath.regular_file?(build, "linked/secret.txt")
    refute BuildPath.regular_file?(build, "media/images")
    refute BuildPath.regular_file?(build, "missing.txt")
  end
end
