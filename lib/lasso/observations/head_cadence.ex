defmodule Lasso.Observations.HeadCadence do
  @moduledoc """
  A chain's block cadence, measured from attributed head observations.

  A sample is one route's head advancing across a window: the elapsed time
  between two observations of the same upstream transport and the blocks it
  gained.

  Credit runs at twice the chain's rate, as it does for the seed. That rate is
  the upper median, across the upstreams with samples, of each upstream's
  upper-median window. A catch-up burst, a load-balanced backend that reports a
  lower head and then a higher one, or a bogus jump moves only its own
  upstream's value, and among two or more upstreams one cannot make the rate
  faster; with two the slower one sets it. A lone upstream sets the rate alone.
  If it misreports in most of its windows, the credit can keep a route from
  being deferred for a block it lacks; in a profile that observes one upstream,
  that route is the upstream's own, since no other has an observation to
  credit. A seed bounds the rate, so the credit is never slower than the
  seed's. Upstreams are told apart by instance; two instances that share a
  backend count as two.

  The measurement qualifies with enough samples over enough time, from however
  many upstreams have them, so an upstream joining or leaving changes the rate
  without a return to the seed. Until then the configured seed applies, and
  without a seed cadence stays unknown. Nothing here adapts routing
  tolerances; the band is the caller's.
  """

  @window_ms 10_000
  @max_sample_ms 300_000
  @min_samples 8
  @min_elapsed_ms 30_000

  @type route :: LassoCore.Budget.endpoint_key()
  @type sample :: %{
          elapsed_ms: pos_integer(),
          blocks: pos_integer(),
          route: route(),
          at_ms: integer()
        }
  @type anchor :: %{height: non_neg_integer(), at_ms: integer()}
  @type samples :: %{anchors: %{route() => anchor()}, samples: [sample()]}
  @type source :: :measured | :seed | :unknown

  @type t :: %__MODULE__{
          source: source(),
          credit_block_time_ms: pos_integer() | nil,
          expires_at_ms: integer() | nil
        }

  defstruct source: :unknown, credit_block_time_ms: nil, expires_at_ms: nil

  @spec empty() :: samples()
  def empty, do: %{anchors: %{}, samples: []}

  @doc """
  Folds one observation of a route into the samples. A route's first
  observation anchors it; a later, higher observation at least one window
  after the anchor becomes a sample and re-anchors the route. A lower
  observation, or one more than the longest plausible sample after the
  anchor, only re-anchors. The state keeps as many of its latest samples as a
  measurement needs.
  """
  @spec observe(samples(), route(), non_neg_integer(), integer()) :: samples()
  def observe(%{anchors: anchors, samples: samples} = state, route, height, at_ms)
      when is_integer(height) and height >= 0 and is_integer(at_ms) do
    anchors =
      Map.filter(anchors, fn {_route, anchor} -> at_ms - anchor.at_ms <= @max_sample_ms end)

    samples = Enum.filter(samples, &(at_ms - &1.at_ms <= @max_sample_ms))
    state = %{state | anchors: anchors, samples: samples}
    anchor = %{height: height, at_ms: at_ms}

    case Map.get(anchors, route) do
      %{at_ms: anchored_at} when at_ms < anchored_at ->
        state

      %{height: anchored_height, at_ms: anchored_at}
      when height > anchored_height and at_ms - anchored_at >= @window_ms and
             at_ms - anchored_at <= @max_sample_ms ->
        sample = %{
          elapsed_ms: at_ms - anchored_at,
          blocks: height - anchored_height,
          route: route,
          at_ms: at_ms
        }

        %{
          state
          | anchors: Map.put(anchors, route, anchor),
            samples: Enum.take([sample | samples], @min_samples)
        }

      %{height: anchored_height, at_ms: anchored_at}
      when height >= anchored_height and at_ms - anchored_at <= @max_sample_ms ->
        state

      _missing_regressed_or_too_old ->
        %{state | anchors: Map.put(anchors, route, anchor)}
    end
  end

  @doc "Retains each route's windows by age, independently of route count."
  @spec prune(samples(), integer()) :: samples()
  def prune(%{anchors: anchors, samples: samples}, now_ms) do
    %{
      anchors:
        Map.filter(anchors, fn {_route, anchor} ->
          now_ms - anchor.at_ms <= @max_sample_ms
        end),
      samples: Enum.filter(samples, &(now_ms - &1.at_ms <= @max_sample_ms))
    }
  end

  @doc """
  The cadence the retained samples measure, or an unknown cadence. A measurement expires when
  its windows, aging out oldest first, would no longer qualify.
  """
  @spec resolve(samples()) :: t()
  def resolve(%{samples: samples}) do
    if qualifies?(samples) do
      upstream_rates =
        samples
        |> Enum.group_by(&upstream(&1.route), &(&1.elapsed_ms / &1.blocks))
        |> Enum.map(fn {_upstream, rates} -> upper_median(rates) end)

      %__MODULE__{
        source: :measured,
        credit_block_time_ms: max(div(ceil_ms(upper_median(upstream_rates)), 2), 1),
        expires_at_ms: expiry(Enum.sort_by(samples, & &1.at_ms))
      }
    else
      %__MODULE__{}
    end
  end

  @doc """
  Applies scalar expiry and the plan's seed without reading cadence samples. A
  measured credit slower than the seed's takes the seed's.
  """
  @spec with_seed(t() | nil, pos_integer() | nil, integer()) :: t()
  def with_seed(cadence, seed_ms, now_ms \\ System.system_time(:millisecond))

  def with_seed(%__MODULE__{source: :measured, expires_at_ms: expiry} = cadence, seed_ms, now_ms)
      when now_ms < expiry do
    credit_ms =
      if is_integer(seed_ms) and seed_ms > 0,
        do: min(cadence.credit_block_time_ms, seed_credit_ms(seed_ms)),
        else: cadence.credit_block_time_ms

    %{cadence | credit_block_time_ms: credit_ms}
  end

  def with_seed(_cadence, seed_ms, _now_ms), do: fallback(seed_ms)

  @doc "Blocks a route could have produced since an observation of the given age."
  @spec credit_blocks(t(), non_neg_integer()) :: non_neg_integer() | nil
  def credit_blocks(%__MODULE__{credit_block_time_ms: nil}, _age_ms), do: nil

  def credit_blocks(%__MODULE__{credit_block_time_ms: block_time_ms}, age_ms)
      when is_integer(age_ms) and age_ms >= 0,
      do: div(age_ms + block_time_ms - 1, block_time_ms)

  defp fallback(seed_ms) when is_integer(seed_ms) and seed_ms > 0,
    do: %__MODULE__{source: :seed, credit_block_time_ms: seed_credit_ms(seed_ms)}

  defp fallback(_seed_ms), do: %__MODULE__{}

  defp seed_credit_ms(seed_ms), do: max(div(seed_ms, 2), 1)

  defp qualifies?(samples),
    do: length(samples) >= @min_samples and span_ms(samples) >= @min_elapsed_ms

  defp span_ms([]), do: 0

  defp span_ms(samples) do
    Enum.max(Enum.map(samples, & &1.at_ms)) -
      Enum.min(Enum.map(samples, &(&1.at_ms - &1.elapsed_ms)))
  end

  # Samples oldest first: the measurement lasts until the oldest window whose loss would leave
  # the rest short of qualifying ages out.
  defp expiry([oldest | rest]) do
    if qualifies?(rest), do: expiry(rest), else: oldest.at_ms + @max_sample_ms + 1
  end

  defp upstream({instance, _transport}), do: instance

  defp upper_median(values), do: values |> Enum.sort() |> Enum.at(div(length(values), 2))

  defp ceil_ms(rate), do: max(trunc(Float.ceil(rate * 1.0)), 1)
end
