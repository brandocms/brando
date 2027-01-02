defmodule Brando.Worker.TranslationSync do
  @moduledoc """
  Computes pending versions for the synchronized targets of a translation
  group after its source was saved (`Brando.Translations.sync_group/2`), or
  for one target after it was saved (`Brando.Translations.resync_target/2`).
  After an independent translation is saved, it copies the galleries it
  shares with another version (`Brando.Translations.split_member_shared_galleries/1`).

  Whoever has one of the translations open gets the new version at once
  (`Brando.EditSession.version_computed/2`). That takes a while in a long translation, and
  here nobody waits for it.
  """
  use Oban.Worker, queue: :default, max_attempts: 3

  alias Brando.EditSession
  alias Brando.Tenant.Job, as: TenantJob
  alias Brando.Translations

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"split_galleries" => member_id}} = job) do
    TenantJob.run(job, fn ->
      case Translations.split_member_shared_galleries(member_id) do
        {:ok, _copies} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  # An edit session that couldn't be put on its version. What was computed stays.
  def perform(%Oban.Job{args: %{"tell" => group_id, "member_id" => member_id}} = job),
    do: TenantJob.run(job, fn -> if tell(group_id, member_id) == [], do: :ok, else: {:error, :not_told} end)

  def perform(%Oban.Job{args: %{"group_id" => group_id, "member_id" => member_id}} = job) do
    TenantJob.run(job, fn ->
      case Translations.resync_target(group_id, member_id) do
        {:ok, _} -> computed(group_id, member_id)
        # The source was deleted since the save, and its group with it
        {:error, :group_not_found} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  def perform(%Oban.Job{args: %{"group_id" => group_id} = args} = job) do
    TenantJob.run(job, fn ->
      case Translations.sync_group(group_id, minor: Map.get(args, "minor", false)) do
        {:ok, _} -> computed(group_id, nil)
        # The source was deleted since the save; there is nothing to sync from.
        {:error, :source_not_found} -> {:cancel, :source_not_found}
        # The group is gone since the save; its entries have nothing to follow.
        {:error, :group_not_found} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  # Each that failed is told again by itself
  defp computed(group_id, member_id) do
    for id <- tell(group_id, member_id),
        do: %{"tell" => group_id, "member_id" => id} |> TenantJob.attach() |> new(schedule_in: 5) |> Oban.insert!()

    :ok
  end

  # Of one member, or of all: gives those whose session isn't on the version. Listings show
  # each language's open work (`Brando.Translations.listing_status/2`).
  defp tell(group_id, member_id) do
    if schema = Translations.group_schema(group_id) do
      failed =
        for %{role: :target, synchronized: true, entry_id: id} = member <- Translations.list_members(group_id),
            member_id in [nil, member.id],
            version <- [Translations.current_pending_for_member(member.id)],
            EditSession.version_computed(struct(schema, id: id), version && version.id) != :ok,
            do: member.id

      BrandoAdmin.LiveView.Listing.update_list_entries(schema)
      failed
    else
      []
    end
  end
end
