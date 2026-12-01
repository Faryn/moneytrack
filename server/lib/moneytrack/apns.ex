defmodule MoneyTrack.APNS do
  @moduledoc "Delivers the sharing outbox to APNs over HTTP/2."
  use GenServer
  require Logger

  @hosts %{
    "development" => "https://api.sandbox.push.apple.com",
    "production" => "https://api.push.apple.com"
  }
  @token_age_seconds 50 * 60
  @poll_interval 5_000

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  def accepts_environment?(environment) do
    case Application.get_env(:moneytrack, :apns) do
      nil -> true
      config -> Keyword.fetch!(config, :environment) == environment
    end
  end

  @impl true
  def init(config) do
    with {:ok, key} <- load_key(config[:key_path]),
         true <- apple_id?(config[:key_id]) and apple_id?(config[:team_id]),
         true <-
           is_binary(config[:topic]) and Regex.match?(~r/\A[A-Za-z0-9.-]+\z/, config[:topic]),
         true <- Map.has_key?(@hosts, config[:environment]) do
      Process.send_after(self(), :poll, @poll_interval)

      {:ok,
       %{
         config: Keyword.take(config, [:key_id, :team_id, :topic, :environment]),
         key: key,
         authorization: nil
       }}
    else
      _ -> {:stop, :invalid_apns_configuration}
    end
  end

  @impl true
  def handle_info(:poll, state) do
    authorization =
      authorization(state.authorization, state.key, state.config, System.system_time(:second))

    MoneyTrack.PushNotifications.deliver_pending(fn environment, token, id, expiry, payload ->
      deliver(state.config, authorization.value, environment, token, id, expiry, payload)
    end)

    Process.send_after(self(), :poll, @poll_interval)
    {:noreply, %{state | authorization: authorization}}
  end

  @impl true
  def format_status(status), do: Map.update(status, :state, nil, fn _ -> :redacted end)

  def load_key(path) when is_binary(path) do
    with {:ok, pem} <- File.read(path),
         %JOSE.JWK{} = key <- JOSE.JWK.from_pem(pem),
         {_, %{"kty" => "EC", "crv" => "P-256", "d" => _}} <- JOSE.JWK.to_map(key) do
      {:ok, key}
    else
      _ -> {:error, :invalid_apns_key}
    end
  rescue
    _ -> {:error, :invalid_apns_key}
  end

  def load_key(_), do: {:error, :invalid_apns_key}

  def authorization(%{issued_at: issued_at} = cached, _key, _config, now)
      when now >= issued_at and now - issued_at < @token_age_seconds,
      do: cached

  def authorization(_, key, config, now) do
    header = %{"alg" => "ES256", "kid" => Keyword.fetch!(config, :key_id)}
    claims = %{"iss" => Keyword.fetch!(config, :team_id), "iat" => now}
    {_, token} = key |> JOSE.JWT.sign(header, claims) |> JOSE.JWS.compact()
    %{issued_at: now, value: token}
  end

  defp deliver(config, authorization, environment, token, id, expiry, payload) do
    if environment == Keyword.fetch!(config, :environment) do
      url = Map.fetch!(@hosts, environment) <> "/3/device/" <> token

      response =
        Req.post(url,
          headers: [
            {"authorization", "bearer " <> authorization},
            {"apns-topic", Keyword.fetch!(config, :topic)},
            {"apns-push-type", "alert"},
            {"apns-id", id},
            {"apns-collapse-id", id},
            {"apns-expiration", expiry |> DateTime.to_unix() |> Integer.to_string()}
          ],
          json: payload,
          connect_options: [protocols: [:http2], timeout: 5_000],
          receive_timeout: 10_000,
          request_timeout: 15_000,
          redirect: false,
          retry: false
        )

      delivery_result(response)
    else
      :discard
    end
  end

  defp delivery_result({:ok, %Req.Response{status: 200}}), do: :ok

  defp delivery_result({:ok, %Req.Response{status: 410, body: %{"reason" => reason} = body}})
       when reason in ["Unregistered", "ExpiredToken"],
       do: {:invalid_token, body["timestamp"]}

  defp delivery_result({:ok, %Req.Response{status: 429} = response}) do
    delay = if response.body == %{"reason" => "TooManyProviderTokenUpdates"}, do: 1_200, else: 120

    case Req.Response.get_header(response, "retry-after") do
      [value | _] ->
        case Integer.parse(value) do
          {seconds, ""} -> {:retry, max(delay, min(seconds, 86_400))}
          _ -> {:retry, delay}
        end

      _ ->
        {:retry, delay}
    end
  end

  defp delivery_result({:ok, %Req.Response{status: status}}) when status in 500..599,
    do: {:retry, 900}

  defp delivery_result({:ok, %Req.Response{status: 403, body: %{"reason" => reason}}})
       when reason != "Forbidden" do
    Logger.warning("APNs rejected provider authentication (HTTP 403)")
    {:retry, 900}
  end

  defp delivery_result({:ok, %Req.Response{status: status}}) do
    Logger.warning("APNs rejected a push request (HTTP #{status})")
    :discard
  end

  defp delivery_result({:error, _error}), do: {:retry, 120}

  defp apple_id?(value), do: is_binary(value) and Regex.match?(~r/\A[A-Z0-9]{10}\z/, value)
end
