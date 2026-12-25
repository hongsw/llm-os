defmodule LlmOs.HwInfoTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  defp put(root, path, content) do
    file = Path.join(root, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, content <> "\n")
  end

  test "off unless the command line asks" do
    refute LlmOs.HwInfo.enabled?()
    assert LlmOs.HwInfo.children() == []
  end

  test "no sysfs or /proc: only the PCI total, zero", %{tmp_dir: root} do
    assert LlmOs.HwInfo.lines(root) == [{"hw_pci", [{"total", 0}, {"shown", 0}]}]
  end

  test "reads PCI, USB, input, network and framebuffer devices", %{tmp_dir: root} do
    nic = "sys/bus/pci/devices/0000:01:00.0"
    put(root, nic <> "/class", "0x020000")
    put(root, nic <> "/vendor", "0x8086")
    put(root, nic <> "/device", "0x125c")
    File.mkdir_p!(Path.join(root, "sys/bus/pci/drivers/igc"))
    File.ln_s!(Path.join(root, "sys/bus/pci/drivers/igc"), Path.join(root, nic <> "/driver"))

    # A host bridge (class 06) is counted but not shown.
    put(root, "sys/bus/pci/devices/0000:00:00.0/class", "0x060000")

    put(root, "sys/bus/usb/devices/1-2/idVendor", "046d")
    put(root, "sys/bus/usb/devices/1-2/idProduct", "c548")
    put(root, "sys/bus/usb/devices/1-2/product", "USB Receiver")
    put(root, "sys/bus/usb/devices/1-2:1.0/bInterfaceClass", "03")

    put(root, "proc/bus/input/devices", """
    I: Bus=0003 Vendor=046d Product=c548 Version=0111
    N: Name="Logitech USB Receiver"
    """)

    put(root, "sys/class/net/lo/operstate", "unknown")
    put(root, "sys/class/net/eth0/operstate", "up")
    put(root, "sys/class/net/eth0/carrier", "1")
    put(root, "sys/class/net/eth0/speed", "1000")
    File.ln_s!(Path.join(root, nic), Path.join(root, "sys/class/net/eth0/device"))

    put(root, "sys/class/graphics/fb0/name", "simpledrmdrmfb")
    put(root, "sys/class/graphics/fb0/virtual_size", "1920,1080")
    put(root, "sys/class/graphics/fbcon/rotate", "0")

    assert LlmOs.HwInfo.lines(root) == [
             {"hw_pci", [{"total", 2}, {"shown", 1}]},
             {"hw_pci", ["01:00.0", "8086:125c", {"class", "0200"}, {"driver", "igc"}]},
             {"hw_usb", ["1-2", "046d:c548", ~s("USB Receiver")]},
             {"hw_input", [~s("Logitech USB Receiver")]},
             {"hw_net", ["eth0", "up", {"carrier", "1"}, {"speed", "1000"}, {"driver", "igc"}]},
             {"hw_fb", ["fb0", "simpledrmdrmfb", "1920x1080"]}
           ]
  end
end
