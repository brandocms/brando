defmodule Brando.Trait.Translatable.Compiler do
  @moduledoc false

  @doc false
  def generate_code(parent_module, config) do
    quote generated: true do
      @translatable_alternates Keyword.get(unquote(config), :alternates, true)

      @translatable_config Brando.Trait.Translatable.config(unquote(config))
      @translatable_runtime Keyword.get(unquote(config), :runtime_config, false)
      @translatable_matched_by Keyword.get(unquote(config), :matched_by, [])
      @translatable_always_source_controlled Keyword.get(unquote(config), :always_source_controlled, [])
      @translatable_always_controlled @translatable_matched_by ++ @translatable_always_source_controlled

      def has_alternates?, do: @translatable_alternates
      def __translatable_matched_by__, do: @translatable_matched_by
      def __translatable_runtime__?, do: @translatable_runtime
      def __translatable_always_source_controlled__, do: @translatable_always_source_controlled

      if @translatable_runtime do
        # Read from the application's config at runtime, per site: see
        # `Brando.Trait.Translatable.RuntimeConfig`.
        def __translatable_config__ do
          __MODULE__
          |> Brando.Trait.Translatable.RuntimeConfig.get(@translatable_config)
          |> Brando.Trait.Translatable.with_always_controlled(@translatable_always_controlled)
        end
      else
        @translatable_config Brando.Trait.Translatable.with_always_controlled(
                               @translatable_config,
                               @translatable_always_controlled
                             )
        def __translatable_config__, do: @translatable_config
      end

      attributes do
        attribute :language, :language, required: true
      end

      unquote(generate_alternates(parent_module))
    end
  end

  defp generate_alternates(parent_module) do
    quote generated: true do
      parent_module = unquote(parent_module)
      parent_table_name = @table_name

      if @translatable_alternates do
        relations do
          relation :alternates, :has_many, module: :alternates
        end

        unquote(alternate_module(parent_module))
      end
    end
  end

  # The schema of the alternates' join table, `<parent>.Alternate`
  defp alternate_module(parent_module) do
    quote generated: true do
      defmodule Alternate do
        use Ecto.Schema
        import Ecto.Query

        alias Brando.Cache.Query, as: CacheQuery
        alias Ecto.Schema

        schema "#{parent_table_name}_alternates" do
          Schema.belongs_to(
            :entry,
            parent_module
          )

          Schema.belongs_to(
            :linked_entry,
            parent_module
          )

          Ecto.Schema.timestamps()
        end

        def changeset(struct, params \\ %{}) do
          Ecto.Changeset.cast(struct, params, [:entry_id, :linked_entry_id])
        end

        @doc """
        Links the entries `id` and `parent_id` as alternates of each
        other, on behalf of `actor`, who needs `:update` on both.
        """
        def add(id, parent_id, actor \\ :system) do
          authorized(actor, id, parent_id, fn -> do_add(id, parent_id) end)
        end

        @doc """
        Unlinks the entries `id` and `parent_id`, on behalf of `actor`,
        who needs `:update` on both.
        """
        def delete(id, parent_id, actor \\ :system) do
          authorized(actor, id, parent_id, fn -> do_delete(id, parent_id) end)
        end

        unquote(alternate_functions(parent_module))
      end
    end
  end

  # Linking and unlinking, authorized for the actor on both entries
  defp alternate_functions(parent_module) do
    quote generated: true do
      defp authorized(actor, id, parent_id, fun) do
        Brando.Authorization.Boundary.run(
          actor,
          :update,
          unquote(parent_module),
          &run_authorized(&1, id, parent_id, fun)
        )
      end

      defp run_authorized(user, id, parent_id, fun) do
        alias Brando.Authorization.Boundary

        with :ok <- Boundary.authorize_record(user, :update, unquote(parent_module), id),
             :ok <- Boundary.authorize_record(user, :update, unquote(parent_module), parent_id),
             do: fun.()
      end

      defp do_add(id, parent_id) do
        changesets = [
          changeset(%__MODULE__{}, %{"entry_id" => id, "linked_entry_id" => parent_id}),
          changeset(%__MODULE__{}, %{"entry_id" => parent_id, "linked_entry_id" => id})
        ]

        Enum.each(changesets, &Brando.Repo.insert!(&1, []))

        CacheQuery.evict_entry(unquote(parent_module), id)
        CacheQuery.evict_entry(unquote(parent_module), parent_id)

        Brando.Translations.alternate_added(unquote(parent_module), id, parent_id)

        :ok
      end

      defp do_delete(id, parent_id) do
        res =
          Brando.Repo.delete_all(
            from q in __MODULE__,
              where: q.entry_id == ^id and q.linked_entry_id == ^parent_id,
              or_where: q.entry_id == ^parent_id and q.linked_entry_id == ^id
          )

        CacheQuery.evict_entry(unquote(parent_module), id)
        CacheQuery.evict_entry(unquote(parent_module), parent_id)

        Brando.Translations.alternate_removed(unquote(parent_module), id, parent_id)

        res
      end
    end
  end
end
