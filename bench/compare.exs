defmodule Blitz.Bench.Compare do
  def run(paths) do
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
      |> Enum.group_by(fn record ->
        {record["scenario"], record["mode"], record["options"]["cpu"],
         record["options"]["memory_mib"], record["options"]["diagnostics"],
         record["options"]["estimates"], record["seed"], record["fixture"]}
      end)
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

        {scenario, mode, cpu, _memory, _diagnostics, _estimates, _seed, _fixture} = key

        IO.puts(
          "| #{scenario} | #{mode} | #{cpu || "auto"} | #{length(values)} | #{round(row.median)} | " <>
            "#{round(row.min)}–#{round(row.max)} | #{row.equivalent} |"
        )

        row
      end)

    Enum.each(rows, fn row ->
      {scenario, mode, cpu, memory, diagnostics, estimates, seed, fixture} = row.key

      baseline =
        Enum.find(
          rows,
          &(&1.key == {scenario, "baseline", cpu, memory, diagnostics, estimates, seed, fixture})
        )

      if (mode == "nominal" and baseline) && row.equivalent && baseline.equivalent do
        change = 100 * (row.median / baseline.median - 1)

        gate =
          if change > 10,
            do: "INVESTIGATE >10% wall regression",
            else: "within wall regression gate"

        IO.puts("#{scenario}: nominal vs baseline #{Float.round(change, 2)}%; #{gate}.")
      end
    end)

    IO.puts(
      "\nReservations are not measured memory. Missing attributable peaks cannot satisfy the 20% memory gate."
    )

    IO.puts(
      "Use at least three repeats, inspect raw logs/pressure, and never compare unequal actual work as speed."
    )

    if invalid != [],
      do:
        raise(
          "#{length(invalid)} run(s) failed correctness/work equivalence; no speed claim is valid for those runs"
        )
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

if args == [], do: raise("usage: mix run bench/compare.exs -- results.ndjson [more.ndjson]")
Blitz.Bench.Compare.run(args)
