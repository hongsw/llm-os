defmodule LlmOs.ReleaseSteps do
  @moduledoc """
  Post-assemble pruning, after elixir_unikernel's `Uniapp.ReleaseSteps`
  (Apache-2.0): the image boots `beam.smp` directly, so the release's shell
  scripts, the other ERTS binaries, sources and docs are dead weight, and the
  rootfs assembly refuses any ELF file other than `beam.smp` and
  `erl_child_setup`.
  """

  def prune(%Mix.Release{path: path} = rel) do
    bin = path |> Path.join("erts-*/bin") |> Path.wildcard() |> hd()

    for f <- File.ls!(bin), f not in ["beam.smp", "erl_child_setup"] do
      File.rm_rf!(Path.join(bin, f))
    end

    File.rm_rf!(Path.join(path, "bin"))

    for pat <-
          ~w(lib/*/src lib/*/include lib/*/doc lib/*/c_src lib/*/examples lib/*/priv/lib lib/*/priv/obj
                  erts-*/include erts-*/src erts-*/doc erts-*/man erts-*/lib) do
      path |> Path.join(pat) |> Path.wildcard() |> Enum.each(&File.rm_rf!/1)
    end

    rel
  end
end
