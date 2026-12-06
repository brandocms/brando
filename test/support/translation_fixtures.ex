defmodule Brando.TranslationFixtures do
  @moduledoc false

  alias Brando.Content.Block
  alias Brando.Repo
  alias Brando.SyncTest.Article

  @doc "Inserts a module block with a single `body` text ref into `article`'s blocks at `sequence`."
  def add_block(article, module, user, text, sequence) do
    params = %{
      "uid" => Brando.Utils.generate_uid(),
      "type" => "module",
      "module_id" => module.id,
      "creator_id" => user.id,
      "source" => to_string(Article.Blocks),
      "refs" => [
        %{
          "uid" => Brando.Utils.generate_uid(),
          "name" => "body",
          "data" => %{"type" => "text", "data" => %{"text" => text}}
        }
      ]
    }

    block = %Block{} |> Block.recursive_block_changeset(params, user) |> Repo.insert!()
    struct(Article.Blocks, %{entry_id: article.id, block_id: block.id, sequence: sequence}) |> Repo.insert!()
    block
  end

  @doc "The ids of the pending versions of the member `member_id`, and of their work items: `{versions, items}`."
  def work_of(member_id) do
    import Ecto.Query, only: [from: 2]

    repo = Repo.repo()
    versions = repo.all(from v in Brando.Translations.PendingVersion, where: v.member_id == ^member_id, select: v.id)
    items = repo.all(from w in Brando.Translations.WorkItem, where: w.pending_version_id in ^versions, select: w.id)
    {versions, items}
  end

  @doc "A gallery of `images` in order, each with its alt text: Bilde 0, Bilde 1 and so on."
  def alt_gallery(images) do
    Repo.repo().insert!(%Brando.Galleries.Gallery{
      config_target: "default",
      gallery_objects:
        for {image, sequence} <- Enum.with_index(images) do
          %Brando.Galleries.GalleryObject{
            image_id: image.id,
            sequence: sequence,
            creator_id: image.creator_id,
            config: %{"alt" => "Bilde #{sequence}"}
          }
        end
    })
  end
end
