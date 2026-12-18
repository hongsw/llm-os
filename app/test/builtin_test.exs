defmodule LlmOs.BuiltinTest do
  use ExUnit.Case
  import Plug.Test

  # No NIF on a development host, so the engine comes up without a model; what
  # matters here is that the default configuration still goes to it.
  test "without an upstream the engine answers" do
    System.delete_env("KERNEL_CMDLINE")

    ExUnit.CaptureLog.capture_log(fn ->
      ExUnit.CaptureIO.capture_io(:user, fn ->
        ExUnit.CaptureIO.capture_io(fn ->
          start_supervised!(LlmOs.Engine)
          LlmOs.Engine.status()
        end)
      end)
    end)

    call = &LlmOs.Router.call(&1, LlmOs.Router.init([]))
    chat = fn body -> call.(conn(:post, "/v1/chat/completions", JSON.encode!(body))) end

    res = chat.(%{messages: [%{role: "user", content: "hi"}]})
    assert res.status == 503
    assert JSON.decode!(res.resp_body)["error"]["message"] =~ "static NIF not linked"
    assert Plug.Conn.get_resp_header(res, "x-llmos-lang") == ["en"]
    ko = chat.(%{messages: [%{role: "user", content: "안녕하세요"}]})
    assert Plug.Conn.get_resp_header(ko, "x-llmos-lang") == ["ko"]
    assert chat.(%{messages: []}).status == 400
    assert chat.(%{messages: [%{role: "user", content: "hi"}], temperature: -1}).status == 400
    assert JSON.decode!(call.(conn(:get, "/v1/models")).resp_body)["data"] == []

    mem = [%{type: "function", function: %{name: "llmos_memory"}}]
    ask = %{messages: [%{role: "user", content: "memory?"}], tools: mem}
    assert chat.(ask).status == 503
    assert chat.(Map.put(ask, :tool_choice, "required")).status == 400
    assert chat.(Map.put(ask, :tools, [%{type: "function"}])).status == 400
  end
end
