defmodule Mix.Tasks.Brando.Translations.Resync do
  @shortdoc "Compute the pending version of every synchronized translation again"

  @moduledoc """
  Queues the sync of every synchronized translation, as a save of its source
  does, so each gets a pending version computed by the Brando it runs on.

      mix brando.translations.resync

  Run it after an upgrade that changes what a sync takes, such as links to
  entries in rich text following the translation's language: translations
  made before it get a pending version with those changes, listed in their
  work list. Nothing is written to an entry; each change reaches a
  translation when it is next saved.

  A translation's pending version that an editor has open is replaced, as a
  save of its source replaces it: the form says so, and the editor loads the
  new one. With tenancy on, it covers every environment of every active site.
  The syncs wait for the running application's Oban queue: the task's own
  VM runs no jobs. Running it again queues the syncs again and changes
  nothing else.

  In a release: `bin/my_app rpc "Brando.Translations.queue_syncs()"`.

  It asks nothing, so `--yes` (or `--force`) is accepted and ignored.
  """
  use Mix.Task

  @switches [yes: :boolean, force: :boolean]

  @spec run(any) :: no_return
  def run(args) do
    Mix.Brando.parse_options!("brando.translations.resync", args, @switches, aliases: [y: :yes])

    Mix.Brando.start_quietly()

    for {prefix, count} <- Brando.Translations.queue_syncs() do
      where = if prefix, do: "[#{prefix}] ", else: ""
      Mix.shell().info("#{where}#{count} translation group(s) queued")
    end

    Mix.shell().info([:green, "\n==> Done. The syncs run in the application's Oban queue.\n"])
  end
end
