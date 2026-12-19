defmodule Hello do
  @moduledoc "The example app's settings, given by llm-os (docs/apps/README.md)."

  @doc """
  The map llm-os puts in the app's environment before starting it:
  `LLMOS_APP_ID`, `LLMOS_APP_DIR`, `LLMOS_APP_DATA`, `LLMOS_API_SOCKET`,
  `LLMOS_API_URL`, `OPENAI_BASE_URL`, ...
  """
  def env, do: Application.get_env(:hello, :llmos, %{})
end
