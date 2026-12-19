defmodule LlmosFw.Application do
  @moduledoc """
  Boots llm-os (`../../app`, unchanged) on a Nerves system.

  What `/init` does in the llm-os image is done here instead, and nothing
  more: mount the model volume (ext2, files under `/models`) read-only and
  hand llm-os its kernel parameters through `KERNEL_CMDLINE`, then start the
  `:llmos` application. Networking (DHCP on eth0) is Nerves' own
  `nerves_pack`/VintageNet, started by shoehorn before this application.
  """
  use Application

  @mnt "/root/llmos-models"
  @target Mix.target()

  @impl true
  def start(_type, _args) do
    if @target != :host, do: boot()
    Supervisor.start_link([], strategy: :one_for_one, name: LlmosFw.Supervisor)
  end

  defp boot do
    label = Application.get_env(:llmos_fw, :model_label, "llmos-models")
    extra = Application.get_env(:llmos_fw, :extra_cmdline, "")
    models = mount_models(label)

    cmdline =
      [String.trim(read("/proc/cmdline")), "llmos.models_dir=#{models}", extra]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" ")

    System.put_env("KERNEL_CMDLINE", cmdline)
    IO.puts("[llmos_fw] uptime=#{uptime()} cmdline: #{cmdline}")

    case Application.ensure_all_started(:llmos) do
      {:ok, _} -> :ok
      {:error, reason} -> IO.puts("[llmos_fw] llmos failed to start: #{inspect(reason)}")
    end
  end

  # The model volume is found by its ext2 label (scripts/mkmodel-volume.sh),
  # not by device name, so it is the same on virtio (vdb), SCSI/SATA (sdb) and
  # NVMe. Disks probe asynchronously: look for up to 5 s, then mount it
  # read-only. Without it llm-os still starts and reports the missing model.
  defp mount_models(label) do
    File.mkdir_p!(@mnt)

    case find_label(label, 50) do
      nil ->
        IO.puts("[llmos_fw] no disk labelled #{label}")

      dev ->
        {out, status} =
          System.cmd("mount", ["-t", "ext4", "-o", "ro", dev, @mnt], stderr_to_stdout: true)

        IO.puts(
          "[llmos_fw] mount #{dev} -> #{@mnt}: #{if status == 0, do: "ok", else: String.trim(out)}"
        )
    end

    Path.join(@mnt, "models")
  end

  defp find_label(_label, 0), do: nil

  defp find_label(label, n) do
    Path.wildcard("/dev/{vd,sd,nvme,xvd}*")
    |> Enum.find(&(ext_label(&1) == label))
    |> case do
      nil ->
        Process.sleep(100)
        find_label(label, n - 1)

      dev ->
        dev
    end
  end

  # ext2/3/4 superblock at byte 1024: magic 0xEF53 at +56, label at +120.
  defp ext_label(dev) do
    with {:ok, f} <- File.open(dev, [:read, :binary, :raw]),
         {:ok, <<_::binary-56, 0x53, 0xEF, _::binary-62, label::binary-16, _::binary>>} <-
           (try do
              :file.pread(f, 1024, 256)
            after
              File.close(f)
            end) do
      label |> String.trim_trailing(<<0>>)
    else
      _ -> nil
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, s} -> s
      _ -> ""
    end
  end

  defp uptime, do: read("/proc/uptime") |> String.split() |> List.first()
end
