# SPDX-FileCopyrightText: 2026 ash_lua contributors <https://github.com/ash-project/ash_lua/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshLua.Runtime do
  @moduledoc """
  Builds a Lua VM with Ash action bindings derived from `Ash.Info.Manifest.generate/1` and
  dispatches calls through to Ash with consistent actor / tenant / context plumbing.

  ## Lua surface

      local user, err = accounts.user.create({ input = { name = "Zach" } })
      assert(accounts.todo.complete({ id = todo.id }))      -- raises on error

  Action callables always return `(result, nil)` on success and `(nil, err_table)` on failure;
  wrap a call in `assert()` for raise semantics.

  Actor, tenant, and context are host-supplied via the eval opts and are never reflected to or
  mutable from the script.
  """

  alias Ash.Info.Manifest
  alias AshLua.Encoder

  @private_key :ash_lua
  @reserved_call_input_keys ~w(fields filter sort limit offset page operation)

  @doc """
  Builds a `%Lua{}` VM with Ash bindings installed.

  ## Options

    * `:otp_app` (required) — passed through to `Ash.Info.Manifest.generate/1`.
    * `:actor`, `:tenant`, `:context` — host-supplied; merged into every Ash call.
    * `:manifest` — pre-built `%Ash.Info.Manifest{}` (skips regeneration).
    * `:lua` — pre-built `%Lua{}` to install bindings on. Defaults to `Lua.new/1`.
    * `:lua_options` — options passed to `Lua.new/1` when `:lua` is not supplied.
    * `:forbidden_fields` — `:hide` (default) strips fields hidden by authorization;
      `:display` renders them as the opaque marker `%{"opaque" => "forbidden"}`.
    * `:require_pagination?` — when `true`, list reads on actions that support pagination
      always return a page.
    * `:default_page_size` — page size for `:require_pagination?` when neither `page.limit`
      nor the action's `default_limit` is set. Defaults to `25`.
  """
  @spec build(keyword()) :: Lua.t()
  def build(opts) do
    opts =
      Keyword.validate!(opts, [
        :otp_app,
        :actor,
        :tenant,
        :context,
        :manifest,
        :lua,
        :lua_options,
        forbidden_fields: :hide,
        require_pagination?: false,
        default_page_size: 25
      ])

    manifest =
      case Keyword.fetch(opts, :manifest) do
        {:ok, %Manifest{} = m} ->
          AshLua.Surface.for_manifest(m)

        :error ->
          otp_app = Keyword.fetch!(opts, :otp_app)
          {:ok, m} = AshLua.Surface.for_otp_app(otp_app)
          m
      end

    lua = Keyword.get(opts, :lua) || Lua.new(Keyword.get(opts, :lua_options, []))

    private = %{
      actor: Keyword.get(opts, :actor),
      tenant: Keyword.get(opts, :tenant),
      context: Keyword.get(opts, :context, %{}),
      forbidden_fields: forbidden_fields_opt(opts),
      require_pagination?: Keyword.fetch!(opts, :require_pagination?),
      default_page_size: Keyword.fetch!(opts, :default_page_size),
      print_output: []
    }

    lua
    |> Lua.put_private(@private_key, private)
    |> install_print_capture()
    |> install_surface(manifest)
    |> install_utils(manifest)
  end

  @doc """
  Returns the lines captured from Lua `print(...)` calls since the VM was
  built, in call order. A byte that is not part of a valid UTF-8 sequence is
  replaced with U+FFFD.
  """
  @spec print_output(Lua.t()) :: [String.t()]
  def print_output(%Lua{} = lua) do
    case Lua.get_private(lua, @private_key) do
      {:ok, %{print_output: lines}} when is_list(lines) -> lines
      _ -> []
    end
  end

  defp forbidden_fields_opt(opts) do
    case Keyword.get(opts, :forbidden_fields, :hide) do
      mode when mode in [:hide, :display] ->
        mode

      other ->
        raise ArgumentError,
              ":forbidden_fields must be :hide or :display, got: #{inspect(other)}"
    end
  end

  # Reads the configured forbidden-field rendering mode out of the VM's private
  # state, falling back to `:hide` for VMs built without the option.
  defp forbidden_fields_mode(state) do
    case Lua.get_private(state, @private_key) do
      {:ok, %{forbidden_fields: mode}} when mode in [:hide, :display] -> mode
      _ -> :hide
    end
  end

  defp install_print_capture(lua) do
    Lua.set!(lua, [:print], fn args, state ->
      line = args |> Enum.map_join("\t", &format_print_arg(state, &1)) |> valid_utf8()
      state = append_print(state, line)
      {[], state}
    end)
  end

  # A Lua string is bytes, but a print line is text. Replace each byte that is
  # not part of a valid UTF-8 sequence with U+FFFD so the output can always be
  # encoded as JSON.
  defp valid_utf8(line) do
    if String.valid?(line), do: line, else: replace_invalid_utf8(line, "")
  end

  defp replace_invalid_utf8(<<char::utf8, rest::binary>>, acc),
    do: replace_invalid_utf8(rest, <<acc::binary, char::utf8>>)

  defp replace_invalid_utf8(<<_byte, rest::binary>>, acc),
    do: replace_invalid_utf8(rest, <<acc::binary, "\uFFFD">>)

  defp replace_invalid_utf8(<<>>, acc), do: acc

  defp format_print_arg(_state, nil), do: "nil"
  defp format_print_arg(_state, true), do: "true"
  defp format_print_arg(_state, false), do: "false"
  defp format_print_arg(_state, value) when is_binary(value), do: value
  defp format_print_arg(_state, value) when is_number(value), do: to_string(value)

  defp format_print_arg(state, {:tref, _} = tref) do
    Lua.Table.as_string(Lua.decode!(state, tref), formatter: &format_table_value/2)
  rescue
    _ -> "<table>"
  end

  defp format_print_arg(_state, {:native_func, _}), do: "<function>"
  defp format_print_arg(_state, {:lua_closure, _, _}), do: "<function>"
  defp format_print_arg(_state, {:compiled_closure, _, _}), do: "<function>"
  defp format_print_arg(_state, {:udref, _}), do: "<userdata>"
  defp format_print_arg(_state, value), do: inspect(value)

  # Inside a printed table, a Lua function, table reference, or userdata reads
  # the way a bare one prints, not as the VM's own term.
  defp format_table_value(_key, {:native_func, _}), do: "<function>"
  defp format_table_value(_key, {:lua_closure, _, _}), do: "<function>"
  defp format_table_value(_key, {:compiled_closure, _, _}), do: "<function>"
  defp format_table_value(_key, {:tref, _}), do: "<table>"
  defp format_table_value(_key, {:udref, _}), do: "<userdata>"
  defp format_table_value(_key, value), do: value

  defp append_print(state, line) do
    case Lua.get_private(state, @private_key) do
      {:ok, private} ->
        buffer = (private[:print_output] || []) ++ [line]
        Lua.put_private(state, @private_key, %{private | print_output: buffer})

      _ ->
        Lua.put_private(state, @private_key, %{print_output: [line]})
    end
  end

  @doc """
  Evaluates a Lua script string against a VM built from `opts`.

  Returns `{results, lua}` like `Lua.eval!/2`.
  """
  @spec eval!(String.t(), keyword()) :: {list(), Lua.t()}
  def eval!(script, opts) when is_binary(script) do
    {script_opts, build_opts} = Keyword.split(opts, [:decode, :source])
    lua = build(build_opts)
    Lua.eval!(lua, script, script_opts)
  end

  defp install_surface(lua, %Manifest{entrypoints: entrypoints} = manifest) do
    lua =
      entrypoints
      |> Enum.flat_map(&path_prefixes(parent_path(AshLua.Surface.path(&1))))
      |> Enum.uniq()
      |> Enum.sort_by(&length/1)
      |> Enum.reduce(lua, fn path, lua ->
        Lua.set!(lua, path, %{})
      end)

    Enum.reduce(entrypoints, lua, fn entrypoint, lua ->
      callback =
        build_action_callback(
          entrypoint.resource,
          entrypoint.action,
          manifest
        )

      Lua.set!(lua, AshLua.Surface.path(entrypoint), callback)
    end)
  end

  defp parent_path([_action]), do: []
  defp parent_path(path), do: Enum.drop(path, -1)

  defp path_prefixes([]), do: []

  defp path_prefixes(path) do
    1..length(path)
    |> Enum.map(&Enum.take(path, &1))
  end

  defp install_utils(lua, %Manifest{} = manifest) do
    lookup = resource_lookup_by_path(manifest)

    lua
    |> Lua.set!([:utils], %{})
    |> Lua.set!([:utils, :transaction], %{})
    |> Lua.set!([:utils, :transaction, :transact], transaction_callback(lookup))
    |> Lua.set!([:utils, :transaction, :rollback], rollback_callback())
  end

  defp resource_lookup_by_path(%Manifest{} = manifest) do
    manifest.resources
    |> Enum.flat_map(fn %Manifest.Resource{module: module} ->
      if AshLua.Resource.Info.expose?(module) do
        [{transaction_resource_path(module), module}]
      else
        []
      end
    end)
    |> Map.new()
  end

  defp transaction_resource_path(module) do
    domain = Ash.Resource.Info.domain(module)
    AshLua.Domain.Info.name(domain) <> "." <> AshLua.Resource.Info.name(module)
  end

  defp transaction_callback(lookup) do
    fn args, state ->
      handle_transaction(args, state, lookup)
    end
  end

  # Build a full error envelope (same shape as a real action failure) and
  # hand it back as a Lua-side error. `Lua.set!/3` raises the encoded error
  # inside the Lua VM; the outer `Lua.call_function/3` in `run_transaction/3`
  # then catches it and our message-channel stash carries the value out to the
  # transaction handler, which decodes it and surfaces the envelope as the
  # transaction's `err`.
  defp rollback_callback do
    fn args, state ->
      message =
        case args do
          [] -> "transaction rolled back"
          [value | _] -> decode_rollback_message(state, value)
        end

      envelope = %{
        "class" => "invalid",
        "errors" => [
          %{
            "message" => message,
            "short_message" => "rolled back",
            "code" => "rolled_back",
            "fields" => [],
            "vars" => %{}
          }
        ]
      }

      {tref, state} = Lua.encode!(state, envelope)
      {:error, tref, state}
    end
  end

  defp decode_rollback_message(_state, value) when is_binary(value), do: value
  defp decode_rollback_message(_state, value) when is_number(value), do: to_string(value)
  defp decode_rollback_message(_state, true), do: "true"
  defp decode_rollback_message(_state, false), do: "false"
  defp decode_rollback_message(_state, nil), do: "transaction rolled back"

  defp decode_rollback_message(state, value) do
    case state |> Lua.decode!(value) |> Encoder.decode_input() do
      %{"message" => m} when is_binary(m) -> m
      _ -> "transaction rolled back"
    end
  rescue
    AshLua.Errors.FieldsError -> "transaction rolled back"
  end

  defp handle_transaction([resources_arg, fn_ref | _], state, lookup) do
    with {:ok, resources_value} <- decode_transaction_resources(state, resources_arg),
         {:ok, names} <- normalize_resource_names(resources_value),
         {:ok, modules} <- resolve_resource_modules(names, lookup) do
      run_transaction(modules, fn_ref, state)
    else
      {:error, %AshLua.Errors.FieldsError{} = err} ->
        encode_error_response(state, err)
    end
  end

  defp handle_transaction(_args, state, _lookup) do
    encode_error_response(state, %AshLua.Errors.FieldsError{
      message: "utils.transaction(resources, function) — expected (list, function)",
      short_message: "invalid call",
      code: "invalid_transaction_call",
      fields: [],
      vars: %{}
    })
  end

  defp decode_transaction_resources(state, resources_arg) do
    {:ok, state |> Lua.decode!(resources_arg) |> Encoder.decode_input()}
  rescue
    error in AshLua.Errors.FieldsError -> {:error, error}
  end

  defp normalize_resource_names(value) when is_list(value) do
    if Enum.all?(value, &is_binary/1) do
      {:ok, value}
    else
      {:error,
       %AshLua.Errors.FieldsError{
         message: "utils.transaction expects a list of resource path strings",
         short_message: "invalid resources",
         code: "invalid_transaction_resources",
         fields: [],
         vars: %{}
       }}
    end
  end

  defp normalize_resource_names(_) do
    {:error,
     %AshLua.Errors.FieldsError{
       message: "utils.transaction expects a list of resource path strings",
       short_message: "invalid resources",
       code: "invalid_transaction_resources",
       fields: [],
       vars: %{}
     }}
  end

  defp resolve_resource_modules(names, lookup) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      with {:ok, module} <- Map.fetch(lookup, name),
           true <- transactional?(module) do
        {:cont, {:ok, [module | acc]}}
      else
        :error ->
          {:halt,
           {:error,
            %AshLua.Errors.FieldsError{
              message: "unknown resource `#{name}`",
              short_message: "unknown resource",
              code: "unknown_resource",
              fields: [],
              vars: %{"name" => name}
            }}}

        false ->
          {:halt,
           {:error,
            %AshLua.Errors.FieldsError{
              message: "record type `#{name}` does not support transactions",
              short_message: "not transactional",
              code: "not_transactional",
              fields: [],
              vars: %{"name" => name}
            }}}
      end
    end)
    |> case do
      {:ok, mods} -> {:ok, Enum.reverse(mods)}
      err -> err
    end
  end

  defp transactional?(module) do
    Ash.DataLayer.data_layer_can?(module, :transact)
  end

  defp run_transaction(modules, fn_ref, state) do
    parent = self()
    # Per-call ref so we never pick up someone else's `{:tx_state, _}` /
    # `{:tx_lua_error, _}` message — both sends below carry the same ref and
    # the receives below match only on it.
    ref = make_ref()

    try do
      result =
        Ash.transact(modules, fn ->
          case Lua.call_function(state, fn_ref, []) do
            {:ok, values, new_state} ->
              send(parent, {:tx_state, ref, new_state})
              # Wrap so Ash.transact doesn't treat the body's `{:error, _}`
              # convention-return as a rollback signal — only raises and
              # action-side errors should roll back.
              {:body_ok, values}

            {:error, reason, new_state} ->
              # Stash both the state AND the original Lua exception. The
              # data layer's rollback wrapper calls `Mnesia.abort/1` on our
              # `{:error, reason}` return; Mnesia's transaction catch then
              # `Exception.format_exit/1`s the tuple to a string before
              # wrapping it as `Ash.Error.Unknown`, so we can't recover the
              # original from the result. Forwarding it here lets us decode
              # the raised table back into a structured envelope.
              send(parent, {:tx_state, ref, new_state})
              send(parent, {:tx_lua_error, ref, reason})
              {:error, reason}
          end
        end)

      new_state =
        receive do
          {:tx_state, ^ref, s} -> s
        after
          0 -> state
        end

      captured_lua_error =
        receive do
          {:tx_lua_error, ^ref, e} -> e
        after
          0 -> nil
        end

      case {result, captured_lua_error} do
        {{:ok, {:body_ok, values}}, _} ->
          # Pass through every value the body returned plus a trailing nil
          # for the err slot, so the caller can pattern-match `local v, e =
          # utils.transaction(...)` consistently with the rest of the
          # surface.
          {values ++ [nil], new_state}

        {{:ok, {:body_ok, values}, _notifications}, _} ->
          {values ++ [nil], new_state}

        {{:error, _ash_error}, lua_error} when not is_nil(lua_error) ->
          # Rollback was triggered by a Lua-side error; we stashed the
          # original exception before Mnesia's exit-formatting wrapped it.
          encode_lua_transaction_error(new_state, lua_error)

        {{:error, ash_error}, _} ->
          {encoded, st} = Lua.encode!(new_state, Encoder.encode_error(ash_error))
          {[nil, encoded], st}
      end
    after
      # Drain any tx-tagged messages we didn't pick up — e.g. if an
      # exception jumped past our receives. Without this they'd linger in
      # the parent's mailbox forever.
      drain_tx_messages(ref)
    end
  end

  defp drain_tx_messages(ref) do
    receive do
      {:tx_state, ^ref, _} -> drain_tx_messages(ref)
      {:tx_lua_error, ^ref, _} -> drain_tx_messages(ref)
    after
      0 -> :ok
    end
  end

  # `Lua.call_function/3` reports failures as `%Lua.RuntimeException{}`; the
  # raised Lua value (string, table ref, ...) is on `:value`. The exception
  # itself carries no VM state, so refs are decoded against the post-call
  # `%Lua{}` we stashed through the message channel.
  defp encode_lua_transaction_error(state, %Lua.RuntimeException{value: nil}) do
    encode_lua_transaction_error(state, :unknown)
  end

  defp encode_lua_transaction_error(state, %Lua.RuntimeException{value: message})
       when is_binary(message) do
    encode_lua_transaction_error_body(state, strip_lua_location(message))
  end

  defp encode_lua_transaction_error(state, %Lua.RuntimeException{value: value}) do
    encode_lua_transaction_error_body(state, value)
  end

  defp encode_lua_transaction_error(state, _other) do
    err = %{
      "class" => "invalid",
      "errors" => [
        %{
          "message" => "transaction rolled back due to a Lua error",
          "short_message" => "lua_error",
          "code" => "lua_error",
          "fields" => [],
          "vars" => %{}
        }
      ]
    }

    {encoded, st} = Lua.encode!(state, err)
    {[nil, encoded], st}
  end

  defp encode_lua_transaction_error_body(state, value) do
    decoded = decode_lua_error_value(state, value)

    envelope =
      case decoded do
        list when is_list(list) ->
          case Encoder.decode_input(list) do
            # Already a full envelope (e.g. an err table the script
            # propagated from a failed action call via `assert(...)`).
            %{"class" => _, "errors" => _} = env ->
              env

            # A user-raised table that looks like a single leaf error
            # (typical from `error({ code = ..., message = ... })`). Wrap
            # it as the single entry in a fresh envelope.
            %{} = leaf ->
              wrap_user_leaf(leaf)

            other ->
              wrap_user_value(other)
          end

        nil ->
          nil

        other ->
          wrap_user_value(other)
      end

    case envelope do
      nil ->
        encode_lua_transaction_error(state, :unknown)

      env ->
        {encoded, st} = Lua.encode!(state, opaque_lua_references(env))
        {[nil, encoded], st}
    end
  rescue
    error in AshLua.Errors.FieldsError -> encode_error_response(state, error)
  end

  # `Lua.encode!/2` cannot take a decoded Lua function or table reference
  # back, and its error message would show the VM's term. Give those their
  # opaque markers and leave the rest of the raised table as it was.
  defp opaque_lua_references(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, opaque_lua_references(value)} end)

  defp opaque_lua_references(list) when is_list(list),
    do: Enum.map(list, &opaque_lua_references/1)

  # A userdata value decodes as `{:userdata, term}` and encodes back as the
  # same userdata, so it is left as it is.
  defp opaque_lua_references({:userdata, _} = value), do: value
  defp opaque_lua_references(value) when is_tuple(value), do: Encoder.encode_result(value)
  defp opaque_lua_references(value), do: value

  defp decode_lua_error_value(state, {:tref, _} = value), do: decode_lua_ref(state, value)
  defp decode_lua_error_value(state, {:udref, _} = value), do: decode_lua_ref(state, value)
  defp decode_lua_error_value(_state, value), do: value

  defp decode_lua_ref(state, value) do
    Lua.decode!(state, value)
  rescue
    _ -> nil
  end

  defp strip_lua_location(message) do
    String.replace(message, ~r/^.*?:\d+:\s*/s, "")
  end

  defp wrap_user_leaf(leaf) when is_map(leaf) do
    %{
      "class" => "invalid",
      "errors" => [
        %{
          "message" => Map.get(leaf, "message") || "lua error",
          "short_message" => Map.get(leaf, "short_message") || "lua error",
          "code" => Map.get(leaf, "code") || "lua_error",
          "fields" => Map.get(leaf, "fields") || [],
          "vars" => Map.drop(leaf, ["message", "short_message", "code", "fields"])
        }
      ]
    }
  end

  # A non-map raise — typically `error("some string")`. Surface the value as
  # the message of a single leaf entry.
  defp wrap_user_value(value) do
    %{
      "class" => "invalid",
      "errors" => [
        %{
          "message" => to_message_string(value),
          "short_message" => "lua error",
          "code" => "lua_error",
          "fields" => [],
          "vars" => %{}
        }
      ]
    }
  end

  defp to_message_string(value) when is_binary(value), do: value
  defp to_message_string(value) when is_number(value), do: to_string(value)
  defp to_message_string(true), do: "true"
  defp to_message_string(false), do: "false"
  defp to_message_string(nil), do: "lua error"
  defp to_message_string(_other), do: "lua error"

  defp build_action_callback(resource, action, manifest) do
    fn args, state ->
      try do
        run_action_callback(resource, action, manifest, args, state)
      rescue
        exception ->
          encode_host_exception(state, resource, action, exception, __STACKTRACE__)
      end
    end
  end

  # A host exception that escapes the call — from query construction, the
  # data layer, or a raise inside an action's own code — must never abort the
  # script or reach it as text. It's rendered like any other failed call: as a
  # `(nil, err)` return. Ash error classes (which is what Ash raises for
  # exceptions inside actions) render through the normal per-leaf protocol;
  # anything else becomes an opaque `unknown_error` whose uuid is logged with
  # the full exception by the encoder.
  defp encode_host_exception(state, resource, action, exception, stacktrace) do
    error = Ash.Error.to_error_class(exception, stacktrace: stacktrace)
    encode_action_error_response(state, resource, action, error)
  end

  defp run_action_callback(resource, action, manifest, args, state) do
    case state |> decode_call_args(args) |> split_call_input() do
      {:ok, action_input, controls} ->
        ash_opts = build_ash_opts(state)
        {fields_input, controls} = Map.pop(controls, "fields")
        {operation, controls} = Map.pop(controls, "operation")

        controls = AshLua.FieldNames.to_internal_input(resource, action, controls)

        action_input =
          AshLua.FieldNames.to_internal_action_input(resource, action, action_input)

        raw_operation = operation
        operation = AshLua.FieldNames.to_internal_operation(resource, operation)

        cond do
          is_nil(operation) ->
            regular_call(
              resource,
              action,
              action_input,
              controls,
              ash_opts,
              fields_input,
              manifest,
              state
            )

          action.type == :read ->
            case validate_operation_field(manifest, resource, action, raw_operation) do
              :ok ->
                operation_call(
                  resource,
                  action,
                  action_input,
                  controls,
                  ash_opts,
                  operation,
                  state
                )

              {:error, reason} ->
                encode_action_error_response(state, resource, action, reason)
            end

          true ->
            t = Atom.to_string(action.type)

            encode_error_response(
              state,
              %AshLua.Errors.FieldsError{
                message: "`operation` is only supported on list operations (this is `#{t}`)",
                short_message: "operation only on list operations",
                code: "operation_only_on_list_operations",
                fields: [],
                vars: %{"action_type" => t}
              }
            )
        end

      {:error, error} ->
        encode_error_response(state, error)
    end
  end

  defp split_call_input({:error, _error} = error), do: error

  defp split_call_input({:ok, input}) do
    {action_input, controls} = Map.pop(input, "input")

    case unexpected_nested_input_keys(controls) do
      [] ->
        normalize_action_input(action_input, controls)

      keys ->
        {:error, nested_input_keys_error(keys)}
    end
  end

  defp normalize_action_input(nil, controls), do: {:ok, %{}, controls}

  defp normalize_action_input(action_input, controls) when is_map(action_input) do
    {:ok, action_input, controls}
  end

  defp normalize_action_input(_action_input, _controls) do
    {:error,
     %AshLua.Errors.FieldsError{
       message: "`input` must be a table of action input values",
       short_message: "invalid input",
       code: "invalid_input_shape",
       fields: ["input"],
       vars: %{}
     }}
  end

  defp unexpected_nested_input_keys(input) do
    input
    |> Map.keys()
    |> Enum.reject(&reserved_call_input_key?/1)
    |> Enum.map(&to_string/1)
    |> Enum.sort()
  end

  defp reserved_call_input_key?(key) when is_atom(key) do
    key
    |> Atom.to_string()
    |> reserved_call_input_key?()
  end

  defp reserved_call_input_key?(key) when is_binary(key) do
    key in @reserved_call_input_keys
  end

  defp reserved_call_input_key?(_key), do: false

  defp nested_input_keys_error(keys) do
    joined = Enum.map_join(keys, ", ", &"`#{&1}`")

    %AshLua.Errors.FieldsError{
      message:
        "Lua action inputs must be passed under `input`; found top-level key(s): " <>
          joined,
      short_message: "invalid input shape",
      code: "invalid_input_shape",
      fields: keys,
      vars: %{"keys" => keys}
    }
  end

  defp regular_call(resource, action, input, controls, ash_opts, fields_input, manifest, state) do
    controls = maybe_require_page(controls, action, state)

    case AshLua.Fields.for_action(manifest, resource, action, fields_input) do
      {:ok, {select, load, template}} ->
        case dispatch(resource, action, input, controls, ash_opts, select, load) do
          {:ok, result} ->
            {encoded, state} =
              Lua.encode!(
                state,
                Encoder.encode_with_template(result, template, forbidden_fields_mode(state))
              )

            {[encoded, nil], state}

          :ok ->
            {[true, nil], state}

          {:error, error} ->
            encode_action_error_response(state, resource, action, error)
        end

      {:error, reason} ->
        encode_action_error_response(state, resource, action, reason)
    end
  end

  defp operation_call(resource, action, input, controls, ash_opts, operation, state) do
    case run_read_operation(resource, action, input, controls, ash_opts, operation) do
      {:ok, value} ->
        {encoded, state} =
          Lua.encode!(state, Encoder.encode_result(value, forbidden_fields_mode(state)))

        {[encoded, nil], state}

      {:operation_error, reason} ->
        encode_action_error_response(state, resource, action, reason)

      {:error, error} ->
        encode_action_error_response(state, resource, action, error)
    end
  end

  defp encode_error_response(state, error) do
    {encoded, state} = Lua.encode!(state, Encoder.encode_error(error))
    {[nil, encoded], state}
  end

  defp validate_operation_field(manifest, resource, action, [op, field])
       when is_binary(op) and (is_binary(field) or is_atom(field)) do
    case AshLua.Fields.for_action(manifest, resource, action, [field]) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_operation_field(_manifest, _resource, _action, _operation), do: :ok

  defp encode_action_error_response(state, resource, action, error) do
    encoded_error =
      error
      |> Encoder.encode_error()
      |> AshLua.FieldNames.to_lua_error(resource, action)

    {encoded, state} = Lua.encode!(state, encoded_error)
    {[nil, encoded], state}
  end

  defp run_read_operation(resource, action, input, controls, opts, operation) do
    %{filter: filter, sort: sort, limit: limit, offset: offset} = read_controls(controls)

    query =
      resource
      |> Ash.Query.for_read(action.name, input, opts)
      |> maybe_filter_input(filter)
      |> maybe_sort_input(sort)
      |> maybe_limit(limit)
      |> maybe_offset(offset)

    perform_operation(query, resource, operation, Keyword.put(opts, :authorize_fields?, true))
  end

  defp perform_operation(query, _resource, "count", opts) do
    query
    |> Ash.Query.unset([:limit, :offset])
    |> Ash.count(opts)
  end

  defp perform_operation(query, _resource, "exists", opts) do
    Ash.exists(query, opts)
  end

  defp perform_operation(query, resource, [op, field_name], opts)
       when op in ~w(count min max sum avg list first) and is_binary(field_name) do
    with {:ok, field_atom} <- safe_field_atom(field_name),
         {:ok, agg_kind} <- safe_op_atom(op),
         {:ok, agg} <- build_aggregate(resource, agg_kind, field_atom) do
      run_aggregate(query, agg, opts)
    end
  end

  defp perform_operation(_query, _resource, other, _opts) do
    s = describe_operation(other)

    {:operation_error,
     %AshLua.Errors.FieldsError{
       message: "unknown operation `#{s}`",
       short_message: "unknown operation",
       code: "unknown_operation",
       fields: [],
       vars: %{"name" => s}
     }}
  end

  defp describe_operation(value) when is_binary(value), do: value
  defp describe_operation(value) when is_atom(value), do: Atom.to_string(value)
  defp describe_operation(value) when is_list(value), do: "list"
  defp describe_operation(_), do: "value"

  defp safe_field_atom(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError ->
      {:operation_error,
       %AshLua.Errors.FieldsError{
         message: "unknown field `#{name}` referenced by operation",
         short_message: "unknown field",
         code: "unknown_operation_field",
         fields: [name],
         vars: %{"name" => name}
       }}
  end

  defp safe_op_atom(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError ->
      {:operation_error,
       %AshLua.Errors.FieldsError{
         message: "unknown operation kind `#{name}`",
         short_message: "unknown operation kind",
         code: "unknown_operation_kind",
         fields: [],
         vars: %{"name" => name}
       }}
  end

  defp build_aggregate(resource, kind, field) do
    {:ok, Ash.Query.Aggregate.new!(resource, :aggregate_result, kind, field: field)}
  rescue
    e ->
      msg = Exception.message(e)

      {:operation_error,
       %AshLua.Errors.FieldsError{
         message: "could not build aggregate: #{msg}",
         short_message: "aggregate build failed",
         code: "aggregate_build_failed",
         fields: [],
         vars: %{"message" => msg}
       }}
  end

  defp run_aggregate(query, aggregate, opts) do
    case Ash.aggregate(query, aggregate, opts) do
      {:ok, %{aggregate_result: value}} -> {:ok, value}
      {:ok, value} -> {:ok, value}
      {:error, _} = err -> err
    end
  end

  defp decode_call_args(_state, []), do: {:ok, %{}}

  defp decode_call_args(state, [value | _]) do
    decoded = Lua.decode!(state, value)

    case Encoder.decode_call_input(decoded) do
      map when is_map(map) -> {:ok, map}
      _other -> {:ok, %{}}
    end
  rescue
    error in AshLua.Errors.FieldsError -> {:error, error}
  end

  # Splits the reserved read controls out of the (already field-name-rewritten)
  # controls map. Only ever reads control keys, never action input.
  defp read_controls(controls) do
    {page, controls} = pop_page_opt(controls)

    %{
      page: page,
      filter: Map.get(controls, "filter"),
      sort: Map.get(controls, "sort"),
      limit: Map.get(controls, "limit"),
      offset: Map.get(controls, "offset")
    }
  end

  defp dispatch(resource, %{type: :read} = action, input, controls, opts, select, load) do
    %{page: page_opt, filter: filter, sort: sort, limit: limit, offset: offset} =
      read_controls(controls)

    query =
      resource
      |> Ash.Query.for_read(action.name, input, opts)
      |> maybe_select(select)
      |> maybe_load(load)
      |> maybe_filter_input(filter)
      |> maybe_sort_input(sort)
      |> maybe_limit(limit)
      |> maybe_offset(offset)
      |> maybe_page(page_opt)

    if action.get? do
      Ash.read_one(query, opts)
    else
      Ash.read(query, opts)
    end
  end

  defp dispatch(resource, %{type: :create} = action, input, _controls, opts, select, load) do
    resource
    |> Ash.Changeset.for_create(action.name, input, opts)
    |> changeset_select(select)
    |> changeset_load(load)
    |> Ash.create(opts)
  end

  defp dispatch(resource, %{type: :update} = action, input, _controls, opts, select, load) do
    with {:ok, filter, input} <- split_primary_key_filter(resource, input, opts[:tenant]) do
      bulk_extras =
        []
        |> append_if(select != [], {:select, select})
        |> append_if(load_present?(load), {:load, load})

      resource
      |> pk_query(filter, opts)
      |> Ash.bulk_update(action.name, input, bulk_opts(resource, opts) ++ bulk_extras)
      |> unwrap_bulk_result(filter, resource)
    end
  end

  defp dispatch(resource, %{type: :destroy} = action, input, _controls, opts, select, load) do
    with {:ok, filter, input} <- split_primary_key_filter(resource, input, opts[:tenant]) do
      bulk_extras =
        []
        |> append_if(select != [], {:select, select})
        |> append_if(load_present?(load), {:load, load})

      resource
      |> pk_query(filter, opts)
      |> Ash.bulk_destroy(action.name, input, bulk_opts(resource, opts) ++ bulk_extras)
      |> unwrap_bulk_result(filter, resource)
    end
  end

  defp dispatch(resource, %{type: :action} = action, input, _controls, opts, _select, _load) do
    resource
    |> Ash.ActionInput.for_action(action.name, input, opts)
    |> Ash.run_action(opts)
  end

  defp maybe_select(query, []), do: query
  defp maybe_select(query, fields), do: Ash.Query.select(query, fields, replace?: true)

  defp maybe_load(query, []), do: query
  defp maybe_load(query, load), do: Ash.Query.load(query, load)

  defp changeset_select(changeset, []), do: changeset

  defp changeset_select(changeset, fields),
    do: Ash.Changeset.select(changeset, fields, replace?: true)

  defp changeset_load(changeset, []), do: changeset
  defp changeset_load(changeset, load), do: Ash.Changeset.load(changeset, load)

  defp load_present?([]), do: false
  defp load_present?(_), do: true

  defp append_if(list, false, _), do: list
  defp append_if(list, true, item), do: list ++ [item]

  defp maybe_filter_input(query, nil), do: query

  # `filter_input/2` reports bad input (including malformed combinators like
  # an empty `or`) as errors on the query. Older Ash versions raised for some
  # of those shapes, so treat any raise from deep inside the filter parser as
  # invalid input on `filter` rather than letting it escape to the script.
  defp maybe_filter_input(query, filter) do
    Ash.Query.filter_input(query, filter)
  rescue
    _exception ->
      Ash.Query.add_error(query, :filter, %AshLua.Errors.FieldsError{
        message: "invalid filter",
        short_message: "invalid filter",
        code: "invalid_filter",
        fields: ["filter"],
        vars: %{}
      })
  end

  defp maybe_sort_input(query, nil), do: query

  defp maybe_sort_input(query, sort) do
    Ash.Query.sort_input(query, sort)
  rescue
    _exception ->
      Ash.Query.add_error(query, :sort, %AshLua.Errors.FieldsError{
        message: "invalid sort",
        short_message: "invalid sort",
        code: "invalid_sort",
        fields: ["sort"],
        vars: %{}
      })
  end

  defp maybe_limit(query, nil), do: query
  defp maybe_limit(query, limit), do: Ash.Query.limit(query, limit)

  defp maybe_offset(query, nil), do: query
  defp maybe_offset(query, offset), do: Ash.Query.offset(query, offset)

  # Applied on the query rather than passed as a read option so that invalid
  # page options surface as `Ash.Error.Query.InvalidPage` (which has a Lua
  # rendering) instead of an opaque options-validation error.
  defp maybe_page(query, nil), do: query
  defp maybe_page(query, page), do: Ash.Query.page(query, page)

  defp maybe_require_page(
         controls,
         %{type: :read, get?: false, pagination: %{} = pagination},
         state
       ) do
    case Lua.get_private(state, @private_key) do
      {:ok, %{require_pagination?: true, default_page_size: default_page_size}} ->
        limit = pagination.default_limit || default_page_size
        require_page(controls, pagination, limit)

      _ ->
        controls
    end
  end

  defp maybe_require_page(controls, _action, _state), do: controls

  defp require_page(%{"page" => page} = controls, _pagination, limit) when is_map(page) do
    %{controls | "page" => Map.put_new(page, "limit", limit)}
  end

  defp require_page(%{"page" => page} = controls, _pagination, limit) when is_list(page) do
    %{controls | "page" => Keyword.put_new(page, :limit, limit)}
  end

  defp require_page(controls, pagination, limit) do
    {page_limit, controls} = Map.pop(controls, "limit")

    {page, controls} =
      if pagination.offset? do
        {offset, controls} = Map.pop(controls, "offset")
        {%{"limit" => page_limit || limit, "offset" => offset}, controls}
      else
        {%{"limit" => page_limit || limit}, controls}
      end

    Map.put(controls, "page", reject_nil_values(page))
  end

  defp reject_nil_values(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp pop_page_opt(input) do
    case Map.pop(input, "page") do
      {nil, rest} -> {nil, rest}
      {page, rest} when is_map(page) -> {Map.to_list(atomize_keys(page)), rest}
      {page, rest} when is_list(page) -> {page, rest}
      {_, rest} -> {nil, rest}
    end
  end

  defp atomize_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_existing_atom(k), v} end)
  end

  defp to_existing_atom(k) when is_atom(k), do: k

  defp to_existing_atom(k) when is_binary(k) do
    String.to_existing_atom(k)
  rescue
    ArgumentError ->
      reraise(ArgumentError, "Unknown key #{inspect(k)} in page options", __STACKTRACE__)
  end

  # An update or delete acts on the one record its primary key names, so every
  # primary key field must be given, as a value of that field's type. Without
  # this, a missing field would leave the lookup unfiltered, or filtered on only
  # part of the key, and a table would be read as filter operators; either way
  # the action could run on another record. The attribute a resource is
  # multitenant by needs no value when a tenant is set: the tenant names it.
  defp split_primary_key_filter(resource, input, tenant) do
    pk_fields = Ash.Resource.Info.primary_key(resource)
    string_keys = Enum.map(pk_fields, &Atom.to_string/1)
    remaining = Map.drop(input, string_keys ++ pk_fields)
    named_by_tenant = tenant_attribute(resource, tenant)

    {filter, errors} =
      pk_fields
      |> Enum.zip(string_keys)
      |> Enum.reduce({%{}, []}, fn {atom_key, string_key}, {filter, errors} ->
        case primary_key_value(resource, input, atom_key, string_key) do
          {:ok, value} -> {Map.put(filter, atom_key, value), errors}
          {:error, :missing} when atom_key == named_by_tenant -> {filter, errors}
          {:error, :missing} -> {filter, [required_error(resource, atom_key) | errors]}
          {:error, error} -> {filter, [error | errors]}
        end
      end)

    case errors do
      [] -> {:ok, filter, remaining}
      errors -> {:error, errors |> Enum.reverse() |> Ash.Error.to_error_class()}
    end
  end

  defp tenant_attribute(_resource, nil), do: nil

  defp tenant_attribute(resource, _tenant) do
    if Ash.Resource.Info.multitenancy_strategy(resource) == :attribute do
      Ash.Resource.Info.multitenancy_attribute(resource)
    end
  end

  defp primary_key_value(resource, input, atom_key, string_key) do
    case fetch_either(input, atom_key, string_key) do
      {:ok, value} when not is_nil(value) -> cast_primary_key_value(resource, atom_key, value)
      _missing -> {:error, :missing}
    end
  end

  defp required_error(resource, field) do
    Ash.Error.Changes.Required.exception(field: field, type: :attribute, resource: resource)
  end

  defp cast_primary_key_value(resource, field, value) do
    attribute = Ash.Resource.Info.attribute(resource, field)

    case Ash.Type.cast_input(attribute.type, value, attribute.constraints) do
      {:ok, cast} when not is_nil(cast) ->
        {:ok, cast}

      _invalid ->
        {:error, Ash.Error.Invalid.InvalidPrimaryKey.exception(resource: resource, value: value)}
    end
  end

  defp fetch_either(map, atom_key, string_key) do
    cond do
      Map.has_key?(map, string_key) -> {:ok, Map.fetch!(map, string_key)}
      Map.has_key?(map, atom_key) -> {:ok, Map.fetch!(map, atom_key)}
      true -> :error
    end
  end

  defp pk_query(resource, filter, opts) do
    resource
    |> Ash.Query.new()
    |> apply_query_opts(opts)
    |> Ash.Query.do_filter(Enum.map(filter, fn {field, value} -> {field, [eq: value]} end))
    |> Ash.Query.limit(1)
  end

  defp apply_query_opts(query, opts) do
    query
    |> maybe_set_tenant(opts[:tenant])
    |> maybe_set_context(opts[:context])
  end

  defp maybe_set_tenant(query, nil), do: query
  defp maybe_set_tenant(query, tenant), do: Ash.Query.set_tenant(query, tenant)

  defp maybe_set_context(query, ctx) when is_nil(ctx) or ctx == %{}, do: query
  defp maybe_set_context(query, ctx), do: Ash.Query.set_context(query, ctx)

  defp bulk_opts(resource, opts) do
    [
      domain: Ash.Resource.Info.domain(resource),
      return_records?: true,
      return_errors?: true,
      notify?: true,
      strategy: [:atomic, :stream, :atomic_batches],
      allow_stream_with: :full_read
    ]
    |> Keyword.merge(opts)
  end

  defp unwrap_bulk_result(
         %Ash.BulkResult{status: :success, records: [record]},
         _filter,
         _resource
       ),
       do: {:ok, record}

  defp unwrap_bulk_result(%Ash.BulkResult{status: :success, records: []}, filter, resource) do
    {:error, Ash.Error.Query.NotFound.exception(primary_key: filter, resource: resource)}
  end

  defp unwrap_bulk_result(%Ash.BulkResult{errors: errors}, _filter, _resource)
       when errors != [] do
    {:error, errors}
  end

  defp unwrap_bulk_result(%Ash.BulkResult{} = result, _filter, _resource) do
    {:error, result}
  end

  defp build_ash_opts(state) do
    %{actor: actor, tenant: tenant, context: context} = get_private(state)

    [actor: actor, tenant: tenant, context: context]
    |> Enum.reject(fn
      {:context, ctx} -> is_nil(ctx) or ctx == %{}
      {_k, v} -> is_nil(v)
    end)
  end

  defp get_private(%Lua{} = state) do
    case Lua.get_private(state, @private_key) do
      {:ok, value} -> value
      :error -> %{actor: nil, tenant: nil, context: %{}}
    end
  end
end
