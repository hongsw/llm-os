for app <- [:bandit, :mint, :public_key], do: {:ok, _} = Application.ensure_all_started(app)
ExUnit.start()
