# SPDX-FileCopyrightText: 2026 ash_lua contributors <https://github.com/ash-project/ash_lua/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshLua.ErrorHints do
  @moduledoc false

  # Adds what would have worked to the two errors a script is most likely to
  # fix by guessing again: an unknown key in `input` and an unsortable field in
  # `sort`. The input list is the docs' Input table for the operation (its
  # inputs, plus the primary key for update and delete). The sortable list is
  # the resource's fields that Ash's own sort check accepts. Both use the names
  # the script uses.
  #
  # A hint is added only when the error is about the operation the script
  # called. An error raised for another resource or action on the way (an
  # embedded type's inputs, a calculation's arguments, a field on a related
  # resource) keeps its plain rendering.

  alias Ash.Info.Manifest
  alias AshLua.FieldNames

  @did_you_mean_threshold 0.8

  @type context :: %{
          required(:manifest) => Manifest.t(),
          required(:resource) => module(),
          required(:action) => Manifest.Action.t(),
          optional(:input) => map() | nil
        }

  @spec add(map(), term(), context() | nil) :: map()
  def add(
        rendered,
        %Ash.Error.Invalid.NoSuchInput{resource: resource, action: action_name} = error,
        %{resource: resource, action: %Manifest.Action{name: action_name}} = context
      ) do
    name = sent_key(context, error.input)
    valid_inputs = input_names(context)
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
        %Ash.Error.Query.UnsortableField{resource: resource},
        %{resource: resource} = context
      ) do
    case sortable_field_names(context) do
      nil ->
        rendered

      sortable_fields ->
        %{
          rendered
          | message: unsortable_field_message(sortable_fields),
            vars: rendered.vars |> Map.new() |> Map.put(:sortable_fields, sortable_fields)
        }
    end
  end

  def add(rendered, _error, _context), do: rendered

  # The keys a script can put in `input`: the operation's inputs, plus the
  # primary key for update and delete, which the runtime takes out of `input`
  # to find the record. The same rows as the Input table in the docs.
  defp input_names(%{manifest: manifest, resource: resource, action: action}) do
    action_inputs =
      Enum.map(action.inputs || [], fn input ->
        FieldNames.to_lua_input_name(resource, action.name, action.type, input.name)
      end)

    primary_key_inputs =
      case {action.type, manifest_resource(manifest, resource)} do
        {type, %Manifest.Resource{primary_key: primary_key}} when type in [:update, :destroy] ->
          Enum.map(primary_key, &FieldNames.to_lua_field_name(resource, &1))

        _ ->
          []
      end

    (action_inputs ++ primary_key_inputs)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # The key the script put in `input` for the one Ash refused. That is usually
  # the Lua-facing name, but a renamed field's internal spelling is accepted
  # as a key too, so find it among the keys that were sent. Without them, use
  # the Lua-facing name.
  defp sent_key(%{input: %{} = input, resource: resource, action: action}, refused) do
    refused = to_string(refused)

    sent =
      input
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.filter(&(internal_key(resource, action, &1) == refused))

    cond do
      refused in sent -> refused
      sent != [] -> Enum.min(sent)
      true -> FieldNames.to_lua_input_name(resource, action.name, action.type, refused)
    end
  end

  defp sent_key(%{resource: resource, action: action}, refused) do
    FieldNames.to_lua_input_name(resource, action.name, action.type, refused)
  end

  defp internal_key(resource, action, key) do
    resource
    |> FieldNames.to_internal_action_input(action, %{key => nil})
    |> Map.keys()
    |> Enum.map(&to_string/1)
    |> List.first()
  end

  # The fields the script can see that Ash's own sort check accepts, so every
  # name listed works on its own in `sort`. The manifest's `sortable?` flag
  # alone would also let through fields whose type cannot be sorted, such as
  # embedded types.
  defp sortable_field_names(%{manifest: manifest, resource: resource}) do
    case manifest_resource(manifest, resource) do
      nil ->
        nil

      manifest_resource ->
        manifest_resource
        |> Manifest.Resource.all_fields()
        |> Enum.filter(&sortable_input?(resource, &1.name))
        |> Enum.map(&FieldNames.to_lua_field_name(resource, &1.name))
        |> Enum.sort()
    end
  end

  # `Ash.Sort.parse_input/2` is what `Ash.Query.sort_input/2` runs on a
  # script's `sort`. The runtime treats a raise from it as an invalid sort, so
  # a raise here means the field is not offered.
  defp sortable_input?(resource, name) do
    match?({:ok, _}, Ash.Sort.parse_input(resource, [Atom.to_string(name)]))
  rescue
    _ -> false
  end

  defp manifest_resource(%Manifest{resources: resources}, resource) do
    Enum.find(resources, &(&1.module == resource))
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
