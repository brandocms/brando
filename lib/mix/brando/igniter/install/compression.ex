if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Brando.Igniter.Install.Compression do
    @moduledoc false

    alias Brando.Doctor.Checks.LiveSocket
    alias Brando.Doctor.Source.Lock
    alias Igniter.Code.Common
    alias Igniter.Code.Function, as: CodeFunction
    alias Igniter.Code.Keyword, as: CodeKeyword
    alias Igniter.Project.Module, as: ProjectModule
    alias Mix.Brando.Igniter.Source
    alias Sourceror.Zipper

    def __mix_recompile__?, do: not Code.ensure_loaded?(Igniter)

    # Plan the endpoint and *all* listeners before changing any file. A
    # listener alone raises the inflation allowance for other sockets, and
    # the socket alone can disconnect an editor in the middle of a save.
    def plan(igniter, _project, false), do: igniter

    def plan(igniter, project, true) do
      with true <- supported_bandit?(igniter),
           true <- listeners_in_config?(igniter, project),
           {:ok, {igniter, source, module}} <- ProjectModule.find_module(igniter, project.endpoint),
           {:ok, body} <- Common.move_to_do_block(module),
           {:ok, socket} <- live_socket(body),
           {:ok, igniter, changes} <- listeners(igniter, project) do
        Enum.reduce([{source.path, socket} | changes], igniter, &apply_change/2)
      else
        _ -> notice(igniter, project.endpoint)
      end
    end

    # Phoenix merges the endpoint child's options into its defaults before
    # applying the configuration files. Only the latter are edited here.
    defp listeners_in_config?(igniter, project) do
      with {:ok, {_, _, module}} <- ProjectModule.find_module(igniter, project.application_module),
           {:ok, start} <- CodeFunction.move_to_def(module, :start, 2, target: :at),
           start = Zipper.subtree(start),
           true <- supervises_children?(start),
           true <- preserves_config?(start, project),
           # A tuple or map pattern can rebind the variable without a direct assignment.
           [_, _] <- Zipper.find_all(start, &match?({:children, _, nil}, &1)),
           [assignment] <- Zipper.find_all(start, &match?({:=, _, [{:children, _, _}, _]}, &1)),
           {:=, _, [_, children]} when is_list(children) <- plain(assignment.node) do
        Enum.any?(children, fn
          {module, opts} ->
            Common.nodes_equal?(module, project.endpoint) and keywords?(opts) and
              Keyword.take(opts, [:http, :https, :adapter]) == []

          child ->
            Common.nodes_equal?(child, project.endpoint)
        end)
      else
        _ -> false
      end
    end

    # Only the literal children we inspect may reach the supervisor.
    defp supervises_children?(start) do
      start
      |> Zipper.find_all(&match?({{:., _, [_, :start_link]}, _, _}, &1))
      |> Enum.filter(&CodeFunction.function_call?(&1, {Supervisor, :start_link}, 2))
      |> case do
        [%{node: {_, _, [{:children, _, nil}, _]}}] -> true
        _ -> false
      end
    end

    # An application environment write in start/2 can replace a listener
    # after runtime.exs. A computed application or key may name this endpoint.
    defp preserves_config?(start, project) do
      endpoint? = &may_configure_endpoint?(&1, project)

      writes = [
        {Application, :put_env, [3, 4], endpoint?},
        {Application, :delete_env, [2, 3], endpoint?},
        {Application, :put_all_env, [1, 2], fn _ -> true end},
        {:application, :set_env, [3, 4], endpoint?},
        {:application, :unset_env, [2, 3], endpoint?},
        {:application, :set_env, [1, 2], fn _ -> true end}
      ]

      not captures?(start, [:put_env, :delete_env, :put_all_env, :set_env, :unset_env]) and
        Enum.all?(writes, fn {module, name, arities, relevant?} ->
          CodeFunction.move_to_function_call(start, {module, name}, arities, relevant?) == :error
        end)
    end

    # Igniter omits calls directly under &. The arguments of a captured
    # function can be supplied elsewhere, so we cannot rule out a change.
    defp captures?(body, names) do
      Zipper.find(body, fn
        {:&, _, [call]} -> captured_name(call) in names
        _ -> false
      end) != nil
    end

    defp captured_name({:__block__, _, [call]}), do: captured_name(call)
    defp captured_name({:|>, _, [_, call]}), do: captured_name(call)
    defp captured_name({:/, _, [call, _]}), do: captured_name(call)
    defp captured_name({{:., _, [_, name]}, _, _}), do: name
    defp captured_name({name, _, _}), do: name
    defp captured_name(_), do: nil

    defp may_configure_endpoint?(call, project) do
      {:ok, app} = CodeFunction.move_to_nth_argument(call, 0)
      {:ok, key} = CodeFunction.move_to_nth_argument(call, 1)

      case {plain(app.node), plain(key.node)} do
        {app, _} when is_atom(app) and app != project.otp_app -> false
        {_, key} when is_atom(key) -> key == project.endpoint
        {_, {:__aliases__, _, _}} -> Common.nodes_equal?(key, project.endpoint)
        _ -> true
      end
    end

    defp apply_change({path, zipper}, igniter) do
      Igniter.update_elixir_file(igniter, path, fn _ -> {:ok, Zipper.topmost(zipper)} end)
    end

    # The lock belongs to the consumer. The Mix VM running Igniter need not
    # have the consumer's Bandit loaded.
    defp supported_bandit?(igniter) do
      igniter = Igniter.include_existing_file(igniter, "mix.lock", source_handler: Rewrite.Source)

      with {:ok, source} <- Rewrite.source(igniter.rewrite, "mix.lock"),
           {:hex, :bandit, version, _, _, _, _, _} when is_binary(version) <-
             Lock.entry(Rewrite.Source.get(source, :content), :bandit) do
        LiveSocket.supported?(version)
      else
        _ -> false
      end
    end

    defp live_socket(body) do
      endpoint = Zipper.subtree(body)

      with :error <- CodeFunction.move_to_def(body, :init, 2),
           false <- captures?(endpoint, [:upgrade, :upgrade_adapter]),
           :error <- CodeFunction.move_to_function_call(endpoint, {WebSockAdapter, :upgrade}, 4),
           :error <- CodeFunction.move_to_function_call(endpoint, {Plug.Conn, :upgrade_adapter}, 3),
           :error <- CodeFunction.move_to_function_call(endpoint, :upgrade_adapter, 3),
           {:ok, socket} <- Source.find_call(body, :socket, [3], "/live"),
           true <- CodeFunction.argument_equals?(socket, 1, Phoenix.LiveView.Socket),
           true <- known_websockets?(body, socket.node),
           {:ok, opts} <- CodeFunction.move_to_nth_argument(socket, 2),
           true <- keywords?(plain(opts.node)),
           {:ok, websocket} <- CodeKeyword.get_key(opts, :websocket),
           # Phoenix rejects these Bandit listener options on a socket.
           :error <- CodeKeyword.get_key(websocket, :max_fragmented_message_size),
           :error <- CodeKeyword.get_key(websocket, :max_inflate_ratio) do
        add_options(websocket, LiveSocket.socket_options(), [])
      else
        _ -> :error
      end
    end

    # Every WebSocket inherits the listener's fragmented message limit,
    # even if it never negotiates compression.
    defp known_websockets?(body, live) do
      body
      |> Zipper.subtree()
      |> Zipper.find_all(&socket_call?/1)
      |> Enum.all?(fn socket ->
        case plain(socket.node) do
          {:socket, _, ["/live", _, _]} ->
            socket.node == live

          {:socket, _, ["/phoenix/live_reload/socket", _]} ->
            CodeFunction.argument_equals?(socket, 1, Phoenix.LiveReloader.Socket)

          {:socket, _, [path, _]} ->
            brando_socket?(socket, path)

          {:socket, _, [path, _, opts]} when is_binary(path) ->
            keywords?(opts) and
              (opts[:websocket] == false or (brando_socket?(socket, path) and uncompressed?(opts[:websocket])))

          _ ->
            false
        end
      end)
    end

    defp brando_socket?(socket, "/admin/socket"), do: CodeFunction.argument_equals?(socket, 1, BrandoAdmin.AdminSocket)

    defp brando_socket?(socket, "/__livepreview/socket"),
      do: CodeFunction.argument_equals?(socket, 1, BrandoAdmin.LivePreviewSocket)

    defp brando_socket?(_, _), do: false

    defp socket_call?({:socket, _, args}), do: is_list(args)
    defp socket_call?({{:., _, [_, :socket]}, _, _}), do: true
    defp socket_call?(_), do: false

    defp uncompressed?(opts) when is_list(opts), do: keywords?(opts) and opts[:compress] in [nil, false]
    defp uncompressed?(opts), do: opts in [nil, true, false]

    defp listeners(igniter, project) do
      igniter = Igniter.include_glob(igniter, "config/*.exs")

      with {:ok, source} <- Rewrite.source(igniter.rewrite, "config/config.exs"),
           base = source |> Rewrite.Source.get(:quoted) |> Zipper.zip(),
           {:ok, _} <- CodeFunction.move_to_function_call_in_current_scope(base, :config, 3, &bandit?(&1, project)),
           {changes, true} <- edit_configs(igniter, project) do
        {:ok, igniter, changes}
      end
    end

    defp bandit?(call, project) do
      with true <- endpoint_config?(call, project),
           {:ok, opts} <- CodeFunction.move_to_nth_argument(call, 2),
           {:ok, adapter} <- CodeKeyword.get_key(opts, :adapter) do
        Common.nodes_equal?(adapter, Bandit.PhoenixAdapter)
      else
        _ -> false
      end
    end

    defp endpoint_config?(call, project) do
      CodeFunction.argument_equals?(call, 0, project.otp_app) and
        CodeFunction.argument_equals?(call, 1, project.endpoint)
    end

    defp edit_configs(igniter, project) do
      configs =
        for %Rewrite.Source{path: "config/" <> _ = path} = source <- Rewrite.sources(igniter.rewrite),
            Path.extname(path) == ".exs",
            do: source

      Enum.reduce_while(configs, {[], false}, fn source, {changes, found} ->
        original = source |> Rewrite.Source.get(:quoted) |> Zipper.zip()
        {updated, found} = Zipper.traverse_while(original, found, &edit_config(&1, &2, project))

        cond do
          found == :error -> {:halt, :error}
          updated == original -> {:cont, {changes, found}}
          true -> {:cont, {[{source.path, updated} | changes], found}}
        end
      end)
    end

    defp edit_config(%{node: {:import_config, _, [path]}} = call, found, _project) do
      # The standard environment import and literal files under config/
      # are covered by the glob. A computed import could replace a listener.
      case plain(path) do
        path when is_binary(path) ->
          if Path.basename(path) == path and Path.extname(path) == ".exs",
            do: {:skip, call, found},
            else: {:halt, call, :error}

        _ ->
          if Sourceror.to_string(path) == ~S|"#{config_env()}.exs"|, do: {:skip, call, found}, else: {:halt, call, :error}
      end
    end

    defp edit_config(%{node: {:config, _, [app | _] = args}} = call, found, project) do
      cond do
        not is_atom(plain(app)) ->
          {:halt, call, :error}

        not CodeFunction.argument_equals?(call, 0, project.otp_app) ->
          {:skip, call, found}

        length(args) == 3 and endpoint_config?(call, project) ->
          edit_endpoint(call, found, project)

        other_config?(plain(args), project.endpoint) ->
          {:skip, call, found}

        true ->
          {:halt, call, :error}
      end
    end

    defp edit_config(%{node: {{:., _, [_, fun]}, _, _}} = call, _found, _project)
         when fun in [:config, :import_config, :put_env, :put_all_env] do
      {:halt, call, :error}
    end

    defp edit_config(call, found, _project), do: {:cont, call, found}

    defp other_config?([_, opts], endpoint), do: keywords?(opts) and not Keyword.has_key?(opts, endpoint)
    defp other_config?([_, {:__aliases__, _, _}, _], _endpoint), do: true
    defp other_config?([_, key, _], _endpoint), do: is_atom(key)
    defp other_config?(_, _endpoint), do: false

    defp edit_endpoint(call, found, project) do
      {:ok, opts} = CodeFunction.move_to_nth_argument(call, 2)
      options = plain(opts.node)

      with true <- keywords?(options),
           true <- not Keyword.has_key?(options, :adapter) or bandit?(call, project),
           schemes = for(scheme <- [:http, :https], options[scheme], do: scheme),
           {:ok, updated} <- CodeFunction.update_nth_argument(call, 2, &edit_listeners(&1, schemes)) do
        {:skip, updated, found or schemes != []}
      else
        _ -> {:halt, call, :error}
      end
    end

    # Edit every occurrence, including runtime.exs. Config merges keyword
    # lists, but a bare :inet6 makes the whole list replace the earlier one.
    defp edit_listeners(opts, []), do: {:ok, opts}

    defp edit_listeners(opts, [scheme | rest]) do
      with {:ok, updated} <- CodeKeyword.set_keyword_key(opts, scheme, nil, &edit_listener/1) do
        edit_listeners(updated, rest)
      end
    end

    defp edit_listener(listener) do
      options = plain(listener.node)
      limits = LiveSocket.listener_options()

      with true <- is_list(options) and keywords?(Enum.reject(options, &(&1 in [:inet, :inet6]))) do
        CodeKeyword.set_keyword_key(
          listener,
          :websocket_options,
          limits,
          &add_options(&1, limits, enabled: true, compress: true)
        )
      end
    end

    # Only add missing keys. An explicit opt-out, a computed value or a
    # different existing limit leaves the entire configuration untouched.
    defp add_options(zipper, additions, required) do
      opts = plain(zipper.node)

      with true <- keywords?(opts),
           true <- Enum.all?(additions ++ required, fn {key, value} -> Keyword.get(opts, key, value) === value end) do
        add_missing(zipper, Keyword.drop(additions, Keyword.keys(opts)))
      end
    end

    defp add_missing(zipper, []), do: {:ok, zipper}

    defp add_missing(zipper, [{key, value} | rest]) do
      with {:ok, updated} <- CodeKeyword.set_keyword_key(zipper, key, value), do: add_missing(updated, rest)
    end

    defp keywords?(opts), do: Keyword.keyword?(opts) and Enum.uniq_by(opts, &elem(&1, 0)) == opts

    defp plain(node) do
      Macro.prewalk(node, fn
        {:__block__, _, [literal]} -> literal
        other -> other
      end)
    end

    defp notice(igniter, endpoint) do
      Igniter.add_notice(igniter, """
      Left /live compression unchanged in #{inspect(endpoint)}. The installer needs a
      Bandit 1.x release from 1.15 in mix.lock, a literal adapter, socket and listener
      settings, no listeners in the endpoint child, and no custom WebSockets.
      For Bandit, deploy these changes together.
      * Merge #{inspect(LiveSocket.socket_options())} into the /live WebSocket options.
      * Merge websocket_options: #{inspect(LiveSocket.listener_options())} into every HTTP and
        HTTPS listener, including endpoint startup options and replacements in
        config/runtime.exs such as [:inet6, ...].
      Keep all other options. Check the frame limits on other compressed sockets.
      The fragmented message limit affects every WebSocket, even without compression.
      Run mix brando.doctor --verbose after configuring the endpoint.
      See https://hexdocs.pm/brando/installation.html#liveview-websocket-compression
      """)
    end
  end
else
  defmodule Mix.Brando.Igniter.Install.Compression do
    @moduledoc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
