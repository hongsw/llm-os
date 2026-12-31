defmodule LlmOs.Providers do
  @moduledoc "Fixed, boot-configured providers. No request can select a destination."
  use GenServer
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def init(opts) do
    config =
      Keyword.get_lazy(opts, :config, fn ->
        with path when is_binary(path) <- LlmOs.Cmdline.get("llmos.providers_file"),
             {:ok, bytes} <- File.read(path),
             true <- byte_size(bytes) <= 65_536,
             {:ok, %{} = config} <- JSON.decode(bytes),
             do: config,
             else: (_ -> %{})
      end)

    {:ok, %{config: config, active: %{}}}
  end

  def config(model, kind), do: GenServer.call(__MODULE__, {:config, model, kind})
  def claim(key), do: GenServer.call(__MODULE__, {:claim, key})

  def handle_call({:config, model, kind}, _, s) do
    result =
      case s.config[model] do
        %{"kind" => ^kind, "url" => url} = c when is_binary(url) ->
          with {:ok, u} <- URI.new(url),
               true <- u.scheme in ["http", "https"],
               true <- is_binary(u.host) and u.host != "",
               true <- is_nil(u.userinfo),
               true <- is_nil(u.fragment) and is_nil(u.query) do
            {:ok, Map.put(c, :uri, u)}
          else
            _ -> {:error, :provider_unavailable}
          end

        nil ->
          {:error, :invalid_request}

        _ ->
          {:error, :provider_unavailable}
      end

    {:reply, result, s}
  end

  def handle_call({:claim, key}, {pid, _}, s) do
    if Map.has_key?(s.active, key) do
      {:reply, {:error, :busy}, s}
    else
      ref = Process.monitor(pid)
      {:reply, :ok, %{s | active: Map.put(s.active, key, {pid, ref})}}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, s) do
    {:noreply, %{s | active: Map.reject(s.active, fn {_, {_, r}} -> r == ref end)}}
  end
end
