defmodule Brando.Content.Proposals.UndoSitesTest do
  # A proposal is undone in the environment it was applied in, though a copy of
  # that environment has entries with the same ids. Not async: the test creates
  # two environments' schemas.
  use Brando.ConnCase, async: false

  require Ecto.Query

  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.Receipt
  alias Brando.Content.Proposals.SetFields
  alias Brando.Factory
  alias Brando.Repo
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.Tenant

  setup do
    user = Factory.insert(:random_user, role: :superuser)

    # Copied into both environments' schemas below
    {:ok, article} =
      SyncTest.create_article(%{title: "Before", slug: "before", language: "no", status: "published"}, user)

    put_test_env(:tenancy_mode, :multi)
    Tenant.put_prefix(nil)

    {:ok, site} =
      Tenant.Registry.create_site(%{
        name: "Undo",
        key: "undo-sites",
        languages: ["no", "en"],
        default_language: "no",
        status: :active,
        delivery_mode: :dynamic
      })

    [production, staging] = for key <- ~w(production staging), do: Tenant.prefix(site, tenant_environment!(site, key))

    on_exit(fn ->
      Tenant.put_prefix(nil)
      Tenant.Cache.clear()
    end)

    %{user: user, article: article, production: production, staging: staging}
  end

  defp title(prefix, id), do: Tenant.with_prefix(prefix, fn -> Repo.get!(Article, id).title end)

  test "undo puts the entry back in the environment of the proposal, and tells only it", c do
    topics =
      for prefix <- [c.production, c.staging] do
        topic = Tenant.with_prefix(prefix, fn -> Tenant.Topic.scoped("brando:mutations:#{inspect(Article)}") end)
        :ok = Phoenix.PubSub.subscribe(Brando.pubsub(), topic)
        topic
      end

    assert topics == Enum.uniq(topics)

    proposals =
      for prefix <- [c.production, c.staging] do
        Tenant.with_prefix(prefix, fn ->
          operation = %SetFields{target: {Article, c.article.id}, fields: %{title: "Applied"}}
          {:ok, %{problems: []} = proposal} = Proposals.propose([operation], c.user)
          {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
          {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)
          proposal
        end)
      end

    [in_production, in_staging] = proposals
    for _ <- proposals, do: assert_received({:mutation, Article, %{title: "Applied"}, :updated})

    Tenant.with_prefix(c.production, fn -> assert {:error, _} = Proposals.undo(in_staging.id, c.user) end)
    Tenant.with_prefix(c.staging, fn -> assert {:ok, _} = Proposals.undo(in_staging.id, c.user) end)
    assert {title(c.production, c.article.id), title(c.staging, c.article.id)} == {"Applied", "Before"}
    assert_received {:mutation, Article, %{title: "Before"}, :updated}
    refute_received {:mutation, Article, _, _}

    Tenant.with_prefix(c.production, fn -> assert {:ok, _} = Proposals.undo(in_production.id, c.user) end)
    assert title(c.production, c.article.id) == "Before"
  end

  # The copy's entries have the ids the receipt names, and here even the content
  # the proposal left
  test "undo is refused once another environment's content was copied over it", c do
    [in_production, in_staging] =
      for prefix <- [c.production, c.staging] do
        Tenant.with_prefix(prefix, fn ->
          operation = %SetFields{target: {Article, c.article.id}, fields: %{title: "Applied"}}
          {:ok, %{problems: []} = proposal} = Proposals.propose([operation], c.user)
          {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
          {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)
          proposal
        end)
      end

    # As `Brando.Environments` names what it copies
    :ok = Tenant.Registry.put_content_id(c.staging, Ecto.UUID.generate())

    Tenant.with_prefix(c.staging, fn ->
      assert {:error, message} = Proposals.undo(in_staging.id, c.user)
      assert message =~ "content has been copied here"
    end)

    assert title(c.staging, c.article.id) == "Applied"

    # What was copied from has the content the proposal was applied to
    Tenant.with_prefix(c.production, fn -> assert {:ok, _} = Proposals.undo(in_production.id, c.user) end)
    assert title(c.production, c.article.id) == "Before"
  end

  test "a receipt that does not say which content it is for is not checked", c do
    Tenant.with_prefix(c.staging, fn ->
      operation = %SetFields{target: {Article, c.article.id}, fields: %{title: "Applied"}}
      {:ok, %{problems: []} = proposal} = Proposals.propose([operation], c.user)
      {:ok, _} = Proposals.approve(proposal.id, proposal.version, c.user)
      {:ok, _} = Proposals.apply(proposal.id, proposal.version, c.user)

      receipt = Ecto.Query.where(Receipt, id: ^proposal.id)

      undo =
        receipt |> Ecto.Query.select([r], r.undo) |> Repo.one!() |> :erlang.binary_to_term() |> Map.delete(:content_id)

      Repo.update_all(receipt, set: [undo: :erlang.term_to_binary(undo)])
      :ok = Tenant.Registry.put_content_id(c.staging, Ecto.UUID.generate())

      assert {:ok, _} = Proposals.undo(proposal.id, c.user)
    end)

    assert title(c.staging, c.article.id) == "Before"
  end
end
