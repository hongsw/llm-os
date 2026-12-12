defmodule LlmOs.Probe do
  @moduledoc """
  Storage probes, run instead of serving when `llmos.probe=` is on the kernel
  command line. They exist to measure the guest kernel's file read paths:

    * `llmos.probe=read`   - sequential read throughput of the model file,
      buffered and with O_DIRECT, at a few request sizes
    * `llmos.probe=dio`    - reads the whole file with O_DIRECT in 64 MB
      requests and reports the first request that fails
  """

  import Bitwise

  def run("read", path) do
    size = File.stat!(path).size
    IO.puts("LLMOS probe read file=#{path} size=#{size}")

    for {mode, chunk, limit} <- [
          {:direct, 64 <<< 20, 1024 <<< 20},
          {:direct, 1 <<< 20, 512 <<< 20},
          {:direct, 64 <<< 10, 128 <<< 20},
          {:buffered, 1 <<< 20, 256 <<< 20},
          {:buffered, 64 <<< 10, 256 <<< 20}
        ] do
      # Each pass starts at a different offset so that the buffered passes do
      # not read pages an earlier pass left in the page cache.
      start = if mode == :buffered and chunk == 64 <<< 10, do: 2048 <<< 20, else: 0
      start = if mode == :buffered and chunk == 1 <<< 20, do: 1536 <<< 20, else: start
      report(mode, chunk, sweep(path, mode, chunk, start, min(size, start + limit)))
    end

    IO.puts("LLMOS probe done meminfo=#{inspect(LlmOs.System.meminfo())}")
  end

  def run("dio", path) do
    size = File.stat!(path).size
    report(:direct, 64 <<< 20, sweep(path, :direct, 64 <<< 20, 0, size))
    IO.puts("LLMOS probe done meminfo=#{inspect(LlmOs.System.meminfo())}")
  end

  def run(other, _path), do: IO.puts("LLMOS probe unknown #{other}")

  defp sweep(path, mode, chunk, from, to) do
    opts = [:read, :raw, :binary] ++ if(mode == :direct, do: [:directio], else: [])
    {:ok, fd} = :file.open(path, opts)
    t0 = System.monotonic_time(:microsecond)
    result = loop(fd, from, to, chunk, 0)
    :file.close(fd)
    {result, System.monotonic_time(:microsecond) - t0}
  end

  defp loop(_fd, off, to, _chunk, bytes) when off >= to, do: {:ok, bytes}

  defp loop(fd, off, to, chunk, bytes) do
    case :file.pread(fd, off, chunk) do
      {:ok, data} when byte_size(data) == chunk -> loop(fd, off + chunk, to, chunk, bytes + chunk)
      {:ok, data} -> {:short, off, byte_size(data), bytes + byte_size(data)}
      :eof -> {:eof, off, bytes}
      {:error, reason} -> {:error, off, reason, bytes}
    end
  end

  defp report(mode, chunk, {result, us}) do
    bytes = elem(result, tuple_size(result) - 1)
    mbs = if us > 0, do: Float.round(bytes / 1_048_576 / (us / 1_000_000), 1), else: 0.0

    IO.puts(
      "LLMOS probe #{mode} chunk=#{div(chunk, 1024)}k bytes=#{bytes} ms=#{div(us, 1000)} mb_per_s=#{mbs} result=#{inspect(result)}"
    )
  end
end
