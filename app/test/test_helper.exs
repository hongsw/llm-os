# Most tests have no API key and call the network API: as llmos.api_key_auto=0.
# test/api_key_test.exs takes this away again to look at the default.
Application.put_env(:llmos, :api_key_auto, "0")
for app <- [:bandit, :mint, :public_key], do: {:ok, _} = Application.ensure_all_started(app)
# Where tasks and the audit log are kept: memory here (no data disk);
# test/persistence_test.exs restarts the three with a directory.
{:ok, _} = GenServer.start(LlmOs.Store, [], name: LlmOs.Store)
# Settings and parked approvals; tests that change them call LlmOs.Control.reset/0.
{:ok, _} = GenServer.start(LlmOs.Control, [], name: LlmOs.Control)
# Tasks and their verdicts (LlmOs.Task); tests that use them call LlmOs.Task.reset/0.
{:ok, _} = GenServer.start(LlmOs.Task, [], name: LlmOs.Task)
# Who asks on the local listeners (LlmOs.Display.Local).
:ok = LlmOs.AppToken.keep()
# Sound devices that are not there, and apps that use them (test/devices*_test.exs).
Code.require_file("support/fake_sound.exs", __DIR__)
Code.require_file("support/device_apps.exs", __DIR__)
# :nif marks a test that needs the static NIF linked into beam.smp (built
# only by scripts/build.sh, in Docker); a host has none, so such tests are
# left out unless asked for: `mix test --include nif` on a machine that has
# it. None is tagged yet: the suite is written for a host without the NIF.
ExUnit.start(exclude: [:nif])
