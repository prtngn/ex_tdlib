defmodule ExTDLib.RateLimit do
  @moduledoc false
  # Sliding-window limiter: at most `limit` units within any `window_ms` interval.
  # `entries` is a list of {timestamp_ms, cost}, newest first. `reserve/5` books `cost`
  # units at the earliest moment allowed and returns how long the caller must wait.

  @spec reserve([{integer(), pos_integer()}], integer(), pos_integer(), pos_integer(), pos_integer()) ::
          {non_neg_integer(), [{integer(), pos_integer()}]}
  def reserve(entries, now, cost, limit, window_ms) do
    cost = min(cost, limit)
    entries = Enum.filter(entries, fn {t, _} -> t > now - window_ms end)
    at = earliest(Enum.reverse(entries), now, cost, limit, window_ms)
    {max(at - now, 0), [{at, cost} | entries]}
  end

  # entries oldest first; find the first time t >= max(now, last booking) such that the units booked
  # in (t - window, t] plus cost fit into limit.
  defp earliest(entries, now, cost, limit, window_ms) do
    # Bookings are kept in time order, so a new one never goes before the last one.
    floor = Enum.reduce(entries, now, fn {t, _}, acc -> max(t, acc) end)
    candidates = [floor | Enum.map(entries, fn {t, _} -> t + window_ms end)]

    candidates
    |> Enum.filter(&(&1 >= floor))
    |> Enum.sort()
    |> Enum.find(fn t ->
      used =
        entries |> Enum.filter(fn {e, _} -> e > t - window_ms and e <= t end) |> Enum.map(&elem(&1, 1)) |> Enum.sum()

      used + cost <= limit
    end)
  end
end
