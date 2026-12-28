defmodule Sound.MixProject do
  use Mix.Project

  # A tone out of the speaker, and how loud and how high the microphone hears
  # it: the example for the device API (docs/device-connections.ko.md), and
  # what scripts/sound-test.py measures with.
  def project do
    [app: :sound, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  def application do
    [extra_applications: [:logger], mod: {Sound.Application, []}]
  end

  # A library llm-os already runs: needed to compile, not packed.
  defp deps do
    [{:plug, "~> 1.16"}]
  end
end
