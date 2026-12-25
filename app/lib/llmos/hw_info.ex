defmodule LlmOs.HwInfo do
  @moduledoc """
  With `llmos.hwinfo=1` on the kernel command line, print what the kernel
  found as `LLMOS hw_*` boot lines: PCI devices of the kinds that matter for a
  kiosk (display, network, USB controller, audio, storage) with the driver
  that took each one, USB devices, input devices, network interfaces with
  their link, and framebuffers.

  It is for checking new hardware with a camera when there is no serial port
  and maybe no network (the N100 USB image's diagnostics entry,
  docs/n100-usb-steps.ko.md). The lines are printed once, `llmos.hwinfo_ms`
  (default 8000) after start-up, so that USB devices and the NIC link that
  come up late are in it. Reads sysfs and /proc only; on a kernel that has
  neither (Asterinas) the lists are empty.
  """

  # PCI base classes worth a line: storage, network, display, multimedia,
  # serial bus (USB controllers are 0c03).
  @classes ~w(01 02 03 04 0c03)

  def enabled?, do: LlmOs.Cmdline.get("llmos.hwinfo") == "1"

  def children do
    if enabled?(),
      do: [Supervisor.child_spec({Task, &run/0}, id: __MODULE__, restart: :temporary)],
      else: []
  end

  def run do
    Process.sleep(LlmOs.Cmdline.int("llmos.hwinfo_ms", 8000))
    Enum.each(lines(), fn {key, fields} -> LlmOs.System.say(key, fields) end)
  end

  @doc "The boot lines as `{key, fields}` for `LlmOs.System.say/2`; `root` is for tests."
  def lines(root \\ "/") do
    {pci, pci_total} = pci(root)

    [{"hw_pci", [{"total", pci_total}, {"shown", length(pci)}]}] ++
      Enum.map(pci, &{"hw_pci", &1}) ++
      Enum.map(usb(root), &{"hw_usb", &1}) ++
      Enum.map(input(root), &{"hw_input", [&1]}) ++
      Enum.map(net(root), &{"hw_net", &1}) ++
      Enum.map(fb(root), &{"hw_fb", &1})
  end

  defp pci(root) do
    dir = Path.join(root, "sys/bus/pci/devices")
    all = ls(dir)

    shown =
      for addr <- all,
          d = Path.join(dir, addr),
          class = read(d, "class") |> hex_digits(),
          Enum.any?(@classes, &String.starts_with?(class, &1)) do
        [
          String.replace_prefix(addr, "0000:", ""),
          "#{read(d, "vendor") |> hex_digits()}:#{read(d, "device") |> hex_digits()}",
          {"class", String.slice(class, 0, 4)},
          {"driver", driver(d)}
        ]
      end

    {shown, length(all)}
  end

  defp usb(root) do
    dir = Path.join(root, "sys/bus/usb/devices")

    for name <- ls(dir),
        not String.contains?(name, ":"),
        d = Path.join(dir, name),
        vid = read(d, "idVendor"),
        vid != "" do
      product = read(d, "product")
      [name, "#{vid}:#{read(d, "idProduct")}", if(product != "", do: inspect(product))]
    end
  end

  defp input(root) do
    case File.read(Path.join(root, "proc/bus/input/devices")) do
      {:ok, text} ->
        for "N: Name=" <> name <- String.split(text, "\n"), do: String.trim(name)

      _ ->
        []
    end
  end

  defp net(root) do
    dir = Path.join(root, "sys/class/net")

    for name <- ls(dir), name != "lo", d = Path.join(dir, name) do
      speed = read(d, "speed")

      [
        name,
        read(d, "operstate"),
        {"carrier", read(d, "carrier") |> blank("-")},
        if(speed not in ["", "-1"], do: {"speed", speed}),
        {"driver", driver(Path.join(d, "device"))}
      ]
    end
  end

  defp fb(root) do
    dir = Path.join(root, "sys/class/graphics")

    for name <- ls(dir), String.starts_with?(name, "fb"), d = Path.join(dir, name) do
      [name, read(d, "name"), read(d, "virtual_size") |> String.replace(",", "x")]
    end
  end

  defp driver(dev) do
    case File.read_link(Path.join(dev, "driver")) do
      {:ok, target} -> Path.basename(target)
      _ -> "-"
    end
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.sort(names)
      _ -> []
    end
  end

  defp read(dir, file) do
    case File.read(Path.join(dir, file)) do
      {:ok, s} -> String.trim(s)
      _ -> ""
    end
  end

  defp hex_digits("0x" <> h), do: h
  defp hex_digits(h), do: h

  defp blank("", d), do: d
  defp blank(s, _), do: s
end
