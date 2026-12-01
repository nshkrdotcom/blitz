defmodule Blitz.Resources do
  @moduledoc """
  Host resource discovery and advisory admission arithmetic for one Blitz run.

  CPU capacity honors the inherited OS affinity mask, online schedulers,
  visible cgroup CPU quotas, and optional ceilings. CPU and memory reservations
  are advisory admission budgets, not kernel-enforced core masks or RSS limits.
  Available memory is checked before admission. Lost required telemetry blocks
  admission; initially unknown optional telemetry permits at most one worker.
  """

  @mib 1_048_576
  @unbounded_cgroup_limit Bitwise.bsl(1, 62)

  @doc "Detect resources and optionally lower the CPU/memory budget."
  def detect(ceilings \\ []) do
    ceilings = validate_ceilings!(ceilings)
    linux? = :os.type() == {:unix, :linux}

    groups =
      if linux?, do: cgroups(read("/proc/self/cgroup"), read("/proc/self/mountinfo")), else: []

    ids = if linux?, do: affinity_ids(read("/proc/self/status")), else: []

    counts = [
      System.schedulers_online(),
      :erlang.system_info(:logical_processors_available),
      length(ids),
      ceilings[:cpu] | quotas(groups)
    ]

    cpu = counts |> Enum.filter(&(is_number(&1) and &1 > 0)) |> Enum.min()
    memory_groups = Enum.filter(groups, &visible_memory_controller?/1)
    ceiling = minimum([physical_mib(memory_groups, linux?), ceilings[:memory_mib]])
    headroom = available_mib(memory_groups, linux?)
    available = if is_integer(headroom), do: headroom

    %{
      cpu: cpu,
      cpu_millis: max(1, floor(cpu * 1000)),
      memory_mib: if(headroom == :unknown, do: nil, else: minimum([ceiling, available])),
      memory_ceiling: ceiling,
      groups: memory_groups,
      linux?: linux?,
      observed?: is_integer(headroom),
      telemetry_required?: headroom == :unknown
    }
  end

  @doc false
  def validate_ceilings!(ceilings) do
    ceilings = Keyword.validate!(ceilings, [:cpu, :memory_mib])
    Enum.each(ceilings, fn {key, value} -> positive!(key, value) end)
    ceilings
  end

  @doc false
  def headroom(budget), do: available_mib(budget.groups, budget.linux?)

  defp physical_mib(groups, true) do
    host =
      case Regex.run(~r/^MemTotal:\s+(\d+)\s+kB/m, read("/proc/meminfo"), capture: :all_but_first) do
        [kb] -> String.to_integer(kb) * 1024
        _ -> nil
      end

    limits =
      Enum.map(groups, fn
        {"cgroup2", _, dir} ->
          bounded_limit(read(Path.join(dir, "memory.max")))

        {"cgroup", controllers, dir} ->
          if "memory" in controllers,
            do: bounded_limit(read(Path.join(dir, "memory.limit_in_bytes")))
      end)

    reserve(minimum([host | limits]))
  end

  defp physical_mib(_, _), do: nil

  defp bounded_limit(text) do
    case integer(text) do
      value when is_integer(value) and value >= 0 and value < @unbounded_cgroup_limit -> value
      _ -> nil
    end
  end

  @doc false
  def affinity_ids(status) do
    case Regex.run(~r/^Cpus_allowed_list:\s*([0-9,\-]+)\s*$/m, status, capture: :all_but_first) do
      [mask] ->
        mask
        |> String.split(",", trim: true)
        |> Enum.flat_map(&cpu_range/1)
        |> Enum.uniq()
        |> Enum.sort()

      _ ->
        []
    end
  end

  defp cpu_range(part) do
    case String.split(part, "-", parts: 2) do
      [id] -> [String.to_integer(id)]
      [first, last] -> Enum.to_list(String.to_integer(first)..String.to_integer(last))
    end
  end

  @doc false
  def cgroups(membership, mountinfo) do
    entries =
      for line <- String.split(membership, "\n", trim: true),
          [_id, controllers, path] <- [String.split(line, ":", parts: 3)],
          do: {String.split(controllers, ",", trim: true), path}

    for line <- String.split(mountinfo, "\n", trim: true),
        [left, right] <- [String.split(line, " - ", parts: 2)],
        [_, _, _, root, mount | _] <- [String.split(left)],
        [kind, _source, options | _] <- [String.split(right)],
        kind in ["cgroup", "cgroup2"],
        {controllers, path} <- entries,
        group_matches?(kind, controllers, options),
        resolved = mount_path(root, mount, path),
        not is_nil(resolved),
        directory <- ancestors(resolved, unescape(mount)),
        uniq: true,
        do: {kind, controllers, directory}
  end

  defp group_matches?("cgroup2", controllers, _options), do: controllers == []

  defp group_matches?("cgroup", controllers, options),
    do: Enum.any?(controllers, &(&1 in String.split(options, ",")))

  defp mount_path(root, mount, path) do
    root = unescape(root)
    mount = unescape(mount)
    path = unescape(path)

    cond do
      ".." in Path.split(path) ->
        nil

      path == root ->
        mount

      path == "/" and (root == "/" or mount == "/sys/fs/cgroup") ->
        mount

      root == "/" ->
        Path.join(mount, String.trim_leading(path, "/"))

      String.starts_with?(path, root <> "/") ->
        Path.join(mount, String.replace_prefix(path, root <> "/", ""))

      true ->
        nil
    end
  end

  defp unescape(path) do
    Regex.replace(~r/\\([0-7]{3})/, path, fn _, octal -> <<String.to_integer(octal, 8)>> end)
  end

  defp ancestors(path, mount) do
    if path == mount or path == Path.dirname(path),
      do: [path],
      else: [path | ancestors(Path.dirname(path), mount)]
  end

  defp quotas(groups) do
    Enum.flat_map(groups, fn
      {"cgroup2", _, dir} ->
        quota(String.split(read(Path.join(dir, "cpu.max"))))

      {"cgroup", controllers, dir} ->
        if "cpu" in controllers,
          do:
            quota([
              read(Path.join(dir, "cpu.cfs_quota_us")),
              read(Path.join(dir, "cpu.cfs_period_us"))
            ]),
          else: []
    end)
  end

  @doc false
  def quota([amount, period]) do
    with amount when is_integer(amount) and amount > 0 <- integer(amount),
         period when is_integer(period) and period > 0 <- integer(period) do
      [amount / period]
    else
      _ -> []
    end
  end

  def quota(_), do: []

  defp available_mib(groups, true) do
    host =
      case Regex.run(~r/^MemAvailable:\s+(\d+)\s+kB/m, read("/proc/meminfo"),
             capture: :all_but_first
           ) do
        [kb] -> String.to_integer(kb) * 1024
        _ -> nil
      end

    headroom =
      Enum.map(groups, fn
        {"cgroup2", _, dir} ->
          remaining(dir, "memory.max", "memory.current", "inactive_file")

        {"cgroup", controllers, dir} ->
          if "memory" in controllers do
            remaining(
              dir,
              "memory.limit_in_bytes",
              "memory.usage_in_bytes",
              "total_inactive_file"
            )
          end
      end)

    combine_headroom(host, headroom)
  end

  defp available_mib(_, false) do
    if :os.type() == {:unix, :darwin}, do: darwin_memory()
  end

  # An unlimited controller supplies no bound. A missing optional host
  # sample is different from an unreadable or lost finite controller.
  @doc false
  def combine_headroom(host, limits) do
    cond do
      :unknown in limits -> :unknown
      is_integer(host) -> reserve(minimum([host | limits]))
      Enum.any?(limits, &is_integer/1) -> :unknown
      true -> nil
    end
  end

  defp darwin_memory do
    with executable when is_binary(executable) <- System.find_executable("vm_stat"),
         {text, 0} <- System.cmd(executable, [], stderr_to_stdout: true) do
      reserve(darwin_available(text))
    else
      _ -> nil
    end
  rescue
    ErlangError -> nil
  end

  @doc false
  def darwin_available(text) do
    with [size] <- Regex.run(~r/page size of (\d+) bytes/, text, capture: :all_but_first),
         [_ | _] = pages <-
           Regex.scan(~r/^Pages (?:free|inactive|speculative):\s+(\d+)\./m, text,
             capture: :all_but_first
           ) do
      Enum.sum(Enum.map(pages, fn [value] -> String.to_integer(value) end)) *
        String.to_integer(size)
    else
      _ -> nil
    end
  end

  defp visible_memory_controller?({"cgroup2", _, dir}),
    do: File.stat(Path.join(dir, "memory.max")) != {:error, :enoent}

  defp visible_memory_controller?({"cgroup", controllers, dir}),
    do:
      "memory" in controllers and
        File.stat(Path.join(dir, "memory.limit_in_bytes")) != {:error, :enoent}

  defp remaining(dir, limit_file, usage_file, stat_key) do
    case File.read(Path.join(dir, limit_file)) do
      {:ok, text} ->
        limit = String.trim(text)

        cond do
          limit == "max" ->
            nil

          is_integer(integer(limit)) and integer(limit) >= @unbounded_cgroup_limit ->
            nil

          is_integer(bounded_limit(limit)) ->
            remaining_bytes(
              limit,
              read(Path.join(dir, usage_file)),
              read(Path.join(dir, "memory.stat")),
              stat_key
            ) || :unknown

          true ->
            :unknown
        end

      # Every selected memory controller was visible at discovery. Losing its
      # limit file later must not widen admission, even if the error is ENOENT.
      {:error, _} ->
        :unknown
    end
  end

  @doc false
  def admission_headroom(_budget, _reserved, _active, _observed, :unknown), do: 0

  def admission_headroom(budget, _reserved, active, observed?, nil) do
    cond do
      observed? or budget.telemetry_required? -> 0
      active > 0 -> 0
      true -> :single
    end
  end

  def admission_headroom(budget, reserved, _active, _observed, headroom) do
    max(0, min(budget.memory_ceiling || headroom, headroom) - reserved)
  end

  @doc false
  def remaining_bytes(limit_text, usage_text, stat_text, stat_key) do
    with limit when is_integer(limit) and limit >= 0 and limit < @unbounded_cgroup_limit <-
           integer(limit_text),
         usage when is_integer(usage) and usage >= 0 <- integer(usage_text) do
      reclaimable = min(usage, stat_value(stat_text, stat_key))
      effective_usage = max(0, usage - reclaimable)
      max(0, limit - effective_usage)
    else
      _ -> nil
    end
  end

  defp stat_value(stat_text, key) do
    case Regex.run(~r/^#{Regex.escape(key)}\s+(\d+)\s*$/m, stat_text, capture: :all_but_first) do
      [value] -> String.to_integer(value)
      _ -> 0
    end
  end

  defp reserve(nil), do: nil
  defp reserve(bytes), do: div(bytes * 85, 100 * @mib)

  defp minimum(values) do
    values |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end)
  end

  defp integer(text) do
    case Integer.parse(text) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, text} -> String.trim(text)
      _ -> ""
    end
  end

  defp positive!(:cpu, value) when is_number(value) and value >= 0.001, do: :ok
  defp positive!(:memory_mib, value) when is_integer(value) and value > 0, do: :ok

  defp positive!(key, _value),
    do: raise(ArgumentError, "#{key} budget must be positive (memory in whole MiB)")
end
