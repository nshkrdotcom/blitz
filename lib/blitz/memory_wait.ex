defmodule Blitz.MemoryWait do
  @moduledoc false

  def new(limit), do: %{limit: limit, used: 0, since: nil, next_at: nil, backoff: 250}

  def charge(state, now) do
    if state.since do
      %{state | used: state.used + max(0, now - state.since), since: now}
    else
      state
    end
  end

  def pause(state, now) do
    state = charge(state, now)
    %{state | since: nil}
  end

  def update(state, now, blocked?, active) do
    state = charge(state, now)

    cond do
      not blocked? ->
        %{state | since: nil, next_at: nil}

      active == 0 ->
        %{
          state
          | since: now,
            next_at:
              min(
                state.next_at || now + state.backoff,
                now + max(0, state.limit - state.used)
              )
        }

      true ->
        %{state | since: nil, next_at: state.next_at || now + state.backoff}
    end
  end

  def retried(state, now) do
    %{state | next_at: now + min(2000, state.backoff * 2), backoff: min(2000, state.backoff * 2)}
  end

  def recovered(state, now) do
    state = charge(state, now)
    %{state | since: nil, next_at: nil, backoff: 250}
  end

  def exhausted?(state, now), do: charge(state, now).used >= state.limit
end
