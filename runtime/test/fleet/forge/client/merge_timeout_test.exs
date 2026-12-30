defmodule Fleet.Forge.Client.MergeTimeoutTest do
  @moduledoc """
  The merge call's own receive delay, and the `manually-merged` marking of a PR whose base already
  holds its head. Requests go to a Req adapter double that records the method, the path, the body
  and the `receive_timeout` each request carries — what Req hands to its HTTP client — and answers
  from a script. Nothing here reaches a forge: Gitea's answers are the doubles' own.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Fleet.Forge.Client, as: ForgeClient

  @base_sha String.duplicate("b", 40)

  # `answers` maps `{method, path}` to `{status, body}` or a list of them, served in turn; any other
  # request is answered 200 `%{}`.
  defp adapter(answers) do
    pid = self()
    {:ok, script} = Agent.start_link(fn -> answers end)

    fn request ->
      path = request.url.path
      send(pid, {:sent, request.method, path, request.options[:receive_timeout], json(request)})

      {status, body} = Agent.get_and_update(script, &next_answer(&1, {request.method, path}))
      {request, Req.Response.new(status: status, body: body)}
    end
  end

  defp next_answer(answers, key) do
    case Map.get(answers, key) do
      [one] -> {one, answers}
      [one | rest] -> {one, Map.put(answers, key, rest)}
      {_status, _body} = one -> {one, answers}
      nil -> {{200, %{}}, answers}
    end
  end

  defp json(request), do: request.options[:json]

  defp opts(answers, extra \\ []) do
    [base_url: "http://fake.test", token: "t", req_options: [adapter: adapter(answers)] ++ extra]
  end

  defp sent do
    receive do
      {:sent, method, path, timeout, body} -> [{method, path, timeout, body} | sent()]
    after
      0 -> []
    end
  end

  @pull "/api/v1/repos/fleet/p/pulls/7"
  @merge "/api/v1/repos/fleet/p/pulls/7/merge"
  @repo "/api/v1/repos/fleet/p"

  describe "the merge call has its own delay (criterion 4)" do
    test "longer than the 10 s of the reads, by default" do
      assert ForgeClient.merge_receive_timeout([]) > 10_000

      assert :ok =
               ForgeClient.merge_pr("fleet/p", 7, opts(%{{:get, @pull} => {200, %{}}}))

      requests = sent()
      assert [{:post, @merge, merge_timeout, _}] = Enum.filter(requests, &(elem(&1, 0) == :post))
      assert merge_timeout == ForgeClient.merge_receive_timeout([])
      assert {:get, @pull, 10_000, nil} in requests
    end

    test "a global `receive_timeout` in :req_options does not shorten it; the other calls keep it" do
      assert :ok =
               ForgeClient.merge_pr(
                 "fleet/p",
                 7,
                 opts(%{{:get, @pull} => {200, %{}}}, receive_timeout: 5_000)
               )

      requests = sent()

      assert {:post, @merge, ForgeClient.merge_receive_timeout([]), %{"do" => "merge"}} in requests

      assert {:get, @pull, 5_000, nil} in requests
    end

    test "set by configuration: the call's option, else :pilot_forge" do
      assert :ok =
               ForgeClient.merge_pr(
                 "fleet/p",
                 7,
                 opts(%{}, receive_timeout: 5_000) ++ [merge_receive_timeout: 45_000]
               )

      assert {:post, @merge, 45_000, %{"do" => "merge"}} in sent()
      assert ForgeClient.merge_receive_timeout(merge_receive_timeout: 45_000) == 45_000

      assert ForgeClient.merge_receive_timeout(merge_receive_timeout: 0) ==
               ForgeClient.merge_receive_timeout([])
    end

    test "the 405 retries keep it too" do
      answers = %{
        {:post, @merge} => [
          {405, %{"message" => "Please try again later"}},
          {200, %{}}
        ],
        {:get, @pull} => {200, %{"mergeable" => true}}
      }

      assert :ok =
               ForgeClient.merge_pr(
                 "fleet/p",
                 7,
                 opts(answers, receive_timeout: 5_000) ++ [merge_retry_delay_ms: 0]
               )

      posts = for {:post, @merge, timeout, _} <- sent(), do: timeout
      assert posts == List.duplicate(ForgeClient.merge_receive_timeout([]), 2)
    end
  end

  describe "marking a PR merged on a commit of its base (criterion 2)" do
    test "the setting off: turned on, the PR marked on the commit, the setting put back off" do
      answers = %{{:get, @repo} => {200, %{"allow_manual_merge" => false}}}

      assert :ok = ForgeClient.mark_pr_merged_manually("fleet/p", 7, @base_sha, opts(answers))

      assert [
               {:get, @repo, _, nil},
               {:patch, @repo, _, %{"allow_manual_merge" => true, "has_pull_requests" => true}},
               {:post, @merge, _, %{"do" => "manually-merged", "merge_commit_id" => @base_sha}},
               {:patch, @repo, _, %{"allow_manual_merge" => false, "has_pull_requests" => true}}
             ] = sent()
    end

    test "the setting already on: marked, the setting left as it was" do
      answers = %{{:get, @repo} => {200, %{"allow_manual_merge" => true}}}

      assert :ok = ForgeClient.mark_pr_merged_manually("fleet/p", 7, @base_sha, opts(answers))

      assert [{:get, @repo, _, nil}, {:post, @merge, _, %{"do" => "manually-merged"}}] = sent()
    end

    test "the marking refused: its answer returned, and the setting put back off all the same" do
      answers = %{
        {:get, @repo} => {200, %{"allow_manual_merge" => false}},
        {:post, @merge} => {422, %{"message" => "Wrong commit ID"}}
      }

      assert {:error, {:http, 422, %{"message" => "Wrong commit ID"}}} =
               ForgeClient.mark_pr_merged_manually("fleet/p", 7, @base_sha, opts(answers))

      assert {:patch, @repo, _, %{"allow_manual_merge" => false, "has_pull_requests" => true}} =
               List.last(sent())
    end

    test "turning it on fails: not marked, and put back off (the write may have landed)" do
      answers = %{
        {:get, @repo} => {200, %{"allow_manual_merge" => false}},
        {:patch, @repo} => [{403, %{"message" => "admin required"}}, {200, %{}}]
      }

      assert {:error, {:manual_merge_not_allowed, {:http, 403, _}}} =
               ForgeClient.mark_pr_merged_manually("fleet/p", 7, @base_sha, opts(answers))

      requests = sent()
      refute Enum.any?(requests, &match?({:post, _, _, _}, &1))
      assert {:patch, @repo, _, %{"allow_manual_merge" => false}} = List.last(requests)
    end

    test "putting it back fails: retried, then said at error level" do
      answers = %{
        {:get, @repo} => {200, %{"allow_manual_merge" => false}},
        {:patch, @repo} => [{200, %{}}, {500, "x"}, {500, "x"}, {500, "x"}]
      }

      log =
        capture_log(fn ->
          assert :ok =
                   ForgeClient.mark_pr_merged_manually("fleet/p", 7, @base_sha, opts(answers))
        end)

      assert length(for {:patch, _, _, _} <- sent(), do: :patch) == 4
      assert log =~ "allow_manual_merge LEFT ON"
    end

    test "a setting that cannot be read: nothing written" do
      answers = %{{:get, @repo} => {200, %{"name" => "p"}}}

      assert {:error, {:manual_merge_setting_unreadable, _}} =
               ForgeClient.mark_pr_merged_manually("fleet/p", 7, @base_sha, opts(answers))

      assert [{:get, @repo, _, nil}] = sent()
    end

    test "a commit that is not a full sha: refused before any request" do
      assert {:error, {:invalid_merge_commit_id, "main"}} =
               ForgeClient.mark_pr_merged_manually("fleet/p", 7, "main", opts(%{}))

      assert sent() == []
    end
  end
end
