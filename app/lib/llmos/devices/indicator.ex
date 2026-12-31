defmodule LlmOs.Devices.Indicator do
  @moduledoc """
  "The microphone is on", shown on the machine's screen before the
  microphone is opened (docs/device-connections.ko.md section 4).

  Drawing it is step 3 of section 9 and not there yet, so for now **no
  microphone opens**: `indicator_unavailable`. `llmos.test_microphone=1` on
  the kernel command line opens it for tests, and only on a machine without a
  screen, where the contract asks for no more than `in_use_by` and the
  events. A machine that has a screen refuses in any case.
  """

  @doc "Before the device opens: `:ok` or `{:error, :indicator_unavailable}`."
  def show(%{"kind" => "audio.input"}, _app) do
    if LlmOs.Cmdline.get("llmos.test_microphone") == "1" and not screen?(),
      do: :ok,
      else: {:error, :indicator_unavailable}
  end

  def show(_speaker, _app), do: :ok

  defp screen?, do: File.exists?(LlmOs.Cmdline.get("llmos.ui_fb", "/dev/fb0"))
end
