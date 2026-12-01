defmodule MoneyTrackWeb.PushRegistrationController do
  use MoneyTrackWeb, :controller
  alias MoneyTrack.PushNotifications

  def update(conn, params) do
    case PushNotifications.register(
           conn.assigns.current_session,
           params["deviceToken"],
           params["environment"],
           params["previewKey"]
         ) do
      :ok ->
        send_resp(conn, 204, "")

      {:error, :invalid_registration} ->
        conn
        |> put_status(422)
        |> json(%{
          error: "invalid_notification_registration",
          message: gettext("Invalid notification registration.")
        })

      {:error, :disabled} ->
        conn
        |> put_status(503)
        |> json(%{
          error: "notifications_disabled",
          message: gettext("Shared notifications aren’t available on this server.")
        })

      {:error, :unauthorized} ->
        conn
        |> put_status(401)
        |> json(%{error: "unauthorized", message: gettext("Sign in to continue syncing.")})
    end
  end

  def delete(conn, _params) do
    :ok = PushNotifications.unregister(conn.assigns.current_session)
    send_resp(conn, 204, "")
  end
end
