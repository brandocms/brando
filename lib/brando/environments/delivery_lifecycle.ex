defmodule Brando.Environments.DeliveryLifecycle do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Brando.Activity
  alias Brando.Notifications.Route
  alias Brando.Notifications.Routing
  alias Brando.Repo
  alias Brando.Tenant
  alias Brando.Webhooks
  alias Brando.Webhooks.Webhook

  require Logger

  @batch_size 500

  def after_environment_copy(schema, delivery, prefix, actor) do
    if table?(schema, prefix), do: pause_copied(schema, delivery, prefix, actor), else: :ok
  end

  def after_going_live(schema, prefix, actor) do
    if table?(schema, prefix), do: resume_copied(schema, prefix, actor), else: 0
  end

  defp table?(schema, prefix) do
    name = ~s("#{prefix}".#{schema.__schema__(:source)})
    %{rows: [[table]]} = Repo.repo().query!("SELECT to_regclass($1)::text", [name])
    not is_nil(table)
  end

  defp pause_copied(schema, delivery, prefix, actor) do
    {_count, paused} =
      Repo.update_all(
        from(d in schema, where: d.active == true, select: d),
        [set: [active: false, paused_reason: :environment_copy, paused_at: DateTime.utc_now()]],
        prefix: prefix
      )

    Repo.delete_all(delivery, prefix: prefix)
    record_lifecycle(prefix, paused, actor, "paused", "environment_copy")
    :ok
  rescue
    error ->
      log_failure(schema, "pause", prefix, error)

      case schema do
        Webhook -> {:error, :webhooks_not_paused}
        Route -> {:error, :notification_routes_not_paused}
      end
  end

  defp resume_copied(schema, prefix, actor) do
    {count, resumed} =
      Repo.update_all(
        from(d in schema, where: d.active == false and d.paused_reason == :environment_copy, select: d),
        [set: [active: true, paused_reason: nil, paused_at: nil, failing_since: nil]],
        prefix: prefix
      )

    record_lifecycle(prefix, resumed, actor, "resumed", "went_live")
    count
  rescue
    error ->
      log_failure(schema, "resume", prefix, error)
      0
  end

  defp log_failure(Webhook, action, prefix, error) do
    Logger.error("[Brando.Webhooks] Could not #{action} the webhooks of #{prefix}: " <> Exception.message(error))
  end

  defp log_failure(Route, action, prefix, error) do
    Logger.error("[Brando.Notifications] Could not #{action} the routes of #{prefix}: " <> Exception.message(error))
  end

  # A database moved from another installation must not start sending when a copy goes live.
  defp active_or_copied(schema), do: from(d in schema, where: d.active == true or d.paused_reason == :environment_copy)

  def pause_active(schema, prefix, actor, named) do
    empty = %{count: 0, named: []}
    if table?(schema, prefix || "public"), do: pause_active_batches(schema, prefix, actor, named, empty), else: empty
  end

  defp pause_active_batches(schema, prefix, actor, named, acc) do
    batch =
      from(d in active_or_copied(schema), select: d.id, limit: @batch_size)
      |> Ecto.Query.put_query_prefix(prefix || "public")

    query = from(d in schema, where: d.id in subquery(batch))
    {count, paused} = pause_manually(query, prefix, actor)
    names = paused |> Enum.sort_by(& &1.id) |> Enum.map(&%{"id" => &1.id, "name" => &1.name})
    acc = %{count: acc.count + count, named: Enum.take(acc.named ++ names, named)}

    if count < @batch_size, do: acc, else: pause_active_batches(schema, prefix, actor, named, acc)
  end

  defp pause_manually(query, prefix, actor) do
    {count, paused} =
      Repo.update_all(
        from(d in query, select: d),
        [set: [active: false, paused_reason: :manual, paused_at: DateTime.utc_now()]],
        prefix: prefix || "public"
      )

    record_lifecycle(prefix, paused, actor, "paused", "manual")
    {count, paused}
  end

  def count_unreadable(schema, prefix), do: scan_unreadable(schema, prefix, &length/1)

  def pause_unreadable(schema, prefix, actor) do
    scan_unreadable(schema, prefix, fn rows -> Enum.count(rows, &pause_unreadable_one(prefix, &1, actor)) end)
  end

  defp scan_unreadable(schema, prefix, count_batch) do
    if table?(schema, prefix || "public") do
      scan_batches(credentials(schema), prefix, 0, 0, count_batch)
    else
      0
    end
  end

  defp scan_batches(query, prefix, after_id, total, count_batch) do
    batch = from(d in query, where: d.id > ^after_id, order_by: d.id, limit: @batch_size)

    case Repo.all(batch, prefix: prefix || "public") do
      [] ->
        total

      rows ->
        matched = rows |> Enum.filter(&unreadable?/1) |> count_batch.()
        scan_batches(query, prefix, List.last(rows).id, total + matched, count_batch)
    end
  end

  defp credentials(Webhook) do
    from(w in active_or_copied(Webhook),
      where: not is_nil(w.secret_ciphertext) and w.secret_ciphertext != "",
      select: struct(w, [:id, :secret_ciphertext])
    )
  end

  defp credentials(Route) do
    from(r in active_or_copied(Route), where: not is_nil(r.url_ciphertext), select: struct(r, [:id, :url_ciphertext]))
  end

  defp unreadable?(%Webhook{} = webhook), do: Webhooks.secret(webhook) == {:error, :secret_unreadable}
  defp unreadable?(%Route{} = route), do: Routing.url(route) == {:error, :url_unreadable}

  # Recheck both the stored value and the pause state in the UPDATE, after the scan.
  def pause_unreadable_one(prefix, row, actor) do
    {count, _rows} = pause_manually(same_credentials(row), prefix, actor)
    count == 1
  end

  defp same_credentials(%Webhook{} = webhook) do
    from(w in active_or_copied(Webhook), where: w.id == ^webhook.id and w.secret_ciphertext == ^webhook.secret_ciphertext)
  end

  defp same_credentials(%Route{} = route) do
    from(r in active_or_copied(Route), where: r.id == ^route.id and r.url_ciphertext == ^route.url_ciphertext)
  end

  defp record_lifecycle(_prefix, [], _actor, _action, _reason), do: :ok

  defp record_lifecycle(prefix, [%schema{} | _] = rows, actor, action, reason) do
    {key, broadcast} =
      case schema do
        Webhook -> {"webhook", &Webhooks.broadcast/1}
        Route -> {"route", &Routing.broadcast/1}
      end

    details = %{key => action, "reason" => reason}

    in_schema(prefix, fn ->
      Enum.each(rows, fn row ->
        Activity.setting_changed(:updated, row, row.name, actor, fields: ["active"], details: details)
      end)

      broadcast.(:changed)
    end)
  end

  defp in_schema(nil, fun), do: Tenant.with_public(fun)
  defp in_schema(prefix, fun), do: Tenant.with_prefix(prefix, fun)
end
