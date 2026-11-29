defmodule ExTDLib.Handler do
  @moduledoc """
  Behaviour for modules that process a client's updates inside the client process.

  Pass `handler: {MyHandler, arg}` to `ExTDLib.start_client/1`. Callbacks run in the client
  process, in the order TDLib produced the objects, so they must be fast and must not call
  `ExTDLib.call/3` on the same client (that would deadlock). Hand work over to other
  processes instead, or subscribe a process with `ExTDLib.subscribe/1`.

  Callbacks must not crash on the content of an update: `format_status/1` keeps message
  text out of the client's state and last message in a crash report, but the crash
  reason (a `FunctionClauseError` or `MatchError`) carries the term that failed to match,
  and it is logged as is. Match the updates you handle and ignore the rest.

      defmodule MyHandler do
        use ExTDLib.Handler

        @impl true
        def handle_update(%{"@type" => "updateNewMessage"} = update, state) do
          send(state.consumer, {:message, update["message"]})
          {:ok, state}
        end

        def handle_update(_update, state), do: {:ok, state}
      end
  """

  @doc "Initializes the handler state."
  @callback init(arg :: term()) :: {:ok, state :: term()} | {:error, term()}

  @doc """
  Called for every update except `updateAuthorizationState`, which goes to
  `c:handle_auth_state/3`. Objects of types unknown to the schema are delivered as maps too.
  """
  @callback handle_update(update :: map(), state :: term()) :: {:ok, state :: term()}

  @doc "Called on every authorization state change. See `ExTDLib.Auth` for the states."
  @callback handle_auth_state(ExTDLib.Auth.state(), object :: map(), state :: term()) ::
              {:ok, state :: term()}

  defmacro __using__(_opts) do
    quote do
      @behaviour ExTDLib.Handler

      @impl true
      def init(arg), do: {:ok, arg}

      @impl true
      def handle_update(_update, state), do: {:ok, state}

      @impl true
      def handle_auth_state(_auth_state, _object, state), do: {:ok, state}

      defoverridable init: 1, handle_update: 2, handle_auth_state: 3
    end
  end
end
