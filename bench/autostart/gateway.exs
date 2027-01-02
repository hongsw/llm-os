# Host-only subset of app/test/gateway_test.exs. No image, NIF or public listener.
for app <- [:bandit, :mint, :public_key], do: {:ok, _} = Application.ensure_all_started(app)
Application.put_env(:llmos, :api_key_auto, "0")
LlmOs.AppToken.keep()
{:ok, _} = Supervisor.start_link([LlmOs.Store, LlmOs.Control, LlmOs.Task], strategy: :one_for_one)

{:ok, server} =
  Bandit.start_link(plug: LlmOs.Router, ip: {127, 0, 0, 1}, port: 0, startup_log: false)

{:ok, {_, port}} = ThousandIsland.listener_info(server)
path = Path.join(System.fetch_env!("UNIAPP_DATA"), "ready")
File.write!(path <> ".tmp", "#{System.pid()} #{port}")
File.rename!(path <> ".tmp", path)
Process.sleep(:infinity)
