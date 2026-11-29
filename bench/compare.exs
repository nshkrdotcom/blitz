defmodule Blitz.Bench.Compare do
  def run(paths, gate) do
    records =
      Enum.flat_map(paths, fn path ->
        path
        |> File.stream!()
        |> Enum.reject(&(String.trim(&1) == ""))
        |> Enum.map(&JSON.decode!/1)
      end)

    physical = Enum.filter(records, &(&1["measurement"] == "physical"))
    if physical == [], do: raise("no physical benchmark records in the supplied files")
    invalid = Enum.reject(physical, & &1["work_equivalent"])

    IO.puts("| Scenario | Mode | CPU budget | Samples | Median ms | Range ms | Equivalent |")
    IO.puts("| --- | --- | ---: | ---: | ---: | --- | --- |")

    rows =
      physical
      |> Enum.group_by(&comparison_key/1)
      |> Enum.map(fn {key, group} ->
        values = Enum.sort(Enum.map(group, & &1["elapsed_ms"]))

        row = %{
          key: key,
          records: group,
          median: median(values),
          min: hd(values),
          max: List.last(values),
          equivalent: Enum.all?(group, & &1["work_equivalent"])
        }

        {scenario, mode, options, _seed, _fixture, _path, _scope} = key
        cpu = options["cpu"]

        IO.puts(
          "| #{scenario} | #{mode} | #{cpu || "auto"} | #{length(values)} | #{round(row.median)} | " <>
            "#{round(row.min)}–#{round(row.max)} | #{row.equivalent} |"
        )

        row
      end)

    comparisons =
      Enum.flat_map(rows, fn row ->
        {scenario, mode, options, seed, fixture, path, scope} = row.key

        baseline =
          Enum.find(
            rows,
            &(&1.key == {scenario, "baseline", options, seed, fixture, path, scope})
          )

        if (mode == "nominal" and baseline) && row.equivalent && baseline.equivalent do
          change = 100 * (row.median / baseline.median - 1)

          verdict =
            if change > 10,
              do: "INVESTIGATE >10% wall regression",
              else: "within wall regression gate"

          IO.puts(
            "#{scenario} (#{options["estimates"]}): nominal vs baseline #{Float.round(change, 2)}%; #{verdict}."
          )

          [{scenario, options["estimates"], row, baseline, change}]
        else
          []
        end
      end)

    IO.puts(
      "\nReservations are not measured memory. Attributable memory is gated only when measured."
    )

    IO.puts(
      "Use at least three repeats, inspect raw logs/pressure, and never compare unequal actual work as speed."
    )

    if invalid != [],
      do:
        raise(
          "#{length(invalid)} run(s) failed correctness/work equivalence; no speed claim is valid for those runs"
        )

    case gate do
      :release ->
        require_performance!(comparisons, true)

      :point ->
        require_performance!(comparisons, false)

      gate when gate in [:paired, :paired_smoke] ->
        require_pairs!(physical, comparisons, gate)

      :report ->
        :ok
    end
  end

  defp require_pairs!(physical, comparisons, gate) do
    smoke? = gate == :paired_smoke

    scenarios =
      if smoke?,
        do: ~w(workspace-cold workspace-warm),
        else: ~w(workspace-force workspace-cold workspace-warm workspace-dirty)

    pairs = if smoke?, do: [1], else: [1, 2, 3]
    baseline_commit = "42394bd21764d507253a57b7815bc6df2a547053"

    if length(physical) != 2 * length(scenarios) * length(pairs) or
         Enum.sort(Enum.map(comparisons, &elem(&1, 0))) != Enum.sort(scenarios),
       do: raise("incomplete or mixed default paired comparison")

    candidate_commits =
      physical
      |> Enum.filter(&(&1["mode"] == "nominal"))
      |> Enum.map(& &1["commit"])
      |> Enum.uniq()

    if length(candidate_commits) != 1 or hd(candidate_commits) in [nil, baseline_commit],
      do: raise("candidate revision is not unique")

    Enum.each(comparisons, fn {scenario, estimates, row, baseline, _change} ->
      current = Enum.sort_by(row.records, & &1["pair"])
      old = Enum.sort_by(baseline.records, & &1["pair"])

      if estimates != "defaults" or Enum.map(current, & &1["pair"]) != pairs or
           Enum.map(old, & &1["pair"]) != pairs,
         do: raise("#{scenario}: missing or duplicate sample pair")

      deltas =
        Enum.zip_with(current, old, fn c, b ->
          if not valid_pair?(c, b, baseline_commit, smoke?),
            do: raise("#{scenario} pair #{c["pair"]}: revision, work or actual runtime mismatch")

          c["elapsed_ms"] - b["elapsed_ms"]
        end)

      IO.puts(
        "#{scenario}: paired deltas #{inspect(Enum.map(deltas, &Float.round(&1, 2)))} ms; " <>
          "median paired delta #{Float.round(median(Enum.sort(deltas)), 2)} ms; " <>
          "difference of medians #{Float.round(row.median - baseline.median, 2)} ms."
      )
    end)

    if smoke?, do: IO.puts("Smoke only: not a qualified version comparison.")
  end

  defp valid_pair?(current, old, baseline_commit, smoke?) do
    c = current["work_proof"] || %{}
    b = old["work_proof"] || %{}

    current["version"] == "0.6.0" and old["version"] == "0.5.0" and
      old["commit"] == baseline_commit and old["checkout_dirty"] == false and
      (smoke? or current["checkout_dirty"] == false) and
      current["options"]["diagnostics"] == "off" and old["options"]["diagnostics"] == "off" and
      current["fixture"]["fixture_schema"] == 2 and old["fixture"]["fixture_schema"] == 2 and
      current["expected_work"] == old["expected_work"] and
      c["actual_skip_set"] == current["expected_work"]["skip_set"] and
      c["actual_skip_set"] == b["actual_skip_set"] and
      is_list(c["receipts"]) and c["receipts"] == b["receipts"] and
      get_in(c, ["exact_evidence", "status"]) == "passed"
  end

  defp require_performance!(comparisons, release?) do
    if comparisons == [], do: raise("no comparable baseline and nominal evidence")

    required =
      if release?,
        do:
          Enum.map(
            ~w(cpu workspace-cold workspace-warm workspace-dirty workspace-force),
            &{&1, "controlled"}
          ),
        else: []

    actual = Enum.map(comparisons, fn {scenario, estimates, _, _, _} -> {scenario, estimates} end)

    missing =
      Enum.map(required -- actual, fn {scenario, estimates} ->
        "#{scenario} (#{estimates}): missing comparable baseline and nominal evidence"
      end)

    failures = Enum.flat_map(comparisons, &comparison_failures/1)
    problems = missing ++ failures

    if problems != [] do
      raise "benchmark release gate failed:\n" <> Enum.join(problems, "\n")
    end
  end

  defp comparison_failures({scenario, estimates, row, baseline, change}) do
    label = "#{scenario} (#{estimates})"

    [
      if(min(length(row.records), length(baseline.records)) < 3, do: "fewer than three repeats"),
      if(change > 10, do: "#{Float.round(change, 2)}% median wall-time increase exceeds 10%"),
      peak_failure(row.records, baseline.records)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&"#{label}: #{&1}")
  end

  defp peak_failure(current, baseline) do
    with {:ok, current} <- median_peak(current),
         {:ok, baseline} <- median_peak(baseline) do
      change = 100 * (current / baseline - 1)
      if change > 20, do: "#{Float.round(change, 2)}% median peak-memory increase exceeds 20%"
    else
      :unavailable ->
        IO.puts("Attributable peak memory unavailable; no memory acceptance claim.")
        nil
    end
  end

  defp median_peak(records) do
    peaks = Enum.map(records, &get_in(&1, ["peak_memory_mib", "value"]))

    if Enum.all?(peaks, &(is_number(&1) and &1 > 0)),
      do: {:ok, median(Enum.sort(peaks))},
      else: :unavailable
  end

  defp comparison_key(record) do
    host = record["host"] || %{}

    scope =
      Map.take(host, ~w(platform architecture elixir otp erts parent_schedulers comparison_scope))

    {record["scenario"], record["mode"], record["options"], record["seed"], record["fixture"],
     record["fixture_path"], scope}
  end

  defp median(values) do
    middle = div(length(values), 2)

    if rem(length(values), 2) == 1,
      do: Enum.at(values, middle),
      else: (Enum.at(values, middle - 1) + Enum.at(values, middle)) / 2
  end
end

args =
  case System.argv() do
    ["--" | paths] -> paths
    paths -> paths
  end

{gate, paths} =
  case args do
    ["--release-gate" | paths] -> {:release, paths}
    ["--paired" | paths] -> {:paired, paths}
    ["--paired-smoke" | paths] -> {:paired_smoke, paths}
    ["--point-gate" | paths] -> {:point, paths}
    paths -> {:report, paths}
  end

if paths == [],
  do:
    raise(
      "usage: mix run bench/compare.exs -- [--release-gate|--point-gate|--paired|--paired-smoke] results.ndjson"
    )

Blitz.Bench.Compare.run(paths, gate)
