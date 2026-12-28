defmodule LlmOs.Apps.Access do
  @moduledoc """
  What an app may ask of the machine on the local listeners
  (docs/security-layers.ko.md section 3.3): chat, read the state and the
  lists, use the devices it was allowed, and give up its own permissions.

  Settings, approvals, tasks and their verdicts, and the screen are for the
  home screen or the administrator. An app that carries an admin token
  (`x-llmos-admin-token`) is judged by it, as a client on the network is.

  A route that changes something and is not named here is refused, so a new
  one is closed to apps until somebody opens it.
  """

  @doc """
  The request of `id`, with what it may do marked: `{:ok, conn}` or
  `:refused`. `llmos_local` is the trust of the person at the machine; an app
  has it for its own `/apps/<id>/` only.
  """
  def check(conn, "home"), do: {:ok, Plug.Conn.put_private(conn, :llmos_local, true)}

  def check(%{method: method, path_info: path} = conn, id) do
    cond do
      match?(["apps", ^id | _], path) -> {:ok, Plug.Conn.put_private(conn, :llmos_local, true)}
      # Another app: as from the network, only one that is exposed there.
      match?(["apps", _ | _], path) -> {:ok, conn}
      method in ["GET", "HEAD"] -> {:ok, conn}
      method == "POST" and may_post?(path) -> {:ok, conn}
      true -> :refused
    end
  end

  defp may_post?(["v1", "chat", "completions"]), do: true
  defp may_post?(["v1", "llmos", "devices" | _]), do: true
  # These ask for the admin token themselves, of everybody but the home screen.
  defp may_post?(["v1", "llmos", "setup"]), do: true
  defp may_post?(["v1", "llmos", "tasks"]), do: true
  defp may_post?(["v1", "llmos", "tasks", _, "external_verdict"]), do: true
  defp may_post?(["v1", "llmos", "approvals", _]), do: true
  defp may_post?(_), do: false

  @doc "Who asks on a local listener: an app's id, `\"home\"`, or nil (the network)."
  def caller(conn), do: conn.private[:llmos_caller]

  @doc "The app that asks, or nil when it is the home screen or the network."
  def app(conn), do: if(caller(conn) == "home", do: nil, else: caller(conn))

  @doc "403 `app_not_allowed`."
  def refuse(conn, msg), do: LlmOs.Router.error(conn, 403, msg, "permission_error", "app_not_allowed")
end
