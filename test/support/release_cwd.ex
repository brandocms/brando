defmodule Brando.Test.ReleaseCwd do
  @moduledoc """
  A current directory like a release's deployed with Florist: it holds a
  `media` symbolic link to a shared media directory outside it.

  The current directory is the VM's, not the test's: a test using it must
  not be async, and should stay in it only for the call that needs it.
  """

  @doc "Makes the release directory under `root`, with its `media` link, and returns it."
  @spec make!(String.t()) :: String.t()
  def make!(root) do
    release = Path.join(root, "release-cwd")
    shared_media = Path.join(root, "shared-media")
    File.mkdir_p!(Path.join(shared_media, "images"))
    File.mkdir_p!(release)
    File.ln_s!(shared_media, Path.join(release, "media"))
    release
  end

  @doc "Runs `fun` with `dir` as the current directory, and restores the previous one."
  @spec within(String.t(), (-> result)) :: result when result: term()
  def within(dir, fun) do
    previous = File.cwd!()
    File.cd!(dir)

    try do
      fun.()
    after
      File.cd!(previous)
    end
  end
end
