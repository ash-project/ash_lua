# SPDX-FileCopyrightText: 2026 ash_lua contributors <https://github.com/ash-project/ash_lua/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshLua.Eval do
  @moduledoc """
  Public runtime helpers for evaluating scripts against a scoped AshLua surface.

  This module is the adapter-free layer underneath `AshLua.EvalActions`. Use it
  when a custom transport, MCP server, or in-process LLM loop wants the same
  scoped Lua runtime without going through a synthesized Ash action.

  Each `run/2` call builds a fresh Lua VM. Reuse should happen at the manifest
  level: resolve or preload a manifest once, then pass it as `manifest: manifest`
  for subsequent invocations.
  """

  alias Ash.Info.Manifest

  @type run_result :: %{
          required(:result) => term(),
          required(:error) => map() | nil,
          required(:print_output) => [String.t()]
        }

  @type manifest_opts :: [
          manifest: Manifest.t(),
          eval_resource: module(),
          otp_app: atom(),
          labels: [atom()],
          action_entrypoints: [{module(), atom()}],
          cache?: boolean()
        ]

  @type run_opts :: [
          {:actor, term()}
          | {:tenant, term()}
          | {:context, map()}
          | {:forbidden_fields, :hide | :display}
          | {:require_pagination?, boolean()}
          | {:default_page_size, pos_integer()}
          | {:lua, Lua.t()}
          | {:lua_options, keyword()}
          | {:source, String.t()}
          | {:manifest, Manifest.t()}
          | {:eval_resource, module()}
          | {:otp_app, atom()}
          | {:labels, [atom()]}
          | {:action_entrypoints, [{module(), atom()}]}
          | {:cache?, boolean()}
        ]

  @doc """
  Resolves a scoped AshLua manifest.

  Accepted inputs:

    * `manifest: manifest` or a `%Ash.Info.Manifest{}` value — reuse an already
      resolved manifest.
    * `eval_resource: MyApp.AgentSurface` — use an `AshLua.EvalActions`
      resource's scope.
    * `otp_app: :my_app` plus optional `labels:` / `action_entrypoints:` —
      build a scoped surface directly from domain DSL metadata.
    * `cache?: true` with `eval_resource:` — cache and reuse the scoped manifest
      in `:persistent_term`.
  """
  @spec manifest(Manifest.t() | manifest_opts()) :: {:ok, Manifest.t()} | {:error, term()}
  def manifest(%Manifest{} = manifest), do: {:ok, AshLua.Surface.for_manifest(manifest)}

  def manifest(opts) when is_list(opts) do
    cond do
      Keyword.has_key?(opts, :manifest) ->
        case Keyword.fetch!(opts, :manifest) do
          %Manifest{} = manifest ->
            {:ok, AshLua.Surface.for_manifest(manifest)}

          other ->
            {:error,
             ArgumentError.exception(
               "expected :manifest to be an Ash.Info.Manifest, got: #{inspect(other)}"
             )}
        end

      resource = Keyword.get(opts, :eval_resource) ->
        AshLua.Surface.for_eval_resource(resource, Keyword.take(opts, [:cache?]))

      otp_app = Keyword.get(opts, :otp_app) ->
        AshLua.Surface.for_otp_app(otp_app,
          labels: Keyword.get(opts, :labels, []),
          action_entrypoints: Keyword.get(opts, :action_entrypoints)
        )

      true ->
        {:error,
         ArgumentError.exception(
           "expected one of :manifest, :eval_resource, or :otp_app when resolving an AshLua eval surface"
         )}
    end
  end

  @doc """
  Resolves a scoped AshLua manifest or raises.
  """
  @spec manifest!(Manifest.t() | manifest_opts()) :: Manifest.t()
  def manifest!(manifest_or_opts) do
    case manifest(manifest_or_opts) do
      {:ok, %Manifest{} = manifest} -> manifest
      {:error, reason} -> raise reason
    end
  end

  @doc """
  Evaluates `script` against a scoped AshLua runtime.

  Returns the same stable shape as the synthesized `:eval` action:
  `%{result: term, error: map | nil, print_output: [String.t()]}`.

  `error` is the error table the script returned as its second value,
  converted to plain maps and lists at every depth the way `result` is: a Lua
  function, table reference, or userdata becomes an opaque marker such as
  `%{"opaque" => "function"}`, and text that is not valid UTF-8 is
  base64-encoded, so the whole reply is JSON-encodable. When the script itself
  fails — a syntax error, a Lua runtime error, an exceeded safety budget — or
  returns an error value that is not a table of named fields (a string, a
  sequence, a function), `error` is an envelope with `class = "lua_error"`, a
  single `errors` entry whose `code` is `"lua_error"`, and (since there is
  exactly one entry) a top-level `message`. For a value that is not a string,
  that message is the JSON the value converts to.

  A returned value that has no JSON form, such as a table with a function as a
  key, is reported in the same `lua_error` envelope, with `result` set to `nil`.

  The surface is resolved with `manifest/1`. Runtime options include
  `:actor`, `:tenant`, `:context`, `:forbidden_fields`, `:require_pagination?`,
  `:default_page_size`, `:source`, `:lua`, and `:lua_options`. `:lua_options` is forwarded to `Lua.new/1` when a prebuilt
  `:lua` VM is not supplied.
  """
  @spec run(String.t(), run_opts()) :: {:ok, run_result()} | {:error, term()}
  def run(script, opts) when is_binary(script) and is_list(opts) do
    forbidden_fields = Keyword.get(opts, :forbidden_fields, :hide)

    with {:ok, %Manifest{} = manifest} <- manifest(opts) do
      do_run(script, build_eval_opts(opts, manifest, forbidden_fields))
    end
  end

  @doc """
  Returns markdown documentation for a scoped AshLua surface.

  Pass neither `:name` nor `:search` (or `name: "abridged"`) for one line per
  operation. Pass `name: "full"` for the full page, a callable/type/topic id
  for a focused page, or `search: term` for ranked search results.
  """
  @spec docs(Manifest.t() | manifest_opts(), keyword() | map()) ::
          {:ok, String.t()} | {:error, term()}
  def docs(manifest_or_opts, args \\ [])

  def docs(%Manifest{} = manifest, args) do
    dispatch_docs(AshLua.Surface.for_manifest(manifest), normalize_doc_args(args))
  end

  def docs(opts, []) when is_list(opts) do
    args = Keyword.take(opts, [:name, :search])

    with {:ok, %Manifest{} = manifest} <- manifest(opts) do
      dispatch_docs(manifest, normalize_doc_args(args))
    end
  end

  def docs(opts, args) when is_list(opts) do
    with {:ok, %Manifest{} = manifest} <- manifest(opts) do
      dispatch_docs(manifest, normalize_doc_args(args))
    end
  end

  defp build_eval_opts(opts, manifest, forbidden_fields) do
    [
      manifest: manifest,
      actor: Keyword.get(opts, :actor),
      tenant: Keyword.get(opts, :tenant),
      context: Keyword.get(opts, :context, %{}) || %{},
      forbidden_fields: forbidden_fields
    ]
    |> maybe_put(:require_pagination?, Keyword.get(opts, :require_pagination?))
    |> maybe_put(:default_page_size, Keyword.get(opts, :default_page_size))
    |> maybe_put(:lua, Keyword.get(opts, :lua))
    |> maybe_put(:lua_options, Keyword.get(opts, :lua_options))
    |> maybe_put(:source, Keyword.get(opts, :source))
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp do_run(script, eval_opts) do
    {source, build_opts} = Keyword.pop(eval_opts, :source, "<eval>")
    {values, lua} = build_opts |> AshLua.Runtime.build() |> eval!(script, source)
    {result, error} = convert_return(values)

    {:ok, %{result: result, error: error, print_output: AshLua.Runtime.print_output(lua)}}
  rescue
    e in [Lua.CompilerException, Lua.RuntimeException] ->
      {:ok,
       %{
         result: nil,
         error:
           extract_structured_error(e) ||
             format_lua_error(e, script, Keyword.get(eval_opts, :source)),
         print_output: []
       }}
  end

  # `Lua.eval!/3`, but the VM exception keeps its `:state`, which lua 1.1 removes. A table the
  # script raised is a reference into that state.
  defp eval!(lua, script, source) do
    with {:ok, ast} <- Lua.Parser.parse_structured(script),
         {:ok, main} <- Lua.Compiler.compile(ast, source: source) do
      {:ok, values, state} = Lua.VM.execute(main, lua.state)
      {Lua.VM.Value.decode_list(values, state), %{lua | state: state}}
    else
      # The script does not compile: `Lua.eval!/2` raises the reason.
      {:error, _reason} -> Lua.eval!(lua, script)
    end
  rescue
    e in [Lua.CompilerException, Lua.RuntimeException] ->
      reraise e, __STACKTRACE__

    e ->
      reraise %{Lua.RuntimeException.exception(e) | original: e}, __STACKTRACE__
  end

  # The raised Lua value and the VM state at the point of failure both live on
  # the wrapped VM exception (`:original`); the outer `Lua.RuntimeException`
  # never carries state itself.
  defp extract_structured_error(%Lua.RuntimeException{original: original}) do
    case {raised_value(original), vm_state(original)} do
      {nil, _state} -> nil
      {_value, nil} -> nil
      {value, lua_state} -> value |> safe_decode(lua_state) |> normalize_error_table()
    end
  end

  defp extract_structured_error(_), do: nil

  defp raised_value(error) when is_struct(error), do: Map.get(error, :value)
  defp raised_value(_), do: nil

  defp vm_state(error) when is_struct(error), do: Map.get(error, :state)
  defp vm_state(_), do: nil

  defp safe_decode(value, state) do
    Lua.decode!(%Lua{state: state}, value)
  rescue
    _ -> nil
  end

  defp normalize_error_table(list) when is_list(list) do
    case AshLua.Encoder.decode_input(list) do
      %{"class" => _, "errors" => _} = err -> err |> normalize_envelope() |> json_safe()
      _ -> nil
    end
  rescue
    AshLua.Errors.FieldsError -> nil
  end

  defp normalize_error_table(_), do: nil

  # Both returned values become data the caller can encode as JSON. A value
  # with no such form (a table key that is a function, say) ends the
  # conversion, and is reported the way a script failure is.
  defp convert_return(values) do
    {result, error} = split_lua_return(values)
    {AshLua.Encoder.encode_result(result), error}
  rescue
    error in AshLua.Errors.FieldsError ->
      {nil, lua_error_envelope(Exception.message(error), Map.new(error.vars))}
  end

  defp split_lua_return([]), do: {nil, nil}
  defp split_lua_return([value]), do: {value, nil}
  defp split_lua_return([value, nil | _]), do: {value, nil}
  defp split_lua_return([nil, err | _]), do: {nil, normalize_error(err)}
  defp split_lua_return([value, err | _]), do: {value, normalize_error(err)}

  # The error slot of a `(result, err)` return is a Lua table; convert it at
  # every depth (like the result slot) so `errors` is a list of maps and the
  # whole thing is JSON-encodable. A script may also hand back a value that is
  # not a table of named fields (`return nil, "oops"`, a sequence, a function);
  # wrap that in the same envelope used for script failures.
  defp normalize_error(err) do
    case deep_decode(err) do
      %{} = envelope when not is_struct(envelope) ->
        envelope |> normalize_envelope() |> json_safe()

      other ->
        lua_error_envelope(scalar_error_message(other), %{})
    end
  rescue
    error in AshLua.Errors.FieldsError ->
      lua_error_envelope(Exception.message(error), Map.new(error.vars))
  end

  # A bare Lua function decodes to a `Lua.VM.Display` struct, which is a map
  # but not a table.
  defp deep_decode(value) when is_struct(value), do: value

  defp deep_decode(%{} = map) do
    Map.new(map, fn {k, v} -> {to_string(k), AshLua.Encoder.decode_input(v)} end)
  end

  defp deep_decode(list) when is_list(list), do: AshLua.Encoder.decode_input(list)
  defp deep_decode(value), do: value

  # An empty Lua table decodes as `%{}`; the envelope's list-valued keys must
  # come back as lists regardless.
  defp normalize_envelope(envelope) do
    Map.update(envelope, "errors", [], fn
      errors when is_list(errors) -> Enum.map(errors, &normalize_error_leaf/1)
      _ -> []
    end)
  end

  defp normalize_error_leaf(%{} = leaf) do
    leaf
    |> Map.update("fields", [], fn
      fields when is_list(fields) -> fields
      _ -> []
    end)
    |> normalize_list_vars()
  end

  defp normalize_error_leaf(other), do: other

  # Likewise the list-valued `vars` of `no_such_input` and `unsortable_field`,
  # which are empty for an operation with no inputs.
  defp normalize_list_vars(%{"vars" => %{} = vars} = leaf) do
    vars =
      Enum.reduce(~w(valid_inputs sortable_fields), vars, fn key, vars ->
        case vars do
          %{^key => empty} when empty == %{} -> Map.put(vars, key, [])
          _ -> vars
        end
      end)

    %{leaf | "vars" => vars}
  end

  defp normalize_list_vars(leaf), do: leaf

  defp scalar_error_message(value) when is_binary(value), do: AshLua.Encoder.encode_result(value)
  defp scalar_error_message(value) when is_number(value), do: to_string(value)
  defp scalar_error_message(value) when is_boolean(value), do: to_string(value)
  defp scalar_error_message(value) when is_atom(value), do: Atom.to_string(value)

  # A sequence or a function reads as the JSON it converts to, so a function or
  # table reference shows as its opaque marker rather than as the VM's own
  # terms.
  defp scalar_error_message(value), do: value |> json_safe() |> Jason.encode!()

  defp format_lua_error(%Lua.CompilerException{} = e, script, source) do
    case Lua.Parser.parse_structured(script) do
      {:error, [parse_error | _]} ->
        parse_error
        |> Lua.Parser.Error.to_map(script)
        |> json_safe()
        |> maybe_put_lua_source(source)
        |> lua_error_envelope()

      _ ->
        lua_error_envelope(Exception.message(e), %{})
    end
  end

  defp format_lua_error(%Lua.RuntimeException{original: original} = e, script, source) do
    vars = structured_runtime_error(original, script, source)
    lua_error_envelope(Exception.message(e), vars)
  end

  defp structured_runtime_error(%{__struct__: module} = original, script, source) do
    if function_exported?(module, :to_map, 2) do
      original
      |> module.to_map(source_code: script)
      |> json_safe()
      |> maybe_put_lua_source(source)
    else
      %{}
    end
  rescue
    _ -> %{}
  end

  defp structured_runtime_error(_original, _script, _source), do: %{}

  defp maybe_put_lua_source(vars, nil), do: vars
  defp maybe_put_lua_source(%{"source" => nil} = vars, source), do: %{vars | "source" => source}
  defp maybe_put_lua_source(%{"source" => ""} = vars, source), do: %{vars | "source" => source}
  defp maybe_put_lua_source(vars, _source), do: vars

  defp lua_error_envelope(%{"message" => message} = vars) when is_binary(message) do
    lua_error_envelope(message, vars)
  end

  # Script-level failures get their own `class` so callers can tell "the
  # script broke" apart from "an Ash call failed". Unlike Ash call errors this
  # envelope always holds exactly one entry, so a top-level `message` cannot
  # misrepresent it and is kept as a convenience.
  defp lua_error_envelope(message, vars) do
    %{
      "class" => "lua_error",
      "message" => message,
      "errors" => [
        %{
          "message" => message,
          "short_message" => "lua_error",
          "code" => "lua_error",
          "fields" => [],
          "vars" => vars
        }
      ]
    }
  end

  # Leaves go through `AshLua.Encoder.encode_result/1`, which gives Lua
  # functions, table references, and text that is not valid UTF-8 the same
  # form they take in the result slot.
  defp json_safe(value) when is_struct(value), do: AshLua.Encoder.encode_result(value)

  defp json_safe(%{} = map) do
    Map.new(map, fn {key, value} -> {json_key(key), json_safe(value)} end)
  end

  defp json_safe(list) when is_list(list), do: Enum.map(list, &json_safe/1)

  defp json_safe(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  defp json_safe(value), do: AshLua.Encoder.encode_result(value)

  defp json_key(:highlight?), do: "highlight"
  defp json_key(key) when is_atom(key), do: Atom.to_string(key)
  defp json_key(key) when is_binary(key), do: AshLua.Encoder.encode_result(key)
  defp json_key(key), do: to_string(key)

  defp normalize_doc_args(args) when is_map(args) do
    %{
      name: Map.get(args, :name) || Map.get(args, "name"),
      search: Map.get(args, :search) || Map.get(args, "search")
    }
  end

  defp normalize_doc_args(args) when is_list(args) do
    %{
      name: keyword_or_string(args, :name),
      search: keyword_or_string(args, :search)
    }
  end

  defp keyword_or_string(args, key) do
    case Keyword.fetch(args, key) do
      {:ok, value} ->
        value

      :error ->
        case List.keyfind(args, Atom.to_string(key), 0) do
          {_key, value} -> value
          nil -> nil
        end
    end
  end

  defp dispatch_docs(manifest, %{name: name, search: search}) do
    if present?(name) and present?(search) do
      {:error,
       Ash.Error.Action.InvalidArgument.exception(
         field: :search,
         message: "`name` and `search` are mutually exclusive — pass at most one"
       )}
    else
      dispatch_docs(manifest, name, search)
    end
  end

  defp dispatch_docs(manifest, _name, search) when is_binary(search) and search != "" do
    {:ok, AshLua.Docs.search(manifest, search)}
  end

  defp dispatch_docs(manifest, name, _search) when name in [nil, "", "abridged"] do
    {:ok, AshLua.Docs.abridged_doc(manifest)}
  end

  defp dispatch_docs(manifest, "full", _search) do
    {:ok, AshLua.Docs.full_doc(manifest)}
  end

  defp dispatch_docs(manifest, name, _search) when is_binary(name) do
    cond do
      name in AshLua.Docs.list_callables(manifest) ->
        AshLua.Docs.callable_doc(manifest, name)

      name in AshLua.Docs.list_types(manifest) ->
        AshLua.Docs.type_doc(manifest, name)

      name in AshLua.Docs.topics(manifest) ->
        AshLua.Docs.topic_doc(manifest, name)

      true ->
        {:error,
         Ash.Error.Action.InvalidArgument.exception(
           field: :name,
           message: "no callable, type, or topic named #{inspect(name)} in the exposed surface"
         )}
    end
  end

  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?(value) when is_binary(value), do: true
  defp present?(_), do: false
end
