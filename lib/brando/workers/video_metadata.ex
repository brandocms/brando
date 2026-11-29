defmodule Brando.Worker.VideoMetadata do
  @moduledoc """
  Looks up one video's thumbnail, title, duration and size at its source and
  fills in what the video lacks (see `Brando.Videos.fetch_metadata/2`).

  A source that cannot be read, or a video that is gone, is not retried.

  One job per video: another insert while one is waiting, retrying or
  running joins it (`unique` with `states: :incomplete`). A job left
  `executing` by a node that went down blocks new ones until `Oban.Lifeline`
  rescues it, after an hour in Brando's Oban config. An application whose
  `config :brando, Oban` has `lifeline: false` or `plugins: false` runs no
  Lifeline, and such a video is never looked up again.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [keys: [:tenant_prefix, :video_id], states: :incomplete, period: :infinity]

  alias Brando.Tenant.Job, as: TenantJob
  alias Brando.Videos.Video

  @refused [:private_address, :https_required, :scheme_not_allowed, :credentials_in_url, :invalid_url]

  @impl Oban.Worker
  def perform(%Oban.Job{} = job), do: TenantJob.run(job, fn -> perform_tenant(job) end)

  defp perform_tenant(%Oban.Job{args: %{"video_id" => video_id, "user_id" => user_id}}) do
    with %Video{deleted_at: nil} = video <- Brando.Repo.get(Video, video_id),
         %Brando.Users.User{} = user <- Brando.Repo.get(Brando.Users.User, user_id) do
      case Brando.Videos.fetch_metadata(video, user) do
        {:ok, _} -> :ok
        {:error, :unsupported} -> {:cancel, :unsupported}
        # A redirect is not followed, and the address is refused (URLGuard):
        # trying again won't change either
        {:error, {:http, status}} when status in 300..499 -> {:cancel, {:http, status}}
        {:error, reason} when reason in @refused -> {:cancel, reason}
        {:error, %Req.TransportError{reason: :body_too_large}} -> {:cancel, :body_too_large}
        {:error, reason} -> {:error, reason}
      end
    else
      _ -> {:cancel, :gone}
    end
  end
end
