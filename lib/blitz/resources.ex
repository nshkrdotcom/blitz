defmodule Blitz.Resources do
  @moduledoc """
  Host resource discovery and admission arithmetic for one Blitz run.

  CPU reservations use the current affinity mask, online schedulers and cgroup
  quotas. Linux workers inherit disjoint CPU masks when taskset is available.
  Memory reservations are estimates, not kernel-enforced limits. Available
  memory is checked again before admission. Unknown memory permits one worker.
  """

  @mib 1_048_576

  @doc "Detect resources and optionally lower the CPU/memory budget."
  def detect(ceilings \\ []) do
    ceilings = Keyword.validate!(ceilings, [:cpu, :memory_mib])
    Enum.each(ceilings, fn {key, value} -> positive!(key, value) end)
    linux? = :os.type() == {:unix, :linux}

    groups =
      if linux?, do: cgroups(read("/proc/self/cgroup"), read("/proc/self/mountinfo")), else: []

    ids = if linux?, do: affinity_ids(read("/proc/self/status")), else: []
    schedulers = System.schedulers_online()
    available = :erlang.system_info(:logical_processors_available)
    counts = [schedulers, available, length(ids), ceilings[:cpu] | quotas(groups)]
    cpu = counts |> Enum.filter(&(is_integer(&1) and &1 > 0)) |> Enum.min()
    memory = available_mib(groups, linux?)
    memory = minimum([memory, ceilings[:memory_mib]])

    %{
      cpu: cpu,
      ids: if(ids == [], do: Enum.to_list(0..(cpu - 1)), else: Enum.take(ids, cpu)),
      memory_mib: memory,
      groups: groups,
      linux?: linux?,
      taskset: if(linux? and ids != [], do: System.find_executable("taskset"), else: nil)
    }
  end

  @doc false
  def headroom(budget), do: available_mib(budget.groups, budget.linux?)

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
        directory <- ancestors(mount_path(root, mount, path), unescape(mount)),
        do: {kind, controllers, directory}
  end

  defp group_matches?("cgroup2", controllers, _options), do: controllers == []

  defp group_matches?("cgroup", controllers, options),
    do: Enum.any?(controllers, &(&1 in String.split(options, ",")))

  defp mount_path(root, mount, path) do
    root = unescape(root)
    mount = unescape(mount)
    path = unescape(path)
    relative = Path.relative_to(path, root)

    cond do
      path == root ->
        mount

      Path.type(relative) == :relative and not String.starts_with?(relative, "..") ->
        Path.join(mount, relative)

      true ->
        mount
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

  defp quota([amount, period]) do
    with amount when is_integer(amount) and amount > 0 <- integer(amount),
         period when is_integer(period) and period > 0 <- integer(period) do
      [max(1, div(amount, period))]
    else
      _ -> []
    end
  end

  defp quota(_), do: []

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
          remaining(dir, "memory.max", "memory.current")

        {"cgroup", controllers, dir} ->
          if "memory" in controllers,
            do: remaining(dir, "memory.limit_in_bytes", "memory.usage_in_bytes")
      end)

    reserve(minimum([host | headroom]))
  end

  defp available_mib(_, false) do
    if :os.type() == {:unix, :darwin}, do: darwin_memory()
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

  defp remaining(dir, limit_file, usage_file) do
    with limit when is_integer(limit) and limit >= 0 <- integer(read(Path.join(dir, limit_file))),
         usage when is_integer(usage) and usage >= 0 <- integer(read(Path.join(dir, usage_file))) do
      max(0, limit - usage)
    else
      _ -> nil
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

  defp positive!(_key, value) when is_integer(value) and value > 0, do: :ok

  defp positive!(key, _value),
    do: raise(ArgumentError, "#{key} budget must be a positive integer")
end
