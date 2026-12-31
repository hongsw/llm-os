#!/usr/bin/env python3
"""readme-screens.py [out-dir]

Takes the "First screens" photos of README.md: boots the image of this tree
from scripts/mkusb.sh (DATA=auto, a fresh copy of the model volume) and drives
the Flutter screen with the QEMU monitor's `sendkey`, as a person at the
keyboard would. Each photo is a `screendump` of the 800x600 framebuffer,
every pixel doubled (1600x1200, no smoothing) and nothing else changed.

The guest has no network card, so no address is on the boot screen, and is
given an API key, so none is made and shown.

Environment: BUILD=build, MODEL_IMG=$BUILD/model.raw, MON_PORT=18731,
NAME=llmos-readme-screens.
Needs what scripts/console-test.py needs.
"""
import importlib.util, os, shutil, subprocess, sys, time
from PIL import Image

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("console_test", os.path.join(ROOT, "scripts/console-test.py"))
ct = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ct)

OUT = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ct.BUILD, "readme-screens"))
MON = int(os.environ.get("MON_PORT", "18731"))
NAME = os.environ.get("NAME", "llmos-readme-screens")


def main():
    os.makedirs(OUT, exist_ok=True)
    iso, disk = os.path.join(OUT, "usb.iso"), os.path.join(OUT, "data.raw")
    subprocess.run([os.path.join(ROOT, "scripts/mkusb.sh"), iso], check=True, stdout=subprocess.DEVNULL,
                   env=dict(os.environ, BUILD=ct.BUILD, MODEL="", DATA="auto", TIMEOUT="1",
                            API_KEY="readme-screens"))
    shutil.copyfile(ct.MODEL_IMG, disk)
    args = ct.qemu_args(MON, 0, disk, ["-cdrom", iso, "-boot", "d", "-nic", "none"])
    for dev in ("user,id=n0", "virtio-net-pci"):
        i = next(i for i, a in enumerate(args) if a.startswith(dev))
        del args[i - 1:i + 1]
    vm = ct.Vm(NAME, args, os.path.join(OUT, "serial.log"))
    try:
        mon = ct.Monitor(MON)

        def shot(name):
            ppm = os.path.join(OUT, name + ".ppm")
            mon.cmd("screendump " + ppm)
            time.sleep(0.5)
            im = Image.open(ppm).convert("RGB")
            im.resize((im.width * 2, im.height * 2), Image.NEAREST).save(os.path.join(OUT, name + ".png"), optimize=True)
            os.remove(ppm)
            ct.log("screen", name)

        def keys(*names, wait=1.5):
            for k in names:
                mon.cmd("sendkey " + k)
                time.sleep(0.1)
            time.sleep(wait)

        def answered(timeout=600):
            """Until the first answer is on the screen and has not changed for 8 s."""
            ppm, last, since, end = os.path.join(OUT, "still.ppm"), None, time.time(), time.time() + timeout
            while time.time() < end:
                mon.cmd("screendump " + ppm)
                time.sleep(0.5)
                im = Image.open(ppm).convert("RGB")
                now = im.crop((0, 40, 800, 600)).tobytes()  # without the top bar: it has a clock
                # Until the first word the bubble holds only an ellipsis and ends left of x=60;
                # y=105 is its padding, above the letters.
                if now != last or im.getpixel((66, 105)) != (0x13, 0x1A, 0x22):
                    last, since = now, time.time()
                elif time.time() - since > 8:
                    os.remove(ppm)
                    return
            raise SystemExit("no answer; see still.ppm")

        vm.wait(r"\[init\] exec ", 90)
        shot("1-boot-logo")
        vm.wait(r"status builtin ready", 120)
        time.sleep(2)
        shot("2-language")
        keys("2", wait=3)
        shot("3-first-screen-en")
        keys("ret", wait=3)
        shot("4-time-zone-en")
        mon.type("Seoul")
        keys("ret", wait=3)
        mon.type("What is the capital of France?\n")
        answered()
        shot("5-chat-en")
        # The same in Korean: L on the first screen. Hangul is on from there.
        keys("ctrl-l", "esc", "l")
        keys("1", wait=3)
        shot("3-first-screen-ko")
        keys("t")
        mon.type("tjdnf")  # 서울
        time.sleep(2)
        shot("4-time-zone-ko")
        keys("ret", wait=3)
        mon.type("dkssudgktpdy")  # 안녕하세요
        mon.type("\n")
        answered()
        shot("5-chat-ko")
    finally:
        vm.stop()
        os.remove(disk)


if __name__ == "__main__":
    main()
