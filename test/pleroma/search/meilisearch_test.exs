# Pleroma: A lightweight social networking server
# Copyright © 2017-2021 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Search.MeilisearchTest do
  use Pleroma.DataCase, async: false
  @moduletag :mocked
  use Oban.Testing, repo: Pleroma.Repo

  import Pleroma.Factory
  import Tesla.Mock
  import Mock

  alias Pleroma.Object
  alias Pleroma.Search.Meilisearch
  alias Pleroma.Web.CommonAPI
  alias Pleroma.Workers.SearchIndexingWorker

  defp mock_single_search_result(query, hits, status \\ 200) do
    # Mock the HTTP response for a meilisearch search
    Tesla.Mock.mock(fn
      %{
        method: :post,
        url: "http://127.0.0.1:7700/indexes/objects/search",
        body: body
      } ->
        case Jason.decode!(body) do
          # If we search for "swamp", we get the mocked post
          %{"q" => ^query} ->
            json(%{"hits" => hits}, status: status)

          # Otherwise, we get no hits
          _ ->
            json(%{"hits" => []}, status: 200)
        end
    end)
  end

  defp to_search_data(object_or_activity) do
    Meilisearch.object_to_search_data(Object.normalize(object_or_activity))
  end

  describe "meilisearch" do
    setup do: clear_config([Pleroma.Search, :module], Meilisearch)

    setup_with_mocks(
      [
        {Meilisearch, [:passthrough],
         [
           add_to_index: fn a -> passthrough([a]) end,
           remove_from_index: fn a -> passthrough([a]) end,
           meili_put: fn u, a -> passthrough([u, a]) end
         ]}
      ],
      context
    ) do
      Tesla.Mock.mock(fn env -> apply(HttpRequestMock, :request, [env]) end)
      {:ok, context}
    end

    test "search finds something, with a logged in user" do
      # Mock a user and an activity
      user = insert(:user)

      {:ok, activity} =
        CommonAPI.post(
          user,
          %{
            status: "guys i just don&#39;t wanna leave the swamp",
            visibility: "public"
          }
        )

      mock_single_search_result("swamp", [to_search_data(activity)])

      # Assume we got 1 result and unpack it. It should match.
      [result] = Meilisearch.search(user, "swamp", limit: 40)

      assert result.id == activity.id
    end

    test "search finds something, when unauthenticated" do
      # Mock a user and an activity
      user = insert(:user)

      {:ok, activity} =
        CommonAPI.post(
          user,
          %{
            status: "guys i just don&#39;t wanna leave the swamp",
            visibility: "public"
          }
        )

      mock_single_search_result("swamp", [to_search_data(activity)])

      # Assume we got 1 result and unpack it. It should match.
      # But this time, there is no user.
      [result] = Meilisearch.search(nil, "swamp", limit: 40)

      assert result.id == activity.id
    end

    test "search finds a post by its AP ID" do
      note = insert(:note, text: "not self referencing!")
      create = insert(:note_activity, note: note)

      user = insert(:user, local: true)

      mock_single_search_result(note.data["id"], [])

      for u <- [nil, user] do
        [result] = Meilisearch.search(u, note.data["id"], limit: 5)
        assert result.id == create.id
      end
    end

    test "indexes a local post on creation" do
      user = insert(:user)

      mock(fn
        %{method: :put, url: "http://127.0.0.1:7700/indexes/objects/documents", body: body} ->
          assert match?(
                   [%{"content" => "guys i just don&#39;t wanna leave the swamp"}],
                   Jason.decode!(body)
                 )

          json(%{taskUid: 1})
      end)

      {:ok, activity} =
        CommonAPI.post(user, %{
          status: "guys i just don't wanna leave the swamp",
          visibility: "public"
        })

      args = %{"op" => "add_to_index", "activity" => activity.id}

      assert_enqueued(
        worker: SearchIndexingWorker,
        args: args
      )

      assert :ok = perform_job(SearchIndexingWorker, args)

      assert_called(Meilisearch.add_to_index(activity))
    end

    test "doesn't index posts that are not public" do
      user = insert(:user)

      Enum.each(["private", "direct"], fn visibility ->
        {:ok, activity} =
          CommonAPI.post(user, %{
            status: "guys i just don't wanna leave the swamp",
            visibility: visibility
          })

        args = %{"op" => "add_to_index", "activity" => activity.id}

        assert_enqueued(worker: SearchIndexingWorker, args: args)
        assert :ok = perform_job(SearchIndexingWorker, args)

        assert_not_called(Meilisearch.meili_put(:_))
      end)

      history = call_history(Meilisearch)
      assert Enum.count(history) == 2
    end

    test "deletes posts from index when deleted locally" do
      user = insert(:user)

      mock(fn
        %{method: :put, url: "http://127.0.0.1:7700/indexes/objects/documents", body: body} ->
          assert match?(
                   [%{"content" => "guys i just don&#39;t wanna leave the swamp"}],
                   Jason.decode!(body)
                 )

          json(%{taskUid: 1})

        %{method: :delete, url: "http://127.0.0.1:7700/indexes/objects/documents/" <> id} ->
          assert String.length(id) > 1
          json(%{taskUid: 2})
      end)

      {:ok, activity} =
        CommonAPI.post(user, %{
          status: "guys i just don't wanna leave the swamp",
          visibility: "public"
        })

      args = %{"op" => "add_to_index", "activity" => activity.id}
      assert_enqueued(worker: SearchIndexingWorker, args: args)
      assert :ok = perform_job(SearchIndexingWorker, args)

      {:ok, _} = CommonAPI.delete(activity.id, user)

      delete_args = %{"op" => "remove_from_index", "object" => activity.object.id}
      assert_enqueued(worker: SearchIndexingWorker, args: delete_args)
      assert :ok = perform_job(SearchIndexingWorker, delete_args)

      assert_called(Meilisearch.remove_from_index(:_))
    end
  end
end
