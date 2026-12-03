defmodule Brando.Content.Proposals.StatusAttributeTest do
  # Proposals for an entry type whose Blueprint declares `attribute :status,
  # :status` without `trait :status` (#4121): review shows a draft as not
  # public, the reviewer may publish a new entry at apply with the publish
  # permission, and an automatic apply takes the new entry as a draft.
  # Grouped, one at a time: a test user with a role takes the authorization
  # lock (Brando.Authorization.Groups.lock!/0)
  use Brando.LiveCase, async: true, group: :shared_locks
  use Brando.Test

  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.AutoApply
  alias Brando.Content.Proposals.CreateEntry
  alias Brando.Content.Proposals.Review
  alias Brando.Content.Transfer.Error
  alias Brando.StatusAttributeTest.Notice

  @update ~w(brando.admin.access brando.status_attribute_notices.read brando.status_attribute_notices.create
             brando.status_attribute_notices.update)
  @publish "brando.status_attribute_notices.publish"

  defp propose_and_approve(user, ref) do
    create = %CreateEntry{schema: Notice, ref: ref, fields: %{title: "New #{ref}"}}
    assert {:ok, %{problems: []} = proposal} = Proposals.propose([create], user)
    assert {:ok, _} = Proposals.approve(proposal.id, proposal.version, user)
    proposal
  end

  defp publish_at_apply(proposal, user, ref),
    do: Proposals.apply(proposal.id, proposal.version, user, publish: ["new:#{ref}"])

  test "review shows a draft as not public and a published notice as public" do
    draft = insert_entry(Notice, %{title: "Draft", status: :draft})
    published = insert_entry(Notice, %{title: "Live", status: :published})

    assert %{published?: false} = Review.address(Notice, draft.id)
    assert %{published?: true} = Review.address(Notice, published.id)
  end

  test "a superuser publishes a new notice at apply, and leaves one unpublished without asking" do
    user = insert_user()

    proposal = propose_and_approve(user, "news")
    assert {:ok, receipt} = publish_at_apply(proposal, user, "news")
    assert receipt.mappings["published"] == ["new:news"]
    assert Repo.get!(Notice, receipt.mappings["created"]["news"]).status == :published

    proposal = propose_and_approve(user, "quiet")
    assert {:ok, receipt} = Proposals.apply(proposal.id, proposal.version, user)
    assert Repo.get!(Notice, receipt.mappings["created"]["quiet"]).status == :draft
  end

  describe "groups mode" do
    setup do
      put_test_env(:authorization_mode, :groups)
      put_test_env(:tenancy_mode, :none)
      :ok
    end

    test "publishing at apply takes the publish permission" do
      user = insert_user(permissions: @update)
      proposal = propose_and_approve(user, "news")
      assert {:error, _} = publish_at_apply(proposal, user, "news")
      refute Repo.get_by(Notice, title: "New news")

      user = insert_user(permissions: [@publish | @update])
      proposal = propose_and_approve(user, "other")
      assert {:ok, receipt} = publish_at_apply(proposal, user, "other")
      assert Repo.get!(Notice, receipt.mappings["created"]["other"]).status == :published
    end
  end

  test "an automatic apply takes a new draft and refuses a new published notice" do
    saved = fn entry -> [{{:new, "notice"}, entry, nil}] end
    draft = insert_entry(Notice, %{title: "Draft", status: :draft})
    published = insert_entry(Notice, %{title: "Live", status: :published})

    assert AutoApply.unpublished!(saved.(draft)) == :ok
    assert_raise Error, ~r/unpublished draft/, fn -> AutoApply.unpublished!(saved.(published)) end
  end
end
