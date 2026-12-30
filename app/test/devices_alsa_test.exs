defmodule LlmOs.Devices.AlsaTest do
  # The Elixir half of the sound process, against a shell script that says
  # what `native/llmos_sound` would. The real one needs a sound card:
  # scripts/sound-test.py.
  use ExUnit.Case, async: false
  alias LlmOs.Devices.{Alsa, Driver}
  doctest Alsa

  @key {402, 1, 0, :c}

  setup do
    path = Path.join(System.tmp_dir!(), "llmos-sound-#{System.unique_integer([:positive])}")
    Application.put_env(:llmos, :sound_program, path)

    on_exit(fn ->
      Application.delete_env(:llmos, :sound_program)
      File.rm(path)
      File.rm(path <> ".log")
    end)

    {:ok, path: path}
  end

  defp program(path, script) do
    File.write!(path, "#!/bin/sh\necho \"$@\" >> #{path}.log\n" <> script)
    File.chmod!(path, 0o755)
  end

  defp opts(kind),
    do: %{
      kind: kind,
      rate: 16_000,
      ref: make_ref(),
      sink: self(),
      server: self(),
      gate: :atomics.new(2, [])
    }

  test "the list, at the start and after a change", %{path: path} do
    program(path, ~S"""
    printf '\000\024D7 0 0 p builtin Out\n'
    read x
    """)

    {:ok, pid} = Alsa.watch(self())

    assert_receive {:devices, ^pid, [%{key: {7, 0, 0, :p}, kind: "audio.output", name: "Out"}]},
                   10_000
  end

  test "the program gets nothing of our environment", %{path: path} do
    System.put_env("KERNEL_CMDLINE", "llmos.api_key=planted")
    on_exit(fn -> System.delete_env("KERNEL_CMDLINE") end)
    program(path, "/usr/bin/env > #{path}.log\nprintf '\\000\\001D'\nread x\n")
    {:ok, pid} = Alsa.watch(self())
    assert_receive {:devices, ^pid, []}, 10_000
    env = File.read!(path <> ".log")
    refute env =~ "planted"
    # The shell of this test makes these.
    names = for line <- String.split(env, "\n", trim: true), do: hd(String.split(line, "="))
    assert names -- ~w(PWD SHLVL _ OLDPWD) == []
  end

  test "a name with spaces, and one that is empty" do
    assert [%{name: "A  B C", provider: "virtual"}, %{name: ""}] =
             Alsa.devices("1 0 0 p virtual A  B C\n2 0 0 c usb \n")
  end

  test "a microphone: opened, sound, closed", %{path: path} do
    program(path, ~S"""
    printf '\000\001O\000\005SABCD'
    dd bs=1 count=3 2>/dev/null >/dev/null
    printf '\000\003SEF\000\005X\000\000\001\002'
    """)

    o = %{ref: ref} = opts("audio.input")
    {:ok, pid} = Alsa.open(@key, o)
    assert_receive {:driver, ^pid, :opened}, 10_000
    assert_receive {:sound, ^ref, "ABCD"}, 10_000
    assert Driver.close(pid) == 258
    refute_received {:sound, _, _}
    assert File.read!(path <> ".log") == "record 1 0 402 16000\n"
  end

  test "a speaker: takes sound in, plays to the end", %{path: path} do
    program(path, ~S"""
    printf '\000\001O'
    dd bs=1 count=7 2>/dev/null | tail -c 4 | grep -q wxyz && printf '\000\005R\000\000\000\004'
    dd bs=1 count=3 2>/dev/null | tail -c 1 | grep -q F && printf '\000\005Q\000\000\000\011'
    read x
    """)

    o = %{ref: ref} = opts("audio.output")
    {:ok, pid} = Alsa.open({402, 1, 0, :p}, o)
    send(pid, {:play, "wxyz"})
    assert_receive {:room, ^ref, 4}, 10_000
    send(pid, :finish)
    assert_receive {:drained, ^ref, 9}, 10_000
  end

  test "what went wrong", %{path: path} do
    # Still busy with the device that was pulled out.
    program(path, ~S"""
    printf '\000\014E\000\000\001\002removed'
    exec sleep 1
    """)

    {:ok, pid} = Alsa.open(@key, opts("audio.input"))
    assert_receive {:driver, ^pid, {:failed, :removed}}, 10_000
    {us, 258} = :timer.tc(fn -> Driver.close(pid) end)
    assert us < 50_000

    program(path, "exit 7")
    {:ok, pid} = Alsa.open(@key, opts("audio.input"))
    assert_receive {:driver, ^pid, {:failed, {:exit_status, 7}}}, 10_000
    assert Driver.close(pid) == 0
  end

  test "one that hangs is killed in time", %{path: path} do
    program(path, ~S"""
    [ "$1" = kill ] && exec kill -9 $2
    printf '\000\001O'
    exec sleep 60
    """)

    {:ok, pid} = Alsa.open(@key, opts("audio.input"))
    assert_receive {:driver, ^pid, :opened}, 10_000
    {:os_pid, os} = Port.info(:sys.get_state(pid).port, :os_pid)
    {us, 0} = :timer.tc(fn -> Driver.close(pid) end)
    assert us < 150_000
    Process.sleep(200)
    assert {_, 1} = System.cmd("kill", ["-0", "#{os}"], stderr_to_stdout: true)
  end
end
