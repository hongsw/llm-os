defmodule LlmOs.DisplayTest do
  use ExUnit.Case, async: false
  import Plug.Test

  test "no screen unless the boot asks for it" do
    refute LlmOs.Display.enabled?()
    assert LlmOs.Display.children() == []
  end

  test "the API socket's router skips the network API key" do
    System.put_env("KERNEL_CMDLINE", "llmos.api_key=sekret")

    try do
      conn = conn(:get, "/v1/llmos/tools") |> LlmOs.Router.call(LlmOs.Router.init([]))
      assert conn.status == 401

      conn =
        conn(:get, "/v1/llmos/tools") |> LlmOs.Display.Local.call(LlmOs.Display.Local.init([]))

      assert conn.status == 200
    after
      System.delete_env("KERNEL_CMDLINE")
    end
  end
end
