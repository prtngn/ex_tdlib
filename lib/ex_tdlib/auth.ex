defmodule ExTDLib.Auth do
  @moduledoc """
  Authorization of a client: phone number, code, 2FA password, QR code, registration,
  bot token and log out.

  The client itself answers `authorizationStateWaitTdlibParameters` and, when started with
  `:bot_token`, `authorizationStateWaitPhoneNumber`. Every other state is reported to the
  handler (`c:ExTDLib.Handler.handle_auth_state/3`) and to subscribers as
  `{:ex_tdlib, name, {:auth_state, state, object}}`, and the application answers with the
  functions of this module. Nothing passed here (phone number, code, password) is stored
  by the library: each value goes to TDLib once and is dropped.

  | State | Object fields of interest | Answer with |
  |-------|---------------------------|-------------|
  | `:wait_phone_number` | — | `set_phone/3`, `request_qr/2`, `check_bot_token/2` |
  | `:wait_code` | `code_info` | `submit_code/2`, `resend_code/1` |
  | `:wait_password` | `password_hint`, `has_recovery_email_address` | `submit_password/2` |
  | `:wait_other_device_confirmation` | `link` (`tg://login?token=...`, refreshed every ~30 s) | scan the QR with a logged-in app |
  | `:wait_registration` | `terms_of_service` | `register/4` |
  | `:wait_email_address` | — | `submit_email/2` |
  | `:wait_email_code` | `code_info` | `submit_email_code/2` |
  | `:ready` | — | — |
  | `:logging_out`, `:closing`, `:closed` | — | — |
  """

  @states %{
    "authorizationStateWaitTdlibParameters" => :wait_tdlib_parameters,
    "authorizationStateWaitPhoneNumber" => :wait_phone_number,
    "authorizationStateWaitPremiumPurchase" => :wait_premium_purchase,
    "authorizationStateWaitEmailAddress" => :wait_email_address,
    "authorizationStateWaitEmailCode" => :wait_email_code,
    "authorizationStateWaitCode" => :wait_code,
    "authorizationStateWaitOtherDeviceConfirmation" => :wait_other_device_confirmation,
    "authorizationStateWaitRegistration" => :wait_registration,
    "authorizationStateWaitPassword" => :wait_password,
    "authorizationStateReady" => :ready,
    "authorizationStateLoggingOut" => :logging_out,
    "authorizationStateClosing" => :closing,
    "authorizationStateClosed" => :closed
  }

  @type state ::
          :wait_tdlib_parameters
          | :wait_phone_number
          | :wait_premium_purchase
          | :wait_email_address
          | :wait_email_code
          | :wait_code
          | :wait_other_device_confirmation
          | :wait_registration
          | :wait_password
          | :ready
          | :logging_out
          | :closing
          | :closed
          | :unknown

  @doc """
  Maps a TDLib authorization state type to an atom; unknown types map to `:unknown`.

      iex> ExTDLib.Auth.state_atom("authorizationStateWaitCode")
      :wait_code
  """
  @spec state_atom(String.t()) :: state()
  def state_atom(type), do: Map.get(@states, type, :unknown)

  @doc """
  Sends the phone number (`setAuthenticationPhoneNumber`). `settings` is an optional
  `phoneNumberAuthenticationSettings` map.
  """
  @spec set_phone(ExTDLib.client(), String.t(), map() | nil) :: ExTDLib.result()
  def set_phone(client, phone_number, settings \\ nil) do
    request = %{"@type" => "setAuthenticationPhoneNumber", "phone_number" => phone_number}
    ExTDLib.call(client, put_if(request, "settings", settings))
  end

  @doc """
  Requests QR code authorization (`requestQrCodeAuthentication`). The link to show as a QR
  code arrives in the `:wait_other_device_confirmation` state and is refreshed periodically.
  """
  @spec request_qr(ExTDLib.client(), [integer()]) :: ExTDLib.result()
  def request_qr(client, other_user_ids \\ []) do
    ExTDLib.call(client, %{"@type" => "requestQrCodeAuthentication", "other_user_ids" => other_user_ids})
  end

  @doc "Sends the authentication code (`checkAuthenticationCode`)."
  @spec submit_code(ExTDLib.client(), String.t()) :: ExTDLib.result()
  def submit_code(client, code) do
    ExTDLib.call(client, %{"@type" => "checkAuthenticationCode", "code" => code})
  end

  @doc "Asks Telegram to send the code again (`resendAuthenticationCode`)."
  @spec resend_code(ExTDLib.client()) :: ExTDLib.result()
  def resend_code(client) do
    ExTDLib.call(client, %{"@type" => "resendAuthenticationCode", "reason" => nil})
  end

  @doc "Sends the 2FA password (`checkAuthenticationPassword`)."
  @spec submit_password(ExTDLib.client(), String.t()) :: ExTDLib.result()
  def submit_password(client, password) do
    ExTDLib.call(client, %{"@type" => "checkAuthenticationPassword", "password" => password})
  end

  @doc "Registers a new user (`registerUser`)."
  @spec register(ExTDLib.client(), String.t(), String.t(), boolean()) :: ExTDLib.result()
  def register(client, first_name, last_name \\ "", disable_notification \\ false) do
    ExTDLib.call(client, %{
      "@type" => "registerUser",
      "first_name" => first_name,
      "last_name" => last_name,
      "disable_notification" => disable_notification
    })
  end

  @doc "Sends the login email address (`setAuthenticationEmailAddress`)."
  @spec submit_email(ExTDLib.client(), String.t()) :: ExTDLib.result()
  def submit_email(client, email) do
    ExTDLib.call(client, %{"@type" => "setAuthenticationEmailAddress", "email_address" => email})
  end

  @doc "Sends the code received by email (`checkAuthenticationEmailCode`)."
  @spec submit_email_code(ExTDLib.client(), String.t()) :: ExTDLib.result()
  def submit_email_code(client, code) do
    ExTDLib.call(client, %{
      "@type" => "checkAuthenticationEmailCode",
      "code" => %{"@type" => "emailAddressAuthenticationCode", "code" => code}
    })
  end

  @doc """
  Logs in as a bot (`checkAuthenticationBotToken`). Usually not needed: pass `:bot_token`
  to `ExTDLib.start_client/1` and the client answers `:wait_phone_number` itself.
  """
  @spec check_bot_token(ExTDLib.client(), String.t()) :: ExTDLib.result()
  def check_bot_token(client, token) do
    ExTDLib.call(client, %{"@type" => "checkAuthenticationBotToken", "token" => token})
  end

  @doc """
  Logs out (`logOut`): the session is terminated at Telegram and the local database is
  destroyed. The client process then receives `:closed` and stops.
  """
  @spec log_out(ExTDLib.client()) :: ExTDLib.result()
  def log_out(client), do: ExTDLib.call(client, %{"@type" => "logOut"})

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)
end
