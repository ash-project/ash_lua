# SPDX-FileCopyrightText: 2026 ash_lua contributors <https://github.com/ash-project/ash_lua/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshLua.ErrorHints do
  @moduledoc false

  # Adds what would have worked to the two errors a script is most likely to
  # fix by guessing again: an unknown key in `input` and an unsortable field in
  # `sort`. Both lists come from the error itself, renamed to the names the
  # script uses: the inputs `NoSuchInput` names (plus the primary key, which
  # update and delete take from `input`), and the fields `UnsortableField`
  # says can be sorted on.
  #
  # A hint is added only when the error is about the operation the script
  # called. An error raised for another resource or action on the way (an
  # embedded type's inputs, a calculation's arguments, a field on a related
  # resource) keeps its plain rendering.

  alias Ash.Info.Manifest
  alias AshLua.FieldNames

  @did_you_mean_threshold 0.8

  @type context :: %{
          required(:resource) => module(),
          required(:action) => Manifest.Action.t(),
          optional(:input) => map() | nil,
          optional(:manifest) => Manifest.t()
        }

  @spec add(map(), term(), context() | nil) :: map()
  def add(
        rendered,
        %Ash.Error.Invalid.NoSuchInput{resource: resource, action: action_name} = error,
        %{resource: resource, action: %Manifest.Action{name: action_name} = action} = context
      ) do
    name = sent_key(context, error.input)
    valid_inputs = input_names(resource, action, error.inputs)
    did_you_mean = did_you_mean(name, valid_inputs)

    %{
      rendered
      | message: no_such_input_message(name, valid_inputs, did_you_mean),
        vars:
          rendered.vars
          |> Map.new()
          |> Map.merge(%{name: name, valid_inputs: valid_inputs, did_you_mean: did_you_mean})
    }
  end

  def add(
        rendered,
        %Ash.Error.Query.UnsortableField{resource: resource, sortable_fields: sortable_fields},
        %{resource: resource}
      ) do
    sortable_fields =
      sortable_fields
      |> Enum.reject(&needs_arguments?(resource, &1))
      |> Enum.map(&FieldNames.to_lua_field_name(resource, &1))
      |> Enum.sort()

    %{
      rendered
      | message: unsortable_field_message(sortable_fields),
        vars: rendered.vars |> Map.new() |> Map.put(:sortable_fields, sortable_fields)
    }
  end

  def add(rendered, _error, _context), do: rendered

  # A script's `sort` names each field on its own and can't pass a
  # calculation's arguments, so a calculation that needs one is left out.
  defp needs_arguments?(resource, name) do
    case Ash.Resource.Info.calculation(resource, name) do
      %{arguments: arguments} -> Enum.any?(arguments, &(is_nil(&1.default) and not &1.allow_nil?))
      nil -> false
    end
  end

  # The keys a script can put in `input`: the inputs the error names, plus the
  # primary key for update and delete, which the runtime takes out of `input`
  # to find the record. Ash names each input as an atom and, for create, update
  # and delete, as a string too.
  defp input_names(resource, action, inputs) do
    action_inputs =
      for input <- inputs, is_atom(input) do
        FieldNames.to_lua_input_name(resource, action.name, action.type, input)
      end

    primary_key_inputs =
      if action.type in [:update, :destroy] do
        resource
        |> Ash.Resource.Info.primary_key()
        |> Enum.map(&FieldNames.to_lua_field_name(resource, &1))
      else
        []
      end

    (action_inputs ++ primary_key_inputs)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # The key the script put in `input` for the one Ash refused: that key itself
  # when the script sent it, as it may for a renamed field's internal
  # spelling, and otherwise its Lua-facing name.
  defp sent_key(%{resource: resource, action: action} = context, refused) do
    refused = to_string(refused)
    sent = Enum.map(Map.keys(Map.get(context, :input) || %{}), &to_string/1)

    if refused in sent do
      refused
    else
      FieldNames.to_lua_input_name(resource, action.name, action.type, refused)
    end
  end

  defp did_you_mean(name, candidates) do
    candidates
    |> Enum.map(&{&1, String.jaro_distance(&1, name)})
    |> Enum.filter(fn {_candidate, score} -> score >= @did_you_mean_threshold end)
    |> Enum.sort_by(fn {candidate, score} -> {-score, candidate} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp no_such_input_message(name, [], _did_you_mean) do
    "no such input `#{name}`; this operation takes no inputs"
  end

  defp no_such_input_message(name, valid_inputs, []) do
    "no such input `#{name}`; valid inputs: #{code_list(valid_inputs, ", ")}"
  end

  defp no_such_input_message(name, valid_inputs, did_you_mean) do
    "no such input `#{name}`; did you mean #{code_list(did_you_mean, " or ")}? " <>
      "Valid inputs: #{code_list(valid_inputs, ", ")}"
  end

  defp unsortable_field_message([]) do
    "is not sortable; this record type has no sortable fields"
  end

  defp unsortable_field_message(sortable_fields) do
    "is not sortable; sortable fields: #{code_list(sortable_fields, ", ")}"
  end

  defp code_list(names, separator) do
    Enum.map_join(names, separator, &"`#{&1}`")
  end
end
