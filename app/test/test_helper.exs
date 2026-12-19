for app <- [:bandit, :mint, :public_key], do: {:ok, _} = Application.ensure_all_started(app)
# Settings and parked approvals; tests that change them call LlmOs.Control.reset/0.
{:ok, _} = GenServer.start(LlmOs.Control, [], name: LlmOs.Control)
ExUnit.start()
