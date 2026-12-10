defmodule Brando.Test.SourceFiles do
  @moduledoc """
  The repository's source files, read once per test run.

  Several async modules scan the sources: for unknown icon names, a dead
  attribute, events without a class, names the agent docs give. Each listing
  and each read is a round trip through the file server and a dirty I/O
  scheduler, and while the partitions keep every core busy each round trip
  waits for a time slice: one module's few thousand of them took a test past
  its 60 s (#4221). They share this one read instead.

  The read runs in a module's `setup_all` (`load/1`), which ExUnit's 60 s per
  test does not cover: the tests then scan what is in memory.

  The read lasts as long as the VM. A later round of `--repeat-until-failure`
  scans what the first round read, as it runs the code the first round
  compiled.
  """

  @root Path.expand("../..", __DIR__)
  @roots ~w(lib priv/templates assets/src e2e/lib)
  @extensions ~w(.ex .exs .eex .heex .js .svelte)

  @doc """
  `{path, contents}` for every file under one of `roots` whose extension is one
  of `extensions` (`".ex"`), path relative to the repository root, as
  `Path.wildcard("lib/**/*.ex")` finds them: hidden files and directories left
  out. The roots are among #{Enum.map_join(@roots, ", ", &"`#{&1}`")}.
  """
  @spec files([String.t()], [String.t()]) :: [{String.t(), String.t()}]
  def files(roots, extensions) do
    # Anything else would find no files, and a scan of no files passes
    unread = (roots -- @roots) ++ (extensions -- @extensions)
    if unread != [], do: raise(ArgumentError, "#{inspect(unread)} not read: add to @roots or @extensions")

    for {path, contents} <- snapshot(),
        Path.extname(path) in extensions,
        Enum.any?(roots, &String.starts_with?(path, &1 <> "/")),
        do: {path, contents}
  end

  @doc """
  Reads the files unless an earlier module of this run has, and waits for a
  read in progress, for a scanning module's
  `setup_all {Brando.Test.SourceFiles, :load}`. If the reading module dies, the
  lock goes with it and the next one waiting reads.
  """
  @spec load(map()) :: :ok
  def load(_context) do
    snapshot()
    :ok
  end

  defp snapshot do
    with nil <- :persistent_term.get(__MODULE__, nil) do
      # One module reads, those that ask meanwhile wait for its read
      :global.trans({__MODULE__, self()}, fn -> :persistent_term.get(__MODULE__, nil) || read_files() end, [node()])
    end
  end

  defp read_files do
    files =
      for root <- @roots,
          path <-
            Path.wildcard(
              Path.join([@root, root, "**/*.{#{Enum.map_join(@extensions, ",", &String.trim_leading(&1, "."))}}"])
            ),
          do: {Path.relative_to(path, @root), File.read!(path)}

    :persistent_term.put(__MODULE__, files)
    files
  end
end
