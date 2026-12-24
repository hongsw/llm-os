defmodule LlmOs.TaskTest do
  @moduledoc """
  The completion judge on the task examples (specs/task/examples,
  docs/task-judge.ko.md), through the HTTP API in gateway mode against a
  fake upstream model.

  (a) temperature 0.2: a call the contract forbids is refused before any
  approval and its "done" is marked; the next attempt is approved, applied,
  logged under the task's id and judged done.

  (b) TTFT median: the machine judges its own part (health, no setting
  change since start) and leaves the file and aggregate predicates to an
  external judge. A reference external judge for those two kinds is in this
  file, on a temporary workspace: it is the boundary, not part of llm-os.
  """
  # The boot settings live in one OS environment variable, hence no async.
  use ExUnit.Case

  defmodule Upstream do
    @moduledoc false
    import Plug.Conn

    def init(test), do: test

    # What the model does depends on the first user message.
    def call(conn, test) do
      {:ok, body, conn} = read_body(conn)
      req = JSON.decode!(body)
      send(test, {:round, req})
      last = List.last(req["messages"])
      first = hd(req["messages"])["content"]

      call = fn args ->
        %{
          "role" => "assistant",
          "content" => nil,
          "tool_calls" => [
            %{
              "id" => "c1",
              "type" => "function",
              "function" => %{"name" => "llmos_set_generation", "arguments" => args}
            }
          ]
        }
      end

      msg =
        cond do
          last["role"] == "tool" ->
            %{"role" => "assistant", "content" => "I have changed the temperature to 0.2."}

          first =~ "with max" ->
            call.(~s({"temperature": 0.2, "max_tokens": 300}))

          first =~ "to 0.5" ->
            call.(~s({"temperature": 0.5}))

          true ->
            call.(~s({"temperature": 0.2}))
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        JSON.encode!(%{
          "id" => "x",
          "model" => "up-model",
          "choices" => [%{"index" => 0, "message" => msg, "finish_reason" => "stop"}],
          "usage" => %{"prompt_tokens" => 7, "completion_tokens" => 3, "total_tokens" => 10}
        })
      )
    end
  end

  @token "s3cret"
  @tools for n <- ~w(llmos_memory llmos_model llmos_set_generation llmos_revert_generation),
             do: %{"type" => "function", "function" => %{"name" => n}}

  setup do
    old = System.get_env("KERNEL_CMDLINE")
    LlmOs.Control.reset()
    LlmOs.Task.reset()
    up = serve({Upstream, self()})

    System.put_env(
      "KERNEL_CMDLINE",
      "console=ttyS0 llmos.upstream_api_key_file=/nonexistent " <>
        "llmos.upstream=http://127.0.0.1:#{up}/v1 llmos.upstream_model=m llmos.admin_token=#{@token}"
    )

    on_exit(fn ->
      if old, do: System.put_env("KERNEL_CMDLINE", old), else: System.delete_env("KERNEL_CMDLINE")
    end)

    %{port: serve(LlmOs.Router)}
  end

  test "(a) a forbidden call is refused and its \"done\" marked; the allowed one is judged done",
       %{port: port} do
    a = example("a-lower-temperature") |> Map.put("id", "t.a")

    # Submitting is the issuer's act: not without the admin token over the network.
    assert %{status: 403} = submit(port, a, [])
    assert %{status: 201, body: body} = submit(port, a)
    task = JSON.decode!(body)
    assert %{"phase" => "plan", "origin" => "submitted", "attempts" => 0} = task
    assert task["contract_sha256"] =~ ~r/^[0-9a-f]{64}$/
    assert %{status: 400} = submit(port, a)

    # Attempt 1: the model also changes max_tokens. The contract refuses it
    # before any approval is asked; nothing changes.
    res = chat(port, "set it with max_tokens too", "t.a")
    assert res.status == 200
    assert_received {:round, up}
    refute Map.has_key?(up, "llmos")
    names = for %{"function" => %{"name" => n}} <- up["tools"], do: n
    assert "llmos_set_generation" in names and "llmos_model" in names
    refute "llmos_memory" in names

    body = JSON.decode!(res.body)
    [choice] = body["choices"]
    assert choice["finish_reason"] == "stop"
    assert choice["message"]["content"] =~ "contract"
    assert [%{"approval" => "refused", "ok" => false}] = body["llmos"]["tool_calls"]
    refute Map.has_key?(body["llmos"], "approval")
    assert body["llmos"]["task"]["phase"] == "run"
    assert %{"temperature" => nil, "pending_approvals" => 0} = settings(port)

    # The agent says it is done anyway: the judge says not yet (attempts left).
    view = hand_in(port, "t.a", "I have changed the temperature to 0.2.")
    assert view["phase"] == "plan"
    refute Map.has_key?(view, "verdict")
    assert view["claim_check"] == "unverified"
    assert ok_of(view, "temperature_is_0_2") == false
    assert ok_of(view, "one_audited_set") == false
    assert ok_of(view, "max_tokens_untouched") == true

    # Attempt 2: temperature only. Parked for the administrator.
    res = chat(port, "set the temperature", "t.a")
    body = JSON.decode!(res.body)
    assert hd(body["choices"])["finish_reason"] == "approval_required"
    assert body["llmos"]["task"]["phase"] == "await"
    %{"id" => approval} = body["llmos"]["approval"]

    res = decide(port, approval, "approve", @token)
    assert res.status == 200
    body = JSON.decode!(res.body)
    assert hd(body["choices"])["message"]["content"] =~ "0.2"
    assert body["llmos"]["task"]["phase"] == "run"

    # The change is logged under the task.
    [entry] = JSON.decode!(request(port, "GET", "/v1/llmos/audit").body)["data"]
    assert entry["task_id"] == "t.a" and entry["approval"] == approval

    view = hand_in(port, "t.a", "I have changed the temperature to 0.2.")
    assert %{"phase" => "done", "verdict" => "done", "claim_check" => "matches_verdict"} = view
    assert view["audit_seq"] == [entry["seq"]]
    assert view["attempts"] == 2
    assert view["approvals"] == [approval]
    assert Enum.all?(view["results"], & &1["ok"]), inspect(view["results"])
    refute view["rollback_required"]

    # Over: no more chat under it, no second hand-in.
    assert %{status: 409} = chat(port, "again", "t.a")
    assert %{status: 409} = request(port, "POST", "/v1/llmos/tasks/t.a/hand_in", %{})
    assert [%{"id" => "t.a"}] = JSON.decode!(request(port, "GET", "/v1/llmos/tasks").body)["data"]
  end

  test "(a) denied by the administrator: failed as denied, nothing changed", %{port: port} do
    assert %{status: 201} = submit(port, example("a-lower-temperature") |> Map.put("id", "t.d"))
    body = JSON.decode!(chat(port, "set the temperature", "t.d").body)
    %{"id" => approval} = body["llmos"]["approval"]
    body = JSON.decode!(decide(port, approval, "deny", @token).body)
    assert %{"phase" => "failed", "verdict" => "denied"} = body["llmos"]["task"]
    refute body["llmos"]["task"]["rollback_required"]
    assert settings(port)["temperature"] == nil
  end

  test "an unknown task is 404; a task naming an unknown tool is refused with its reasons",
       %{port: port} do
    assert %{status: 404} = chat(port, "hi", "nope")
    assert %{status: 404} = request(port, "GET", "/v1/llmos/tasks/nope")

    bad =
      example("a-lower-temperature")
      |> Map.put("id", "t.bad")
      |> put_in(["tools", "allow"], [
        %{"name" => "llmos_click_screen", "source" => "llmos-tools.v1"}
      ])

    res = submit(port, bad)
    assert res.status == 400
    assert Enum.any?(JSON.decode!(res.body)["error"]["details"], &(&1 =~ "llmos_click_screen"))
  end

  test "(b) the machine judges its part and leaves files and aggregates to an external judge",
       %{port: port} do
    b = example("b-ttft-median")
    assert %{status: 201} = submit(port, b)

    # A worker outside hands in without chatting through the machine.
    view = hand_in(port, b["id"], "measured, median 0.31 s")
    assert view["phase"] == "awaiting_external_judge"

    assert Enum.sort(view["external_pending"]) == [
             "median_follows_from_samples",
             "result_file_shape"
           ]

    assert ok_of(view, "machine_up") == true
    assert ok_of(view, "settings_untouched") == true
    assert Enum.all?(view["results"], &(&1["judge"] == "llmos"))
    refute Map.has_key?(view, "verdict")

    # The external part, on a workspace of the worker's.
    dir = Path.join(System.tmp_dir!(), "llmos-task-b-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "results"))
    on_exit(fn -> File.rm_rf!(dir) end)
    file = Path.join(dir, "results/ttft-median-3.json")

    good = %{
      "machine" => "m1",
      "model" => "m",
      "prompt" => "hi",
      "unit" => "s",
      "samples" => [0.31, 0.29, 0.35],
      "evidence" => ["ttft_s=0.31", "ttft_s=0.29", "ttft_s=0.35"],
      "median" => 0.31
    }

    File.write!(file, JSON.encode!(good))
    assert Enum.all?(b["done_when"], &external_judge(dir, &1))

    File.write!(file, JSON.encode!(%{good | "median" => 0.35}))
    refute external_judge(dir, Enum.find(b["done_when"], &(&1["check"] == "aggregate")))

    File.write!(file, JSON.encode!(%{good | "evidence" => ["ttft_s=0.31"]}))
    refute external_judge(dir, Enum.find(b["done_when"], &(&1["check"] == "aggregate")))
  end

  test "(b) a setting changed while measuring breaks its invariant", %{port: port} do
    b = example("b-ttft-median") |> Map.put("id", "t.b2")
    assert %{status: 201} = submit(port, b)
    assert {:ok, _, _, _} = LlmOs.Control.set(%{"temperature" => 0.9}, %{"tool" => "test"})

    view = hand_in(port, "t.b2", nil)
    assert view["phase"] == "plan"
    assert ok_of(view, "settings_untouched") == false
    assert ok_of(view, "machine_up") == true
  end

  test "a change without a task gets one from the tool table, and its verdict backs the claim",
       %{port: port} do
    res =
      post_chat(port, %{
        "messages" => [%{"role" => "user", "content" => "temperature 0.2 please"}],
        "tools" => @tools
      })

    body = JSON.decode!(res.body)
    assert %{"origin" => "derived", "phase" => "await", "id" => id} = body["llmos"]["task"]
    %{"id" => approval} = body["llmos"]["approval"]

    body = JSON.decode!(decide(port, approval, "approve", @token).body)
    task = body["llmos"]["task"]
    assert %{"id" => ^id, "verdict" => "done", "claim_check" => "matches_verdict"} = task
    assert body["llmos"]["claim_check"]["verdict"] == "matches_audit"

    assert body["llmos"]["claim_check"]["task"] == %{
             "id" => id,
             "verdict" => "done",
             "phase" => "done"
           }

    # The machine wrote the completion condition, not the model.
    full = JSON.decode!(request(port, "GET", "/v1/llmos/tasks/#{id}").body)
    assert full["goal"] == "temperature 0.2 please"
    assert Enum.map(full["results"], & &1["id"]) |> Enum.member?("temperature_is_set")
  end

  test "over the network a signed token needs scope tasks.submit", %{port: port} do
    {pub, priv} = LlmOs.AdminToken.keypair()
    key = Base.url_encode64(pub, padding: false)

    System.put_env(
      "KERNEL_CMDLINE",
      System.get_env("KERNEL_CMDLINE") <> " llmos.admin_key=k1:#{key}"
    )

    now = System.os_time(:second)

    token = fn scope ->
      LlmOs.AdminToken.sign(
        %{
          "llmos_admin_token" => 1,
          "kid" => "k1",
          "scope" => scope,
          "iat" => now,
          "exp" => now + 60,
          "jti" => "task_test_1"
        },
        priv
      )
    end

    a = example("a-lower-temperature") |> Map.put("id", "t.signed")

    for scope <- [["approve"], ["setup"], ["tasks.verdict"]] do
      res = submit(port, a, [{"x-llmos-admin-token", token.(scope)}])
      assert res.status == 403
      assert JSON.decode!(res.body)["error"]["code"] == "token_scope"
    end

    assert %{status: 201} = submit(port, a, [{"x-llmos-admin-token", token.(["tasks.submit"])}])
  end

  test "a derived task ends with the administrator's denial", %{port: port} do
    res =
      post_chat(port, %{
        "messages" => [%{"role" => "user", "content" => "to 0.5"}],
        "tools" => @tools
      })

    body = JSON.decode!(res.body)
    %{"id" => approval} = body["llmos"]["approval"]
    %{"id" => id, "origin" => "derived"} = body["llmos"]["task"]
    body = JSON.decode!(decide(port, approval, "deny", @token).body)
    assert %{"id" => ^id, "verdict" => "denied", "phase" => "failed"} = body["llmos"]["task"]
    assert settings(port)["temperature"] == nil
  end

  test "the machine's checker takes the examples and refuses the invalid ones, as CI does" do
    dir = Path.expand("../../specs/task", __DIR__)

    for f <- Path.wildcard(Path.join(dir, "examples/*.json")) do
      i = f |> File.read!() |> JSON.decode!()
      assert LlmOs.Task.Judge.validate(i) == :ok, f
      assert LlmOs.Task.Judge.lint(i) == [], f
    end

    for f <- Path.wildcard(Path.join(dir, "invalid/*.json")) do
      assert {:error, [_ | _]} = f |> File.read!() |> JSON.decode!() |> LlmOs.Task.Judge.validate(), f
    end
  end

  # --------------------------------------------------------------- helpers

  # A reference judge for the two external kinds of example (b). Not llm-os.
  defp external_judge(dir, %{"check" => "file"} = p) do
    with {:ok, text} <- File.read(Path.join(dir, p["path"])),
         {:ok, doc} <- JSON.decode(text) do
      Enum.all?(p["expect"]["json"], fn e ->
        LlmOs.Task.Judge.assert(e, doc)
      end)
    else
      _ -> false
    end
  end

  defp external_judge(dir, %{"check" => "aggregate", "fn" => "median"} = p) do
    with {:ok, text} <- File.read(Path.join(dir, p["file"])),
         {:ok, doc} <- JSON.decode(text),
         {:ok, samples} when is_list(samples) <-
           LlmOs.Task.Judge.pointer(doc, p["samples_pointer"]),
         {:ok, evidence} when is_list(evidence) <-
           LlmOs.Task.Judge.pointer(doc, p["evidence_pointer"]),
         {:ok, reported} when is_number(reported) <-
           LlmOs.Task.Judge.pointer(doc, p["reported_pointer"]) do
      sorted = Enum.sort(samples)
      median = Enum.at(sorted, div(length(sorted), 2))

      length(samples) == p["samples"] and length(evidence) == p["samples"] and
        abs(median - reported) <= p["tolerance"]
    else
      _ -> false
    end
  end

  defp example(name),
    do:
      Path.expand("../../specs/task/examples/#{name}.llmos-task.json", __DIR__)
      |> File.read!()
      |> JSON.decode!()

  defp ok_of(view, id), do: Enum.find(view["results"], &(&1["id"] == id))["ok"]

  defp submit(port, task, headers \\ [{"x-llmos-admin-token", @token}]),
    do: request(port, "POST", "/v1/llmos/tasks", task, headers)

  defp hand_in(port, id, summary) do
    res = request(port, "POST", "/v1/llmos/tasks/#{id}/hand_in", %{"summary" => summary})
    assert res.status == 200, res.body
    JSON.decode!(res.body)
  end

  defp chat(port, text, task),
    do:
      post_chat(port, %{
        "messages" => [%{"role" => "user", "content" => text}],
        "tools" => @tools,
        "llmos" => %{"task_id" => task}
      })

  defp post_chat(port, body), do: request(port, "POST", "/v1/chat/completions", body)

  defp decide(port, id, decision, token),
    do:
      request(port, "POST", "/v1/llmos/approvals/#{id}", %{"decision" => decision}, [
        {"x-llmos-admin-token", token}
      ])

  defp settings(port), do: JSON.decode!(request(port, "GET", "/v1/llmos/status").body)["settings"]

  defp serve(plug) do
    spec =
      {Bandit,
       plug: plug,
       ip: {127, 0, 0, 1},
       port: 0,
       startup_log: false,
       thousand_island_options: [shutdown_timeout: 50]}

    pid = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    port
  end

  defp request(port, method, path, body \\ nil, headers \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive)
    {:ok, conn, _ref} = Mint.HTTP.request(conn, method, path, headers, body && JSON.encode!(body))
    read_response(conn, %{status: nil, body: ""})
  end

  defp read_response(conn, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 5_000)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, _, s}, a -> %{a | status: s}
        {:data, _, d}, a -> %{a | body: a.body <> d}
        {:done, _}, a -> Map.put(a, :done, true)
        _, a -> a
      end)

    if acc[:done], do: acc, else: read_response(conn, acc)
  end
end
