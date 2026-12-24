defmodule LlmOs.MixProject do
  use Mix.Project

  @version "0.4.0-dev"

  def project do
    [
      app: :llmos,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      # The tests start what they need on free ports, not the whole machine.
      aliases: [test: "test --no-start"],
      releases: releases()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :ssl, :public_key, :inets, :iex],
      mod: {LlmOs.Application, []}
    ]
  end

  # Pure-BEAM dependencies only: the image cannot load a NIF at run time.
  # The one NIF we have (native/llmos_nif) is linked into beam.smp instead.
  defp deps do
    [
      {:bandit, "~> 1.6"},
      {:mint, "~> 1.7"},
      {:plug, "~> 1.16"}
    ]
  end

  # UNIAPP_ERTS (set by the builder) points at the cross-compiled OTP root, so
  # the release carries the static x86-64 ERTS. Unset = host OTP, for `mix test`.
  defp erts do
    case System.get_env("UNIAPP_ERTS") do
      nil -> true
      root -> root |> Path.join("erts-*") |> Path.wildcard() |> List.first() || raise "no erts-* in #{root}"
    end
  end

  defp releases do
    [
      llmos: [
        include_executables_for: [],
        include_erts: erts(),
        strip_beams: true,
        steps: [:assemble, &LlmOs.ReleaseSteps.prune/1]
      ]
    ]
  end
end
