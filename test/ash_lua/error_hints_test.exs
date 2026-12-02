# SPDX-FileCopyrightText: 2026 ash_lua contributors <https://github.com/ash-project/ash_lua/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshLua.ErrorHintsTest do
  use ExUnit.Case, async: false

  alias AshLua.Test.Posts.Post
  alias AshLua.Test.Surface.Page

  # What `posts.post.create` accepts: every public writable attribute.
  @post_inputs ~w(
    author_id body content coordinates metadata price published
    schedule_config slug status tag title
  )

  # The fields of `posts.post` that Ash says can be sorted on. It leaves out
  # `schedule_config`, an embedded type, and `metadata`, a map.
  @post_sortable ~w(
    author_id body comment_count content coordinates id price
    published slug status tag title title_downcase title_prefixed
  )

  setup do
    {:ok, post} = Ash.create(Post, %{title: "hints"})
    {:ok, page} = Ash.create(Page, %{title: "hints"}, action: :create)
    %{post: post, page: page}
  end

  describe "no_such_input" do
    test "a create lists the inputs it takes and suggests the closest" do
      leaf =
        error_leaf(
          ~S|posts.post.create({ input = { title = "t", titel = "x" } })|,
          "no_such_input"
        )

      assert leaf["fields"] == ["titel"]
      assert leaf["vars"]["name"] == "titel"
      assert leaf["vars"]["valid_inputs"] == @post_inputs
      assert leaf["vars"]["did_you_mean"] == ["title"]

      assert leaf["message"] ==
               "no such input `titel`; did you mean `title`? Valid inputs: " <>
                 Enum.map_join(@post_inputs, ", ", &"`#{&1}`")
    end

    test "an update also lists the primary key", %{post: post} do
      leaf =
        error_leaf(
          ~s|posts.post.update({ input = { id = "#{post.id}", titel = "x" } })|,
          "no_such_input"
        )

      assert leaf["vars"]["valid_inputs"] == Enum.sort(["id" | @post_inputs])
      assert leaf["vars"]["did_you_mean"] == ["title"]
    end

    test "an update that accepts nothing lists only the primary key", %{post: post} do
      leaf =
        error_leaf(
          ~s|posts.post.publish({ input = { id = "#{post.id}", published = true } })|,
          "no_such_input"
        )

      assert leaf["vars"]["valid_inputs"] == ["id"]
      assert leaf["vars"]["did_you_mean"] == []
      assert leaf["message"] == "no such input `published`; valid inputs: `id`"
    end

    test "a delete lists the primary key", %{post: post} do
      leaf =
        error_leaf(
          ~s|posts.post.destroy({ input = { id = "#{post.id}", nope = 1 } })|,
          "no_such_input"
        )

      assert leaf["vars"]["valid_inputs"] == ["id"]
    end

    test "a read lists its arguments" do
      leaf =
        error_leaf(
          ~S|posts.post.search({ input = { limt = 5 } })|,
          "no_such_input"
        )

      assert leaf["vars"]["valid_inputs"] == ["limit"]
      assert leaf["vars"]["did_you_mean"] == ["limit"]
    end

    test "a read without arguments says it takes no inputs, on the operation path too" do
      for call <- [
            ~S|posts.post.read({ input = { limit = 5 } })|,
            ~S|posts.post.read({ input = { limit = 5 }, operation = "count" })|
          ] do
        leaf = error_leaf(call, "no_such_input")

        assert leaf["vars"]["valid_inputs"] == []
        assert leaf["vars"]["did_you_mean"] == []
        assert leaf["message"] == "no such input `limit`; this operation takes no inputs"
      end
    end

    test "a generic action lists its arguments" do
      leaf =
        error_leaf(
          ~S|posts.post.word_count({ input = { txt = "a b" } })|,
          "no_such_input"
        )

      assert leaf["vars"]["valid_inputs"] == ["text"]
      assert leaf["vars"]["did_you_mean"] == ["text"]
    end

    test "a renamed field is named as the script sent it" do
      leaf =
        error_leaf(
          ~S|surface.page_create({ input = { headline = "x", bodyText = "y" } })|,
          "no_such_input"
        )

      assert leaf["fields"] == ["bodyText"]
      assert leaf["vars"]["name"] == "bodyText"
      assert leaf["vars"]["valid_inputs"] == ["featured", "headline"]
      assert leaf["message"] == "no such input `bodyText`; valid inputs: `featured`, `headline`"
    end

    test "suggestions and valid inputs use renamed fields" do
      leaf =
        error_leaf(
          ~S|surface.page_create({ input = { headline = "x", featurd = true } })|,
          "no_such_input"
        )

      assert leaf["vars"]["valid_inputs"] == ["featured", "headline"]
      assert leaf["vars"]["did_you_mean"] == ["featured"]
    end

    test "a renamed field's internal spelling is named as the script sent it" do
      leaf =
        error_leaf(
          ~S|surface.page_list({ input = { title = "x" } })|,
          "no_such_input"
        )

      assert leaf["vars"]["name"] == "title"
      assert leaf["message"] == "no such input `title`; this operation takes no inputs"
    end

    test "a renamed field sent to a read is named as the script sent it" do
      leaf =
        error_leaf(
          ~S|surface.page_list({ input = { headline = "x" } })|,
          "no_such_input"
        )

      assert leaf["fields"] == ["headline"]
      assert leaf["vars"]["name"] == "headline"
      assert leaf["vars"]["valid_inputs"] == []
      assert leaf["message"] == "no such input `headline`; this operation takes no inputs"
    end

    test "suggestions and valid inputs use renamed arguments" do
      leaf =
        error_leaf(
          ~S|surface.page_summarize({ input = { headline = "x" } })|,
          "no_such_input"
        )

      assert leaf["vars"]["valid_inputs"] == ["headlineText"]
      assert leaf["vars"]["did_you_mean"] == ["headlineText"]
    end

    test "valid inputs match the input rows the docs list", %{post: post, page: page} do
      for {callable, extra} <- [
            {"posts.post.create", ""},
            {"posts.post.update", ~s|id = "#{post.id}",|},
            {"posts.post.publish", ~s|id = "#{post.id}",|},
            {"posts.post.destroy", ~s|id = "#{post.id}",|},
            {"posts.post.search", ""},
            {"posts.post.word_count", ""},
            {"surface.page_create", ""},
            {"surface.page_rename", ~s|id = "#{page.id}",|},
            {"surface.page_summarize", ""}
          ] do
        leaf =
          error_leaf(
            "#{callable}({ input = { #{extra} not_an_input = 1 } })",
            "no_such_input"
          )

        assert leaf["vars"]["valid_inputs"] == documented_inputs(callable), callable
      end
    end

    test "an unknown key inside an embedded value keeps the plain rendering" do
      leaf =
        error_leaf(
          ~S|posts.post.create({ input = { title = "t", schedule_config = { cadense = "daily" } } })|,
          "no_such_input"
        )

      assert leaf["message"] == "no such input `cadense`"
      refute Map.has_key?(leaf["vars"], "valid_inputs")
    end
  end

  describe "unsortable_field" do
    test "lists the fields that can be sorted on" do
      leaf =
        error_leaf(
          ~S|posts.post.read({ sort = "comments" })|,
          "unsortable_field"
        )

      assert leaf["fields"] == ["comments"]
      assert leaf["vars"]["sortable_fields"] == @post_sortable

      assert leaf["message"] ==
               "is not sortable; sortable fields: " <>
                 Enum.map_join(@post_sortable, ", ", &"`#{&1}`")
    end

    test "every field it lists can be sorted on" do
      leaf =
        error_leaf(
          ~S|posts.post.read({ sort = "schedule_config" })|,
          "unsortable_field"
        )

      refute "schedule_config" in leaf["vars"]["sortable_fields"]

      # A second record, so each sort compares something.
      {:ok, _} = Ash.create(Post, %{title: "more hints", published: true})

      for field <- leaf["vars"]["sortable_fields"] do
        assert {:ok, %{error: nil}} =
                 AshLua.Eval.run(
                   ~s|local r, err = posts.post.read({ sort = "#{field}" }) return r, err|,
                   otp_app: :ash_lua
                 ),
               field
      end
    end

    test "lists the fields on the operation path too" do
      leaf =
        error_leaf(
          ~S|posts.post.read({ sort = "comments", operation = "count" })|,
          "unsortable_field"
        )

      assert leaf["vars"]["sortable_fields"] == @post_sortable
    end

    test "names and lists renamed fields" do
      leaf =
        error_leaf(
          ~S|surface.page_list({ sort = "-bodyText" })|,
          "unsortable_field"
        )

      assert leaf["fields"] == ["bodyText"]
      assert leaf["vars"]["sortable_fields"] == ["featured", "headline", "id"]
      assert leaf["message"] == "is not sortable; sortable fields: `featured`, `headline`, `id`"
    end

    test "an unsortable field on a related resource keeps the plain rendering" do
      leaf =
        error_leaf(
          ~S|posts.comment.read({ sort = "post.schedule_config" })|,
          "unsortable_field"
        )

      assert leaf["message"] == "is not sortable"
      refute Map.has_key?(leaf["vars"], "sortable_fields")
    end
  end

  describe "AshLua.Encoder.encode_error/2" do
    setup do
      {:ok, manifest} = AshLua.Surface.for_otp_app(:ash_lua)
      {:ok, entrypoint} = AshLua.Surface.find_entrypoint(manifest, "posts.post.create")

      error =
        Ash.Error.Invalid.NoSuchInput.exception(
          resource: Post,
          action: :create,
          input: "titel",
          inputs: Ash.Resource.Info.action_inputs(Post, :create)
        )

      %{manifest: manifest, entrypoint: entrypoint, error: error}
    end

    test "adds the hint for the called operation", context do
      call = %{
        manifest: context.manifest,
        resource: Post,
        action: context.entrypoint.action
      }

      assert %{"errors" => [leaf]} = AshLua.Encoder.encode_error(context.error, call)
      assert leaf["vars"]["valid_inputs"] == @post_inputs
    end

    test "orders suggestions best first and drops those under the cutoff", context do
      # Jaro distance to "titel": title 0.933, titled and titles 0.878 (a tie,
      # broken by name), titlebar 0.808, titular 0.790, body below 0.5.
      inputs = ~w(body title titled titles titlebar titular)a
      error = %{context.error | inputs: inputs}
      call = %{manifest: context.manifest, resource: Post, action: context.entrypoint.action}

      assert %{"errors" => [leaf]} = AshLua.Encoder.encode_error(error, call)
      assert leaf["vars"]["did_you_mean"] == ["title", "titled", "titles", "titlebar"]
      assert leaf["vars"]["valid_inputs"] == Enum.sort(Enum.map(inputs, &Atom.to_string/1))
    end

    test "keeps the plain rendering without a call or for another operation", context do
      other_action = %{context.entrypoint.action | name: :update, type: :update}

      for call <- [
            nil,
            %{manifest: context.manifest, resource: Post, action: other_action}
          ] do
        assert %{"errors" => [leaf]} = AshLua.Encoder.encode_error(context.error, call)
        assert leaf["message"] == "no such input `titel`"
        refute Map.has_key?(leaf["vars"], "valid_inputs")
      end
    end
  end

  # Runs one Lua call and returns its first error with the given code.
  defp error_leaf(call, code) do
    assert {:ok, %{result: nil, error: err}} =
             AshLua.Eval.run("local r, err = #{call} return r, err", otp_app: :ash_lua)

    Enum.find(err["errors"], &(&1["code"] == code)) ||
      flunk("expected a #{code} error, got: #{inspect(err)}")
  end

  defp documented_inputs(callable) do
    {:ok, md} = AshLua.Docs.callable_doc([otp_app: :ash_lua], callable)

    ~r/^\| `input\.([^`]+)` \|/m
    |> Regex.scan(md, capture: :all_but_first)
    |> List.flatten()
    |> Enum.sort()
  end
end
