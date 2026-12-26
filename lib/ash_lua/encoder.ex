# SPDX-FileCopyrightText: 2026 ash_lua contributors <https://github.com/ash-project/ash_lua/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshLua.Encoder do
  @moduledoc """
  Conversions between Elixir/Ash values and the plain shapes that the Lua VM can encode as Lua
  tables.

  Lua doesn't have atoms or sigils — atoms are rendered as strings, `Decimal`/`Date`/`DateTime`/
  `NaiveDateTime`/`Time` as their canonical string forms, and structs as plain attribute maps
  (no relationships, no calculations, no aggregates unless they happen to be already loaded as a
  field value).

  ## Forbidden fields

  Ash replaces fields the actor isn't allowed to see with `%Ash.ForbiddenField{}`. The encoder's
  treatment is controlled by a per-process mode (defaulting to `:hide`):

    * `:hide` — the field is stripped (scalars/`rel_one` become `nil`, `rel_many` becomes `[]`),
      so the consumer can't distinguish "forbidden" from "absent".
    * `:display` — the field is rendered as the opaque marker `%{"opaque" => "forbidden"}`, so the
      consumer sees the field exists but is inaccessible.

  Set the mode by calling `encode_result/2` / `encode_with_template/3` with `:hide` or `:display`.
  """

  @doc """
  Decodes a Lua-side input value into the shape Ash actions expect for `params`/arguments.

  Lua tables decode as a list of two-tuples — keyed by integers for sequences and by
  strings for maps. We normalize:

    * integer-keyed (sequence) tables → plain lists, sorted by index
    * string-keyed tables → maps with string keys (Ash accepts string-keyed params)
    * empty tables → empty maps (Ash actions are always invoked with a map of params)

  Recurses into values.

  A key that is a Lua function, table, or userdata has no text form, so it raises an
  `AshLua.Errors.FieldsError` with code `invalid_table_key`, and with the keys leading to the
  table that holds it in `vars.path`. A Lua function, userdata (decoded as
  `{:userdata, term}`), or table that contains itself as a value is left in place;
  `decode_call_input/1` rejects those too.
  """
  @spec decode_input(term()) :: term()
  def decode_input(value), do: decode(value, [], :keep)

  @doc """
  Like `decode_input/1`, for the arguments of a call into Ash. A Lua function, userdata, or
  table that contains itself is not data an action can use, and the errors an action raises
  would show it as text, so as a value it also raises an `AshLua.Errors.FieldsError`, with
  code `invalid_value` and the keys leading to it in `vars.path`.
  """
  @spec decode_call_input(term()) :: term()
  def decode_call_input(value), do: decode(value, [], :reject)

  defp decode([], _path, _references), do: %{}

  defp decode(list, path, references) when is_list(list) do
    cond do
      integer_keyed?(list) ->
        list
        |> Enum.sort_by(fn {k, _v} -> k end)
        |> Enum.map(fn {k, v} -> decode(v, [k | path], references) end)

      keyword_pairs?(list) ->
        Map.new(list, fn {k, v} ->
          key = input_key(k, path)
          {key, decode(v, [key | path], references)}
        end)

      true ->
        Enum.map(list, &decode(&1, path, references))
    end
  end

  defp decode(other, path, :reject) do
    if lua_reference?(other), do: raise(value_error(other, path)), else: other
  end

  defp decode(other, _path, :keep), do: other

  defp input_key(key, path) do
    if lua_reference?(key), do: raise(table_key_error(key, path)), else: stringify_key(key)
  end

  defp integer_keyed?([{k, _} | _] = list) when is_integer(k) do
    Enum.all?(list, fn
      {k, _} -> is_integer(k)
      _ -> false
    end)
  end

  defp integer_keyed?(_), do: false

  defp keyword_pairs?([{_, _} | _] = list) do
    Enum.all?(list, &match?({_, _}, &1))
  end

  defp keyword_pairs?(_), do: false

  @forbidden_mode_key {__MODULE__, :forbidden_fields_mode}
  @forbidden_marker %{"opaque" => "forbidden"}

  @typedoc "How forbidden fields are rendered. See the module docs."
  @type forbidden_mode :: :hide | :display

  @doc """
  Like `encode_result/1`, but runs with the given forbidden-field `mode` in effect
  (see the module docs). `:hide` strips forbidden fields; `:display` renders them as
  `#{inspect(@forbidden_marker)}`.
  """
  @spec encode_result(term(), forbidden_mode()) :: term()
  def encode_result(value, mode) when mode in [:hide, :display] do
    with_forbidden_mode(mode, fn -> encode_result(value) end)
  end

  @doc """
  Encodes an Ash action result to a Lua-friendly value (plain Elixir maps/lists/primitives
  that `Lua.encode!/2` knows how to convert).
  """
  @spec encode_result(term()) :: term()
  def encode_result(value)

  def encode_result(nil), do: nil
  def encode_result(true), do: true
  def encode_result(false), do: false

  # Valid UTF-8 strings pass through; non-UTF8 binaries (e.g. `Ash.Type.Binary`
  # payloads) are base64-encoded so they survive the trip through Lua/JSON.
  def encode_result(value) when is_binary(value) do
    if String.valid?(value), do: value, else: Base.encode64(value)
  end

  def encode_result(value) when is_number(value), do: value
  def encode_result(value) when is_atom(value), do: Atom.to_string(value)

  def encode_result(%Ash.CiString{} = ci), do: Ash.CiString.value(ci)
  def encode_result(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  def encode_result(%Date{} = d), do: Date.to_iso8601(d)
  def encode_result(%Time{} = t), do: Time.to_iso8601(t)
  def encode_result(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  def encode_result(%NaiveDateTime{} = ndt), do: NaiveDateTime.to_iso8601(ndt)

  # `Duration` (the struct) exists only on Elixir ≥ 1.17; guard the clause so
  # this still compiles on the project's lower supported bound (~> 1.15).
  if Code.ensure_loaded?(Duration) do
    def encode_result(%Duration{} = d), do: Duration.to_iso8601(d)
  end

  def encode_result(%Ash.Page.Offset{} = page) do
    %{
      "results" => encode_result(page.results),
      "count" => page.count,
      "limit" => page.limit,
      "offset" => page.offset,
      "more?" => page.more?
    }
  end

  def encode_result(%Ash.Page.Keyset{} = page) do
    %{
      "results" => encode_result(page.results),
      "count" => page.count,
      "limit" => page.limit,
      "before" => page.before,
      "after" => page.after,
      "more?" => page.more?
    }
  end

  # Lua tables decode as keyword-list-of-2-tuples — integer-keyed for
  # sequences, string-keyed for maps. Flatten the same way `decode_input/1`
  # does on the input side, so a script's returned table comes through as a
  # plain list or map instead of a verbose nested `{type:"tuple", values:[...]}`
  # tree.
  def encode_result(value) when is_list(value) do
    cond do
      integer_keyed?(value) ->
        value
        |> Enum.sort_by(fn {k, _v} -> k end)
        |> Enum.map(fn {_k, v} -> encode_result(v) end)

      keyword_pairs?(value) ->
        Map.new(value, fn {k, v} -> {result_key(k), encode_result(v)} end)

      true ->
        Enum.map(value, &encode_result/1)
    end
  end

  # Lua VM reference records — Lua functions / userdata / raw table refs that
  # decoding leaves in place because there's no Elixir equivalent. They reach
  # us when a script returns a table containing methods (e.g. `return loop.item`)
  # or returns a function directly (e.g. `return print`). Render them as an
  # opaque marker so the consumer knows the slot is non-data, instead of
  # crashing Jason downstream.
  def encode_result({:native_func, _}), do: %{"opaque" => "function"}
  def encode_result({:lua_closure, _, _}), do: %{"opaque" => "function"}
  def encode_result({:compiled_closure, _, _}), do: %{"opaque" => "function"}
  def encode_result({:tref, _}), do: %{"opaque" => "table_reference"}
  def encode_result({:udref, _}), do: %{"opaque" => "userdata"}

  # Decoding turns a userdata value into `{:userdata, term}`, the host's own
  # term, which Lua code cannot read; keep it opaque here too.
  def encode_result({:userdata, _}), do: %{"opaque" => "userdata"}

  # An installed Erlang/Elixir callback (e.g. our overridden `print`) decodes
  # as a bare Erlang fun on the way back out. Same opaque marker.
  def encode_result(value) when is_function(value), do: %{"opaque" => "function"}

  # Any other Erlang tuple shouldn't normally appear in a Lua-decoded result,
  # but the eval action's `:term` slot can carry one when an Ash action
  # returns a tuple (e.g. a `:tuple`-typed attribute that bypassed the
  # template path). Wrap it as a self-describing map so Jason doesn't crash;
  # an unexpected wrap is also a useful signal that something leaked.
  def encode_result(value) when is_tuple(value) do
    %{
      "type" => "tuple",
      "values" => value |> Tuple.to_list() |> Enum.map(&encode_result/1)
    }
  end

  # Mirror the template path's union shape (see `encode_with_template/2`) so a
  # union reaches Lua as `{type, value}` whether or not a field template was
  # applied. The inner value still goes through `encode_result/1` so it lands
  # as its proper type (CiString → string, Decimal → string, etc.).
  def encode_result(%Ash.Union{type: member, value: inner}) do
    %{"type" => Atom.to_string(member), "value" => encode_result(inner)}
  end

  def encode_result(%Lua.VM.Display.NativeFunc{}), do: %{"opaque" => "function"}
  def encode_result(%Lua.VM.Display.Closure{}), do: %{"opaque" => "function"}
  def encode_result(%Lua.VM.Display.Userdata{}), do: %{"opaque" => "userdata"}
  def encode_result(%Lua.VM.Display.Table{}), do: %{"opaque" => "table_reference"}

  # A field hidden by authorization. In `:hide` mode it's dropped (nil); in
  # `:display` mode it surfaces as the opaque "forbidden" marker. Must precede
  # the generic `%_struct{}` clause so the struct's internals never leak.
  def encode_result(%Ash.ForbiddenField{}), do: forbidden_value(nil)

  def encode_result(%_struct{} = record) do
    record
    |> Map.from_struct()
    |> Enum.reject(fn {k, _v} -> skip_struct_field?(k) end)
    |> Enum.into(%{}, fn {k, v} ->
      {Atom.to_string(k), encode_field(v)}
    end)
  end

  def encode_result(value) when is_map(value) do
    Map.new(value, fn {k, v} -> {result_key(k), encode_result(v)} end)
  end

  # Raw Erlang terms with no Lua representation. They can reach the
  # template-less paths (the eval action's `:term` slot, a raw Lua return);
  # surface an opaque marker rather than crashing the downstream encoder.
  def encode_result(value) when is_pid(value) or is_reference(value) or is_port(value),
    do: %{"opaque" => "term"}

  def encode_result(value), do: value

  # Within a struct, an unloaded association comes back as
  # %Ash.NotLoaded{}; render those as nil rather than as Ash internals.
  defp encode_field(%Ash.NotLoaded{}), do: nil
  defp encode_field(%Ash.ForbiddenField{}), do: forbidden_value(nil)
  defp encode_field(other), do: encode_result(other)

  # Runs `fun` with the forbidden-field rendering `mode` stashed in the process
  # dictionary, restoring the prior value afterward. Encoding is synchronous
  # within a single process, so this scopes cleanly without threading the mode
  # through every recursive clause.
  defp with_forbidden_mode(mode, fun) do
    previous = Process.put(@forbidden_mode_key, mode)

    try do
      fun.()
    after
      case previous do
        nil -> Process.delete(@forbidden_mode_key)
        prev -> Process.put(@forbidden_mode_key, prev)
      end
    end
  end

  defp forbidden_mode, do: Process.get(@forbidden_mode_key, :hide)

  # `hide_default` is what the slot collapses to when forbidden fields are
  # hidden (nil for scalars/`rel_one`, `[]` for `rel_many`).
  defp forbidden_value(hide_default) do
    case forbidden_mode() do
      :display -> @forbidden_marker
      _ -> hide_default
    end
  end

  defp skip_struct_field?(:__meta__), do: true
  defp skip_struct_field?(:__order__), do: true
  defp skip_struct_field?(:__lateral_join_source__), do: true
  defp skip_struct_field?(:aggregates), do: true
  defp skip_struct_field?(:calculations), do: true
  defp skip_struct_field?(:__metadata__), do: true
  defp skip_struct_field?(_), do: false

  defp stringify_key(k) when is_atom(k), do: Atom.to_string(k)
  defp stringify_key(k) when is_binary(k), do: k
  defp stringify_key(k), do: to_string(k)

  # A key on the way out follows the same rules as a value: text that is not
  # valid UTF-8 is base64-encoded, and a Lua reference, which has no text
  # form, is reported rather than handed to `to_string/1`.
  defp result_key(key) when is_binary(key), do: encode_result(key)

  defp result_key(key) do
    if lua_reference?(key), do: raise(table_key_error(key, [])), else: stringify_key(key)
  end

  # The VM records that decoding leaves in place for values with no Elixir
  # equivalent. As table keys they have no text form.
  defp lua_reference?({:native_func, _}), do: true
  defp lua_reference?({:lua_closure, _, _}), do: true
  defp lua_reference?({:compiled_closure, _, _}), do: true
  defp lua_reference?({:tref, _}), do: true
  defp lua_reference?({:udref, _}), do: true
  defp lua_reference?({:userdata, _}), do: true
  defp lua_reference?(_), do: false

  defp path_segment(key) when is_binary(key), do: encode_result(key)
  defp path_segment(key), do: to_string(key)

  defp lua_reference_kind({:tref, _}), do: "table"
  defp lua_reference_kind({:udref, _}), do: "userdata"
  defp lua_reference_kind({:userdata, _}), do: "userdata"
  defp lua_reference_kind(_function), do: "function"

  defp table_key_error(key, path) do
    kind = lua_reference_kind(key)

    lua_reference_error(
      path,
      "a table key must be a string, a number, or a boolean, not a #{kind}",
      "invalid table key",
      "invalid_table_key",
      %{"key" => kind}
    )
  end

  # As a value, a table reference is what decoding leaves for a table that
  # contains itself.
  defp value_error(value, path) do
    {kind, message} =
      case lua_reference_kind(value) do
        "table" ->
          {"table",
           "a table that contains itself has no data form and cannot be passed to an action"}

        "userdata" ->
          {"userdata", "a userdata value cannot be passed to an action"}

        "function" ->
          {"function", "a function has no data form and cannot be passed to an action"}
      end

    lua_reference_error(path, message, "invalid value", "invalid_value", %{"value" => kind})
  end

  # `path` holds the keys leading to the bad key or value, innermost first.
  # The vars keys are strings because Splode drops a `:path` var.
  defp lua_reference_error(path, message, short_message, code, vars) do
    path = path |> Enum.reverse() |> Enum.map(&path_segment/1)

    {message, vars} =
      case path do
        [] -> {message, vars}
        path -> {"#{message} (in `#{Enum.join(path, ".")}`)", Map.put(vars, "path", path)}
      end

    AshLua.Errors.FieldsError.exception(
      message: message,
      short_message: short_message,
      code: code,
      fields: Enum.take(path, -1),
      vars: vars
    )
  end

  @doc """
  Like `encode_with_template/2`, but runs with the given forbidden-field `mode`
  in effect (see the module docs).
  """
  @spec encode_with_template(term(), term(), forbidden_mode()) :: term()
  def encode_with_template(value, template, mode) when mode in [:hide, :display] do
    with_forbidden_mode(mode, fn -> encode_with_template(value, template) end)
  end

  @doc """
  Encodes a result against a template produced by `AshLua.Fields.for_action/4`.

  Walks the template recursively, pulling only the requested fields from records,
  typed maps, tuples, and union values. `:passthrough` template nodes fall back to
  the unconstrained `encode_result/1` path.
  """
  @spec encode_with_template(term(), term()) :: term()
  def encode_with_template(value, template)

  def encode_with_template(nil, _template), do: nil
  def encode_with_template(value, :passthrough), do: encode_result(value)

  # A field hidden by authorization, reached via the `:attr` / `:calc` template
  # paths. Hidden → nil; displayed → opaque marker. (rel_one/rel_many handle
  # their own forbidden cases in `encode_resource_entry/2`.)
  def encode_with_template(%Ash.ForbiddenField{}, _template), do: forbidden_value(nil)

  def encode_with_template(%Ash.Page.Offset{} = page, {:array, sub}) do
    results = Enum.map(page.results, &encode_with_template(&1, sub))

    %{
      "results" => results,
      "count" => page.count,
      "limit" => page.limit,
      "offset" => page.offset,
      "more?" => page.more?
    }
  end

  def encode_with_template(%Ash.Page.Keyset{} = page, {:array, sub}) do
    results = Enum.map(page.results, &encode_with_template(&1, sub))

    %{
      "results" => results,
      "count" => page.count,
      "limit" => page.limit,
      "before" => page.before,
      "after" => page.after,
      "more?" => page.more?
    }
  end

  def encode_with_template(list, {:array, sub}) when is_list(list) do
    Enum.map(list, &encode_with_template(&1, sub))
  end

  def encode_with_template(record, {:resource, _resource, entries}) when is_map(record) do
    Map.new(entries, fn entry -> encode_resource_entry(record, entry) end)
  end

  def encode_with_template(value, {:typed_map, entries}) do
    normalized = normalize_typed_map(value)

    Map.new(entries, fn {:typed_map_field, name, sub} ->
      {Atom.to_string(name), encode_with_template(Map.get(normalized, name), sub)}
    end)
  end

  def encode_with_template(tuple, {:tuple, entries}) when is_tuple(tuple) do
    Map.new(entries, fn {:tuple_field, name, idx, sub} ->
      value = if idx < tuple_size(tuple), do: elem(tuple, idx), else: nil
      {Atom.to_string(name), encode_with_template(value, sub)}
    end)
  end

  def encode_with_template(%Ash.Union{type: member, value: inner}, {:union, entries}) do
    case Enum.find(entries, fn {:union_member, name, _} -> name == member end) do
      {:union_member, _, sub} ->
        %{"type" => Atom.to_string(member), "value" => encode_with_template(inner, sub)}

      nil ->
        %{"type" => Atom.to_string(member), "value" => encode_result(inner)}
    end
  end

  def encode_with_template(value, {:union, _entries}), do: encode_result(value)

  # Scalar leaf. A custom type's `to_lua/2` callback wins; otherwise we apply
  # AshLua's built-in defaults. The callback's return value is still run
  # through `encode_result/1` so nested Decimals/dates/etc. are normalized.
  def encode_with_template(value, {:scalar, type}), do: encode_scalar(value, type)

  def encode_with_template(value, _template), do: encode_result(value)

  defp encode_scalar(value, %Ash.Info.Manifest.Type{} = type) do
    module = Ash.Info.Manifest.Type.effective_module(type)

    case AshLua.Type.to_lua(module, value, type.constraints || []) do
      {:ok, encoded} -> encode_result(encoded)
      :default -> encode_builtin_scalar(value, type.kind)
    end
  end

  # These builtin kinds carry values with no faithful Lua representation
  # (raw Erlang terms, functions, file/vector structs). Surface an opaque
  # marker by kind so the consumer sees a non-data slot instead of a
  # `Map.from_struct`'d internal or a crash.
  defp encode_builtin_scalar(_value, kind) when kind in [:term, :function, :file, :vector],
    do: %{"opaque" => Atom.to_string(kind)}

  # Everything else: built-in special behavior (CiString, Decimal, dates,
  # durations) plus JSON-style passthrough live in `encode_result/1`.
  defp encode_builtin_scalar(value, _kind), do: encode_result(value)

  defp encode_resource_entry(record, {:attr, resource, name, sub}) do
    {AshLua.FieldNames.to_lua_field_name(resource, name),
     record |> Map.get(name) |> encode_with_template(sub)}
  end

  defp encode_resource_entry(record, {:calc, resource, name, sub}) do
    {AshLua.FieldNames.to_lua_field_name(resource, name),
     encode_with_template(unwrap_loaded(Map.get(record, name)), sub)}
  end

  defp encode_resource_entry(record, {:agg, resource, name}) do
    {AshLua.FieldNames.to_lua_field_name(resource, name),
     encode_result(unwrap_loaded(Map.get(record, name)))}
  end

  defp encode_resource_entry(record, {:rel_one, resource, name, sub}) do
    value = Map.get(record, name)

    encoded =
      case value do
        %Ash.NotLoaded{} -> nil
        %Ash.ForbiddenField{} -> forbidden_value(nil)
        nil -> nil
        record_or_struct -> encode_with_template(record_or_struct, sub)
      end

    {AshLua.FieldNames.to_lua_field_name(resource, name), encoded}
  end

  defp encode_resource_entry(record, {:rel_many, resource, name, sub}) do
    value = Map.get(record, name)

    encoded =
      case value do
        %Ash.NotLoaded{} -> []
        %Ash.ForbiddenField{} -> forbidden_value([])
        list when is_list(list) -> Enum.map(list, &encode_with_template(&1, sub))
        _ -> []
      end

    {AshLua.FieldNames.to_lua_field_name(resource, name), encoded}
  end

  # `%Ash.NotLoaded{}` collapses to nil; `%Ash.ForbiddenField{}` is passed
  # through so the downstream encoder (`encode_with_template/2` for calcs,
  # `encode_result/1` for aggregates) applies the configured forbidden mode.
  defp unwrap_loaded(%Ash.NotLoaded{}), do: nil
  defp unwrap_loaded(value), do: value

  defp normalize_typed_map(%_{} = struct), do: Map.from_struct(struct)
  defp normalize_typed_map(map) when is_map(map), do: map
  defp normalize_typed_map(list) when is_list(list), do: Map.new(list)
  defp normalize_typed_map(_), do: %{}

  @doc """
  Encodes an Ash error tree into a Lua-friendly table.

  Walks `Ash.Error.Invalid`/`Ash.Error.Forbidden` classes to their leaves, then dispatches each
  leaf through the `AshLua.Error` protocol. Leaves without a protocol impl render as an opaque
  "unknown error" entry with a uuid that's logged via `Logger.warning/1` so operators can
  correlate the surfaced uuid with full stacktrace details.

  The envelope carries a `class` tag (`"invalid" | "forbidden" | "framework" | "unknown"`)
  and the full per-error list in `errors`. Consumers that want a one-line summary should pick
  the appropriate entry from `errors` themselves rather than read a top-level message — joining
  or first-pick'ing here would silently mislead in the multi-error case.

  `call` names the operation the script called, as
  `%{manifest: manifest, resource: resource, action: manifest_action, input: input}`, where the
  optional `input` is the `input` table as the script sent it. When it is given, an unknown input
  (`no_such_input`) about that operation lists the inputs it takes, and an unsortable field
  (`unsortable_field`) on its resource lists the fields that can be sorted on, in Lua-facing
  names.
  """
  @spec encode_error(term(), map() | nil) :: map()
  def encode_error(error, call \\ nil) do
    error = normalize_error(error)

    %{
      "class" => error_class(error) || "unknown",
      "errors" => error |> unwrap_errors() |> Enum.map(&render_error(&1, call))
    }
  end

  # Only classify unwrapped errors and lists through Ash. Reclassifying a
  # wrapped error can drop a required error for a field with another error.
  defp normalize_error(error) when error in [nil, []], do: error

  defp normalize_error(error) do
    if error_class(error), do: error, else: Ash.Error.to_error_class(error)
  end

  defp error_class(%Ash.Error.Invalid{}), do: "invalid"
  defp error_class(%Ash.Error.Forbidden{}), do: "forbidden"
  defp error_class(%Ash.Error.Framework{}), do: "framework"
  defp error_class(%Ash.Error.Unknown{}), do: "unknown"
  defp error_class(%AshLua.Errors.FieldsError{}), do: "invalid"
  defp error_class(_), do: nil

  defp unwrap_errors([]), do: []

  defp unwrap_errors(errors) do
    errors
    |> List.wrap()
    |> Enum.flat_map(fn
      %class{errors: errors} when class in [Ash.Error.Invalid, Ash.Error.Forbidden] ->
        unwrap_errors(List.wrap(errors))

      other ->
        List.wrap(other)
    end)
  end

  defp render_error(error, call) do
    if AshLua.Error.impl_for(error) do
      error
      |> AshLua.Error.to_error()
      |> AshLua.ErrorHints.add(error, call)
      |> stringify_error_map()
    else
      log_unknown_error(error)
    end
  end

  defp stringify_error_map(%{} = err) do
    %{
      "message" => err.message,
      "short_message" => err.short_message,
      "code" => err.code,
      "fields" => err |> Map.get(:fields, []) |> Enum.map(&stringify_optional/1),
      "vars" => err |> Map.get(:vars, %{}) |> stringify_vars()
    }
  end

  defp stringify_vars(vars) when is_map(vars) do
    Map.new(vars, fn {k, v} -> {stringify_optional(k), stringify_var_value(v)} end)
  end

  defp stringify_vars(vars) when is_list(vars) do
    stringify_vars(Map.new(vars))
  end

  defp stringify_vars(_), do: %{}

  defp stringify_var_value(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: value

  defp stringify_var_value(value) when is_atom(value), do: Atom.to_string(value)
  defp stringify_var_value(value) when is_list(value), do: Enum.map(value, &stringify_var_value/1)
  defp stringify_var_value(value) when is_map(value), do: stringify_vars(value)
  defp stringify_var_value(value), do: inspect(value)

  defp log_unknown_error(error) do
    uuid = Ash.UUID.generate()

    stacktrace =
      case error do
        %{stacktrace: %{stacktrace: v}} -> v
        _ -> nil
      end

    require Logger

    Logger.warning(
      "`#{uuid}`: AshLua.Error not implemented for error:\n\n#{Exception.format(:error, error, stacktrace)}"
    )

    %{
      "message" => "Something went wrong. Unique error id: `#{uuid}`",
      "short_message" => "unknown_error",
      "code" => "unknown_error",
      "fields" => [],
      "vars" => %{"uuid" => uuid}
    }
  end

  defp stringify_optional(nil), do: nil
  defp stringify_optional(value) when is_atom(value), do: Atom.to_string(value)
  defp stringify_optional(value) when is_binary(value), do: value
  defp stringify_optional(value), do: to_string(value)
end
