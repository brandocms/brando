defmodule Brando.SSG.DeliverySetup do
  @moduledoc """
  How far a static site's delivery is set up, from what is stored and
  without touching the network: for the delivery setup screen, the Sites
  screen's Delivery section and the Publishing screen's notice. It names no
  target, host or path, so it answers for anyone who sees the site's
  publishing; the details are for those who may configure it
  (`Brando.SSG.Builds.can_configure?/2`), from `Brando.SSG.SSH` and
  `Brando.SSG.TargetReview`.

  Rsync has five steps, each judged by itself:

    1. `:target`: rsync and a target saved, which the site may still use
       (`Brando.Sites.DeployConfig.allowed_target?/3`);
    2. `:key`: the site has a key that can be read, where it may be kept;
    3. `:host_key`: host keys are accepted for the target's host and port,
       and no test has found others since;
    4. `:connection`: the last connection test succeeded for the target,
       port, key and host keys the site has now (`Brando.SSG.SSH.connection/1`).
       A site no test or key change has left a record for, as one set up
       before tests were kept, counts as connected while its target is
       reviewed;
    5. `:review`: the target is reviewed.

  The first step not done is `:current`, any other not done `:waiting`, so
  a rotated key opens step 4 while step 5 stays done.

  Other strategies have no steps: S3 is set up with an allowed target
  saved, serving the build from the installation while the installation
  allows it. A site with no strategy, or one deploys refuse
  (`:cloudflare_pages`), is not set up.
  """

  alias Brando.Sites.DeployConfig
  alias Brando.Sites.Site
  alias Brando.SSG.DeployFiles
  alias Brando.SSG.SSH
  alias Brando.SSG.TargetReview

  @steps [:target, :key, :host_key, :connection, :review]

  @type step :: :target | :key | :host_key | :connection | :review

  @typedoc """
  The site's setup: its strategy, the steps with their states (none for a
  strategy other than rsync), how many are done, what is missing first
  (a step, `:strategy` with none chosen, `:unavailable` for a strategy
  deploys refuse, nil when set up), and how many top-level entries Brando
  did not put there a deploy found on a reviewed rsync target.
  """
  @type t :: %{
          strategy: atom() | nil,
          steps: [{step(), :done | :current | :waiting}],
          done: non_neg_integer(),
          next: step() | :strategy | :unavailable | nil,
          unknown: non_neg_integer()
        }

  @doc "The steps of an rsync setup, in order."
  @spec steps() :: [step()]
  def steps, do: @steps

  @doc "How far `site`'s delivery is set up (`t:t/0`), from the site as given."
  @spec status(Site.t()) :: t()
  def status(%Site{deploy_config: %DeployConfig{strategy: :rsync}} = site) do
    review = TargetReview.summary(site)
    stored = %{review: review, connection: SSH.connection(site)}
    done = Map.new(@steps, &{&1, done?(&1, site, stored)})
    next = Enum.find(@steps, &(not done[&1]))

    steps =
      for step <- @steps do
        cond do
          done[step] -> {step, :done}
          step == next -> {step, :current}
          true -> {step, :waiting}
        end
      end

    %{
      strategy: :rsync,
      steps: steps,
      done: Enum.count(@steps, &done[&1]),
      next: next,
      unknown: (review && review.unknown) || 0
    }
  end

  def status(%Site{} = site) do
    strategy = site.deploy_config && site.deploy_config.strategy
    %{strategy: strategy, steps: [], done: 0, next: missing(strategy, site), unknown: 0}
  end

  @doc "Whether `site`'s deploys are set up: nothing is missing."
  @spec set_up?(t()) :: boolean()
  def set_up?(%{next: next}), do: is_nil(next)

  defp done?(:target, %{deploy_config: config} = site, _stored),
    do: DeployConfig.allowed_target?(:rsync, config.target, site)

  defp done?(:key, site, _stored),
    do: DeployFiles.check_location(site) == :ok and match?({:ok, _key}, SSH.public_key(site))

  defp done?(:host_key, %{deploy_config: %{target: target, port: port}} = site, stored) do
    DeployConfig.rsync_host(target) != nil and SSH.accepted_keys(site, target, port || 22) != [] and
      stored.connection != :host_keys_changed
  end

  defp done?(:connection, _site, %{connection: {:connected, _at}}), do: true
  defp done?(:connection, _site, %{connection: :none, review: review}), do: match?(%{reviewed: true}, review)
  defp done?(:connection, _site, _stored), do: false

  defp done?(:review, _site, %{review: review}), do: match?(%{reviewed: true}, review)

  defp missing(nil, _site), do: :strategy

  defp missing(:local, _site), do: if(DeployConfig.local_delivery_allowed?(), do: nil, else: :unavailable)

  defp missing(:s3, %{deploy_config: config} = site),
    do: if(DeployConfig.allowed_target?(:s3, config.target, site), do: nil, else: :target)

  defp missing(_unsupported, _site), do: :unavailable
end
