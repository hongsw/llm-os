defmodule Hello.MixProject do
  use Mix.Project

  # The example app for llm-os's app extension point (docs/apps/README.md).
  # scripts/build-app.sh compiles it with the image's own Elixir and OTP and
  # packs it as /data/apps/hello (or /opt/apps/hello).
  def project do
    [app: :hello, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  def application do
    [extra_applications: [:logger], mod: {Hello.Application, []}]
  end

  # plug and mint are libraries llm-os already runs: needed to compile, not
  # packed (the loader would skip them anyway; llm-os's copy is used).
  defp deps do
    [{:plug, "~> 1.16"}, {:mint, "~> 1.7"}]
  end
end
