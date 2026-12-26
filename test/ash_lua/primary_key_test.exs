# SPDX-FileCopyrightText: 2026 ash_lua contributors <https://github.com/ash-project/ash_lua/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshLua.PrimaryKeyTest do
  use ExUnit.Case, async: false

  alias AshLua.Test.Posts.Post
  alias AshLua.Test.PrimaryKeys.OrgNote
  alias AshLua.Test.PrimaryKeys.Pair

  setup do
    posts =
      for title <- ~w(first second third) do
        Ash.create!(Post, %{title: title}, action: :create)
      end

    %{posts: posts}
  end

  # Every post's title by id. Other tests leave posts behind, so the checks
  # compare the whole table before and after a call.
  defp snapshot, do: Post |> Ash.read!() |> Map.new(&{&1.id, &1.title})

  defp run(call, opts \\ [otp_app: :ash_lua]) do
    {:ok, %{result: result, error: error}} =
      AshLua.Eval.run("local r, err = #{call} return r, err", opts)

    {result, error}
  end

  defp error_leaf({nil, %{"errors" => [leaf]}}), do: leaf

  defp error_codes({nil, %{"errors" => leaves}}),
    do: Enum.map(leaves, &{&1["code"], &1["fields"]})

  describe "an update" do
    test "without the primary key is refused and changes nothing" do
      before = snapshot()

      result = run(~S|posts.post.update({ input = { title = "changed" } })|)
      leaf = error_leaf(result)

      assert {nil, %{"class" => "invalid"}} = result
      assert leaf["code"] == "required"
      assert leaf["fields"] == ["id"]
      assert snapshot() == before
    end

    test "with a table as the primary key is refused and changes nothing", %{posts: [first | _]} do
      before = snapshot()

      leaf =
        error_leaf(
          run(
            ~s|posts.post.update({ input = { id = { not_eq = "#{first.id}" }, title = "changed" } })|
          )
        )

      assert leaf["code"] == "invalid_primary_key"
      assert snapshot() == before
    end

    test "with a value that is not a primary key is refused" do
      before = snapshot()

      leaf =
        error_leaf(
          run(~S|posts.post.update({ input = { id = "not-a-uuid", title = "changed" } })|)
        )

      assert leaf["code"] == "invalid_primary_key"
      assert snapshot() == before
    end

    test "with an unknown primary key is not found" do
      before = snapshot()

      result =
        run(
          ~S|posts.post.update({ input = { id = "00000000-0000-0000-0000-000000000000", title = "x" } })|
        )

      leaf = error_leaf(result)

      assert {nil, %{"class" => "invalid"}} = result
      assert leaf["code"] == "not_found"
      assert snapshot() == before
    end

    test "with the primary key changes only that record", %{posts: [_, second, _]} do
      before = snapshot()

      assert {%{"title" => "changed"}, nil} =
               run(
                 ~s|posts.post.update({ input = { id = "#{second.id}", title = "changed" }, fields = { "title" } })|
               )

      assert snapshot() == Map.put(before, second.id, "changed")
    end
  end

  describe "a delete" do
    test "without the primary key is refused and deletes nothing" do
      before = snapshot()

      leaf = error_leaf(run(~S|posts.post.destroy({})|))

      assert leaf["code"] == "required"
      assert leaf["fields"] == ["id"]
      assert snapshot() == before
    end

    test "with a table as the primary key is refused and deletes nothing" do
      before = snapshot()

      leaf = error_leaf(run(~S|posts.post.destroy({ input = { id = { is_nil = false } } })|))

      assert leaf["code"] == "invalid_primary_key"
      assert snapshot() == before
    end

    test "with the primary key deletes only that record", %{posts: [first | _]} do
      before = snapshot()

      assert {_result, nil} = run(~s|posts.post.destroy({ input = { id = "#{first.id}" } })|)

      assert snapshot() == Map.delete(before, first.id)
    end

    test "with an unknown primary key is not found" do
      before = snapshot()

      result =
        run(~S|posts.post.destroy({ input = { id = "00000000-0000-0000-0000-000000000000" } })|)

      leaf = error_leaf(result)

      assert {nil, %{"class" => "invalid"}} = result
      assert leaf["code"] == "not_found"
      assert snapshot() == before
    end
  end

  test "update and destroy on a missing id use the same error class as get" do
    {:error, get_error} = Ash.get(Post, "00000000-0000-0000-0000-000000000000")
    get_class = AshLua.Encoder.encode_error(get_error)["class"]

    {nil, update_error} =
      run(
        ~S|posts.post.update({ input = { id = "00000000-0000-0000-0000-000000000000", title = "x" } })|
      )

    {nil, destroy_error} =
      run(~S|posts.post.destroy({ input = { id = "00000000-0000-0000-0000-000000000000" } })|)

    assert get_class == "invalid"
    assert update_error["class"] == get_class
    assert destroy_error["class"] == get_class
  end

  describe "a composite primary key" do
    @pairs [otp_app: :ash_lua_primary_keys]

    defp pairs, do: Pair |> Ash.read!() |> Map.new(&{{&1.a, &1.b}, &1.title})

    setup do
      for {a, b} <- [{"x", 1}, {"x", 2}, {"y", 1}] do
        Ash.create!(Pair, %{a: a, b: b, title: "#{a}#{b}"})
      end

      :ok
    end

    test "with one field missing is refused and changes nothing" do
      before = pairs()

      assert error_codes(
               run(
                 ~S|primary_keys.pair.update({ input = { a = "x", title = "changed" } })|,
                 @pairs
               )
             ) ==
               [{"required", ["b"]}]

      assert error_codes(run(~S|primary_keys.pair.destroy({ input = { b = 1 } })|, @pairs)) ==
               [{"required", ["a"]}]

      assert pairs() == before
    end

    test "with every field missing names each of them" do
      assert error_codes(
               run(~S|primary_keys.pair.update({ input = { title = "changed" } })|, @pairs)
             ) ==
               [{"required", ["a"]}, {"required", ["b"]}]
    end

    test "with every field changes only that record" do
      before = pairs()

      assert {%{"title" => "changed"}, nil} =
               run(
                 ~S|primary_keys.pair.update({ input = { a = "x", b = 2, title = "changed" }, fields = { "title" } })|,
                 @pairs
               )

      assert pairs() == Map.put(before, {"x", 2}, "changed")
    end
  end

  describe "a primary key that includes the tenant attribute" do
    defp org_notes, do: OrgNote |> Ash.read!(tenant: "org1") |> Map.new(&{&1.id, &1.title})

    setup do
      %{note: Ash.create!(OrgNote, %{title: "note"}, tenant: "org1")}
    end

    test "is found by the rest of the key, since the tenant names that field", %{note: note} do
      before = org_notes()

      assert {%{"title" => "changed"}, nil} =
               run(
                 ~s|primary_keys.org_note.update({ input = { id = "#{note.id}", title = "changed" }, fields = { "title" } })|,
                 otp_app: :ash_lua_primary_keys,
                 tenant: "org1"
               )

      assert org_notes() == Map.put(before, note.id, "changed")
    end

    test "in another tenant is not found", %{note: note} do
      before = org_notes()

      assert [{"not_found", _}] =
               error_codes(
                 run(
                   ~s|primary_keys.org_note.update({ input = { id = "#{note.id}", title = "changed" } })|,
                   otp_app: :ash_lua_primary_keys,
                   tenant: "org2"
                 )
               )

      assert org_notes() == before
    end

    test "without the rest of the key is refused" do
      before = org_notes()

      assert error_codes(
               run(~S|primary_keys.org_note.update({ input = { title = "changed" } })|,
                 otp_app: :ash_lua_primary_keys,
                 tenant: "org1"
               )
             ) == [{"required", ["id"]}]

      assert org_notes() == before
    end
  end
end
