defmodule Blitz.Resources do
  @moduledoc """
  OS resource discovery for one advisory scheduler.

  CPU capacity is expressed in integer `cpu_millicpus`; the parent BEAM
  scheduler count is only a final fallback. Memory observations are tagged
  samples, with `initial_sample` holding the discovery-time observation.
  Explicit ceilings, physical limits and fresh available memory stay separate.
  Visible affinity and cgroup constraints are honored; hidden ancestors and
  future allocations cannot be inferred, and reservations are not isolation.
  """

  @mib 1_048_576
  @unbounded_cgroup_limit Bitwise.bsl(1, 62)

  def detect(ceilings \\ []), do: detect(ceilings, probe())

  @doc false
  def detect(ceilings, probe) do
    validate_ceilings!(ceilings)
    platform = probe.platform
    linux? = platform == {:unix, :linux}
    observed = observe_scope(probe)
    groups = observed.groups
    ids = observed.affinity

    logicals =
      Enum.map(
        [:logical_processors_available, :logical_processors_online, :logical_processors],
        &safe_system_info(probe, &1)
      )

    quota_entries = quota_entries(observed.cpu)
    quotas = for {_dir, value} <- quota_entries, is_integer(value), do: value
    detected = cpu_capacity(logicals, ids, quotas, probe.schedulers.())
    explicit_cpu = if ceilings[:cpu], do: ceilings[:cpu] * 1000
    nominal = minimum([detected, explicit_cpu])
    physical_bytes = observed.physical
    physical = if is_integer(physical_bytes), do: div(physical_bytes, @mib)
    usable = reserve(physical_bytes)

    budget = %{
      cpu_millicpus: nominal,
      detected_cpu_millicpus: detected,
      explicit_cpu_millicpus: explicit_cpu,
      explicit_memory_mib: ceilings[:memory_mib],
      physical_memory_bytes: physical_bytes,
      physical_memory_mib: physical,
      usable_physical_memory_mib: usable,
      groups: groups,
      memory_constraints: observed.constraints,
      linux?: linux?,
      platform: platform,
      affinity: ids,
      quota_entries: quota_entries,
      cpu_sources: %{
        logical: first_positive(logicals),
        affinity: length(ids),
        quotas: quotas,
        parent_fallback?: is_nil(first_positive(logicals)) and ids == []
      },
      probe: probe
    }

    Map.put(budget, :initial_sample, sample_observation(budget, observed, []))
  end

  @doc false
  def validate_ceilings!(ceilings) do
    unless Keyword.keyword?(ceilings), do: raise(ArgumentError, "budget must be a keyword list")
    ceilings = Keyword.validate!(ceilings, [:cpu, :memory_mib])

    Enum.each(ceilings, fn {key, value} ->
      unless is_integer(value) and value > 0,
        do: raise(ArgumentError, "#{key} budget must be a positive integer")
    end)

    :ok
  end

  @doc false
  def probe do
    %{
      read: &File.read/1,
      platform: :os.type(),
      system_info: &:erlang.system_info/1,
      schedulers: &System.schedulers_online/0,
      now: fn -> System.monotonic_time(:millisecond) end,
      command: &bounded_command/3,
      executable: &System.find_executable/1
    }
  end

  defp bounded_command(executable, args, _opts) do
    command = Blitz.Command.new(id: "blitz-resource-probe", command: executable, args: args)

    result =
      Blitz.ProcessExecution.run(command,
        timeout: 1000,
        trusted_probe?: true,
        announce?: false,
        emit_output?: false,
        tail_limit: 256
      )

    text = Enum.join(result.output_tail, "\n")

    if byte_size(text) <= 65_536 and is_nil(result.failure_kind),
      do: {text, result.exit_code},
      else: {"", 1}
  rescue
    _error -> {"", 1}
  end

  defp safe_system_info(probe, key) do
    probe.system_info.(key)
  rescue
    ArgumentError -> :unknown
  end

  @doc false
  def cpu_capacity(logicals, affinity, quotas, parent) do
    logical = first_positive(logicals)
    affinity_count = if affinity != [], do: length(affinity)
    fallback = if is_integer(parent) and parent > 0, do: parent * 1000, else: 1000
    base = if is_nil(logical) and is_nil(affinity_count), do: fallback

    counts = [
      base,
      if(logical, do: logical * 1000),
      if(affinity_count, do: affinity_count * 1000) | quotas
    ]

    counts |> Enum.filter(&(is_integer(&1) and &1 > 0)) |> Enum.min(fn -> fallback end)
  end

  @doc false
  def quota_millicpus(amount, period) do
    with amount when is_integer(amount) and amount > 0 <- integer(amount),
         period when is_integer(period) and period > 0 <- integer(period) do
      max(1, div(amount * 1000, period))
    else
      _ -> nil
    end
  end

  # Retain validity along with capacity. An unreadable constraint is not an
  # unlimited one, and both decisions must use the same kernel observation.
  defp cpu_constraints(groups, probe), do: Enum.flat_map(groups, &cpu_constraint(&1, probe))

  defp cpu_constraint({"cgroup2", _, dir}, probe) do
    value =
      case String.split(read_text(probe, Path.join(dir, "cpu.max"))) do
        [amount, period] -> cpu_limit(amount, period, amount == "max")
        _ -> :unknown
      end

    [{dir, value}]
  end

  defp cpu_constraint({"cgroup", controllers, dir}, probe) do
    if "cpu" in controllers do
      amount = read_text(probe, Path.join(dir, "cpu.cfs_quota_us"))
      period = read_text(probe, Path.join(dir, "cpu.cfs_period_us"))
      [{dir, cpu_limit(amount, period, integer(amount) == -1)}]
    else
      []
    end
  end

  defp cpu_constraint(_group, _probe), do: []

  defp cpu_limit(amount, period, unlimited?) do
    period = integer(period)
    quota = quota_millicpus(amount, period)

    cond do
      is_integer(quota) -> quota
      unlimited? and is_integer(period) and period > 0 -> :unlimited
      true -> :unknown
    end
  end

  defp quota_entries(cpu),
    do: Enum.map(cpu, fn {dir, limit} -> {dir, if(is_integer(limit), do: limit)} end)

  defp missing_cpu_constraint?(budget, cpu) do
    Enum.any?(budget.quota_entries, fn
      {dir, quota} when is_integer(quota) ->
        missing_cpu_constraint?(budget, cpu, dir)

      _ ->
        false
    end)
  end

  defp missing_cpu_constraint?(budget, cpu, dir) do
    case List.keyfind(cpu, dir, 0) do
      {^dir, limit} ->
        limit == :unknown

      nil ->
        # A topology change can remove a previously visible constraint.
        # Preserve the conservative check of its old location.
        group = Enum.find(budget.groups, fn {_kind, _controllers, path} -> path == dir end)
        cpu_constraint(group, budget.probe) in [[], [{dir, :unknown}]]
    end
  end

  # Bound discovery-time planning by observed headroom and known ceilings.
  # An explicit ceiling is not a memory observation. Unknown stays unknown.
  @doc false
  def initial_available_mib(%{initial_sample: %{status: :ok, headroom_mib: headroom}} = budget)
      when is_integer(headroom) and headroom >= 0 do
    minimum([
      headroom,
      Map.get(budget, :explicit_memory_mib),
      Map.get(budget, :usable_physical_memory_mib)
    ])
  end

  def initial_available_mib(%{initial_sample: _sample}), do: nil

  # Scope, physical capacity and headroom share the same observed limits.
  # Discover once for the initial sample, and once per subsequent refresh.
  defp observe_scope(probe, previous \\ nil) do
    linux? = probe.platform == {:unix, :linux}
    groups = if linux?, do: discover_groups(probe), else: []
    affinity = if linux?, do: affinity_ids(read_text(probe, "/proc/self/status")), else: []
    cpu = cpu_constraints(groups, probe)
    constraints = memory_constraints(groups, probe)
    meminfo = if linux?, do: read_text(probe, "/proc/meminfo")

    physical =
      case {probe.platform, previous} do
        {{:unix, :linux}, _} -> physical_bytes(constraints, meminfo)
        {{:unix, :darwin}, %{physical_memory_bytes: bytes}} -> bytes
        {{:unix, :darwin}, _} -> darwin_physical_bytes(probe)
        _ -> nil
      end

    %{
      groups: groups,
      affinity: affinity,
      cpu: cpu,
      constraints: constraints,
      meminfo: meminfo,
      physical: physical
    }
  end

  @doc false
  def sample(budget, opts \\ []),
    do: sample_observation(budget, observe_scope(budget.probe, budget), opts)

  defp sample_observation(budget, observed, opts) do
    quota_entries = quota_entries(observed.cpu)

    scope =
      {budget.platform, observed.groups, Enum.map(observed.constraints, &{&1.path, &1.limit}),
       quota_entries, observed.affinity, observed.physical}

    base = %{
      scope: scope,
      physical_memory_mib: if(is_integer(observed.physical), do: div(observed.physical, @mib)),
      usable_physical_memory_mib: reserve(observed.physical),
      groups: observed.groups
    }

    case resource_scope_status(budget, observed, quota_entries) do
      :ok ->
        sample_headroom(base, budget, observed, opts)

      reason ->
        base
        |> stamp_sample(budget.probe.now.())
        |> Map.merge(%{status: :unknown, reason: reason, required?: true})
    end
  end

  defp stamp_sample(base, at),
    do: Map.merge(base, %{observed_at: at, id: {base.scope, at, make_ref()}})

  defp resource_scope_status(budget, observed, quota_entries) do
    changed_cpu? = quota_entries != budget.quota_entries or observed.affinity != budget.affinity

    missing_cpu? =
      lost_affinity?(budget.affinity, observed.affinity) or
        missing_cpu_constraint?(budget, observed.cpu)

    missing_constraint? =
      Enum.any?(budget.memory_constraints, fn
        %{path: path, limit: {:finite, _}} ->
          Enum.any?(observed.constraints, &(&1.path == path and &1.limit == :absent))

        _ ->
          false
      end)

    cond do
      missing_cpu? ->
        :required_cpu_constraint_missing

      missing_constraint? ->
        :required_constraint_missing

      observed.groups != budget.groups or changed_cpu? ->
        :resource_scope_changed

      true ->
        :ok
    end
  end

  defp lost_affinity?(previous, current), do: previous != [] and current == []

  defp sample_headroom(base, budget, observed, opts) do
    probe = budget.probe
    available = available_bytes(budget, observed)
    at = probe.now.()
    base = stamp_sample(base, at)

    pressure =
      if budget.linux?,
        do: memory_pressure(base.groups, probe, at, Keyword.get(opts, :pressure?, false), budget)

    case available do
      {:ok, bytes} ->
        bytes = minimum([bytes, observed.physical])

        Map.merge(base, %{
          status: :ok,
          headroom_mib: reserve(bytes),
          raw_available_bytes: bytes,
          memory_pressure: pressure,
          required?: false
        })

      {:unknown, reason, required?} ->
        Map.merge(base, %{
          status: :unknown,
          reason: reason,
          required?: required?,
          memory_pressure: pressure
        })
    end
  end

  defp available_bytes(%{linux?: true, probe: probe}, scope) do
    host = meminfo(scope.meminfo, "MemAvailable")

    # memory.max and memory.high constrain the same usage. Evaluate their
    # tightest finite limit against one current/stat reading for the group.
    observed =
      scope.constraints
      |> Enum.chunk_by(&{&1.dir, &1.usage, &1.inactive})
      |> Enum.map(&group_headroom(&1, probe))

    unknown = Enum.find(observed, &match?({:unknown, _}, &1))

    if unknown do
      {:unknown, elem(unknown, 1), true}
    else
      values = for {:ok, bytes} <- observed, do: bytes

      case minimum([host | values]) do
        nil -> {:unknown, :memory_unavailable, false}
        bytes -> {:ok, bytes}
      end
    end
  end

  defp available_bytes(%{platform: {:unix, :darwin}, probe: probe}, _constraints) do
    with executable when is_binary(executable) <- probe.executable.("vm_stat"),
         {text, 0} <- probe.command.(executable, [], stderr_to_stdout: true),
         bytes when is_integer(bytes) <- darwin_available(text) do
      {:ok, bytes}
    else
      nil -> {:unknown, :memory_unavailable, false}
      _ -> {:unknown, :memory_probe_failed, true}
    end
  rescue
    ErlangError -> {:unknown, :memory_probe_failed, true}
  end

  defp available_bytes(_budget, _constraints), do: {:unknown, :unsupported_platform, false}

  defp group_headroom(entries, probe) do
    invalid = Enum.find(entries, &(&1.limit == :invalid or match?({:unknown, _}, &1.limit)))
    finite = Enum.filter(entries, &match?({:finite, _}, &1.limit))

    cond do
      invalid -> constraint_error(invalid)
      finite == [] -> :unlimited
      true -> constraint_headroom(Enum.min_by(finite, &elem(&1.limit, 1)), probe)
    end
  end

  defp constraint_headroom(%{limit: {:finite, limit}} = entry, probe) do
    usage = read_text(probe, Path.join(entry.dir, entry.usage)) |> integer()

    if is_integer(usage) and usage >= 0 do
      stat = read_text(probe, Path.join(entry.dir, "memory.stat"))
      reclaimable = min(usage, stat_value(stat, entry.inactive))
      {:ok, max(0, limit - max(0, usage - reclaimable))}
    else
      {:unknown, {:unreadable_required_usage, entry.path}}
    end
  end

  defp constraint_error(%{limit: {:unknown, reason}, path: path}),
    do: {:unknown, {:unreadable_memory_limit, path, reason}}

  defp constraint_error(%{limit: :invalid, path: path}),
    do: {:unknown, {:invalid_memory_limit, path}}

  defp memory_constraints(groups, probe) do
    Enum.flat_map(groups, fn
      {"cgroup2", _, dir} ->
        Enum.map(["memory.max", "memory.high"], fn name ->
          path = Path.join(dir, name)

          %{
            dir: dir,
            path: path,
            limit: limit(probe.read.(path)),
            hard?: name == "memory.max",
            usage: "memory.current",
            inactive: "inactive_file"
          }
        end)

      {"cgroup", controllers, dir} ->
        if "memory" in controllers do
          path = Path.join(dir, "memory.limit_in_bytes")

          [
            %{
              dir: dir,
              path: path,
              limit: limit(probe.read.(path)),
              hard?: true,
              usage: "memory.usage_in_bytes",
              inactive: "total_inactive_file"
            }
          ]
        else
          []
        end
    end)
  end

  defp physical_bytes(constraints, meminfo) do
    limits = for %{hard?: true, limit: {:finite, value}} <- constraints, do: value
    minimum([meminfo(meminfo, "MemTotal") | limits])
  end

  defp darwin_physical_bytes(probe) do
    with executable when is_binary(executable) <- probe.executable.("sysctl"),
         {text, 0} <- probe.command.(executable, ["-n", "hw.memsize"], stderr_to_stdout: true),
         bytes when is_integer(bytes) and bytes >= 0 <- integer(text) do
      bytes
    else
      _ -> nil
    end
  rescue
    ErlangError -> nil
  end

  defp limit({:ok, text}) do
    case String.trim(text) do
      "max" ->
        :unlimited

      value ->
        case integer(value) do
          -1 -> :unlimited
          number when is_integer(number) and number >= @unbounded_cgroup_limit -> :unlimited
          number when is_integer(number) and number >= 0 -> {:finite, number}
          _ -> :invalid
        end
    end
  end

  defp limit({:error, :enoent}), do: :absent
  defp limit({:error, reason}), do: {:unknown, reason}

  @doc false
  def meminfo(text, key) do
    case Regex.run(~r/^#{Regex.escape(key)}:\s+(\d+)\s+kB\s*$/m, text, capture: :all_but_first) do
      [kb] -> String.to_integer(kb) * 1024
      _ -> nil
    end
  end

  @doc false
  def remaining_bytes(limit_text, usage_text, stat_text, stat_key) do
    with {:finite, maximum} <- limit({:ok, limit_text}),
         usage when is_integer(usage) and usage >= 0 <- integer(usage_text) do
      max(0, maximum - max(0, usage - min(usage, stat_value(stat_text, stat_key))))
    else
      _ -> nil
    end
  end

  @doc false
  def darwin_available(text) do
    with [size] <- Regex.run(~r/page size of (\d+) bytes/, text, capture: :all_but_first),
         [_ | _] = pages <-
           Regex.scan(
             ~r/^Pages (?:free|inactive|speculative):\s+(\d+)\./m,
             text,
             capture: :all_but_first
           ) do
      Enum.sum(Enum.map(pages, fn [value] -> String.to_integer(value) end)) *
        String.to_integer(size)
    else
      _ -> nil
    end
  end

  @doc false
  def affinity_ids(status) do
    case Regex.run(~r/^Cpus_allowed_list:\s*([^\r\n]*)/m, status, capture: :all_but_first) do
      [mask] -> cpu_ids(mask)
      _ -> []
    end
  end

  @doc false
  def cpu_ids(mask) do
    pieces = String.split(String.trim(mask), ",")
    parsed = Enum.map(pieces, &cpu_range/1)

    if pieces == [] or Enum.any?(parsed, &is_nil/1),
      do: [],
      else: parsed |> List.flatten() |> Enum.uniq() |> Enum.sort()
  end

  defp cpu_range(part) do
    case String.split(part, "-", parts: 2) |> Enum.map(&integer/1) do
      [id] when is_integer(id) and id >= 0 ->
        [id]

      [first, last]
      when is_integer(first) and is_integer(last) and first >= 0 and
             last >= first and last - first < 1_000_000 ->
        Enum.to_list(first..last)

      _ ->
        nil
    end
  end

  defp discover_groups(probe),
    do: cgroups(read_text(probe, "/proc/self/cgroup"), read_text(probe, "/proc/self/mountinfo"))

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

  @doc false
  def reserve(nil), do: nil
  def reserve(bytes) when is_integer(bytes) and bytes >= 0, do: div(bytes * 85, 100 * @mib)

  defp minimum(values), do: values |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end)
  defp first_positive(values), do: Enum.find(values, &(is_integer(&1) and &1 > 0))
  defp integer(value) when is_integer(value), do: value

  defp integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp integer(_value), do: nil

  defp read_text(probe, path) do
    case probe.read.(path) do
      {:ok, text} -> String.trim(text)
      _ -> ""
    end
  end

  defp stat_value(text, key), do: Map.get(counters(text), key, 0)

  @doc false
  def counters(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.reduce_while(%{}, &parse_counter/2)
  end

  defp parse_counter(line, acc) do
    with [key, value] <- String.split(line),
         number when is_integer(number) and number >= 0 <- integer(value),
         false <- Map.has_key?(acc, key) do
      {:cont, Map.put(acc, key, number)}
    else
      _ -> {:halt, %{}}
    end
  end

  @doc false
  def psi(text, require_full? \\ true) do
    required = if require_full?, do: ["some", "full"], else: ["some"]

    parsed =
      text
      |> String.split("\n", trim: true)
      |> Enum.reduce_while(%{}, fn line, acc -> parse_psi(String.split(line), required, acc) end)

    if is_map(parsed) and Enum.all?(required, &Map.has_key?(parsed, &1)),
      do: %{some: parsed["some"], full: parsed["full"]},
      else: nil
  end

  defp parse_psi([kind | values], required, acc) do
    if kind in required do
      with [total] <- Enum.filter(values, &String.starts_with?(&1, "total=")),
           number when is_integer(number) and number >= 0 <-
             integer(String.replace_prefix(total, "total=", "")),
           false <- Map.has_key?(acc, kind) do
        {:cont, Map.put(acc, kind, number)}
      else
        _ -> {:halt, nil}
      end
    else
      {:cont, acc}
    end
  end

  defp parse_psi([], _required, acc), do: {:cont, acc}

  defp memory_pressure(groups, probe, at, psi?, budget) do
    v2 = for {"cgroup2", _, dir} <- groups, do: dir
    event_maps = Enum.map(v2, &event_counters(probe, &1))
    events = if Enum.all?(event_maps, &is_map/1), do: Enum.reduce(event_maps, %{}, &Map.merge/2)
    psi_path = memory_psi_path(v2, budget, probe)
    memory_psi = if psi?, do: psi(read_text(probe, psi_path))
    memory_psi = if memory_psi, do: Map.put(memory_psi, :at, at)
    %{scope: {:memory, v2, psi_path}, at: at, events: events, psi: memory_psi}
  end

  defp memory_psi_path(v2, budget, probe) do
    finite = Enum.filter(budget.quota_entries, fn {_dir, value} -> is_integer(value) end)

    cond do
      finite != [] ->
        {dir, _capacity} = Enum.min_by(finite, &elem(&1, 1))
        Path.join(dir, "memory.pressure")

      v2 == [] ->
        "/proc/pressure/memory"

      budget.affinity != [] and
          budget.affinity == cpu_ids(read_text(probe, "/sys/devices/system/cpu/online")) ->
        "/proc/pressure/memory"

      true ->
        Path.join(hd(v2), "memory.pressure")
    end
  end

  defp elastic_memory_observation(budget, groups, at, events, psi) do
    v2 = for {"cgroup2", _, dir} <- groups, do: dir

    %{
      scope: {:memory, v2, memory_psi_path(v2, budget, budget.probe)},
      at: at,
      events: events,
      psi: Map.put(psi, :at, at)
    }
  end

  defp event_counters(probe, dir) do
    path = Path.join(dir, "memory.events")

    case probe.read.(path) do
      {:ok, text} ->
        values = counters(text)

        if Enum.all?(["high", "oom", "oom_kill"], &Map.has_key?(values, &1)),
          do: Map.new(["high", "oom", "oom_kill"], &{{dir, &1}, values[&1]})

      _ ->
        nil
    end
  end

  @doc false
  def elastic_sample(budget) do
    if budget.platform == {:unix, :linux},
      do: linux_elastic_sample(budget),
      else: %{status: :unknown, reason: :unsupported_platform, observed_at: budget.probe.now.()}
  end

  defp linux_elastic_sample(budget) do
    probe = budget.probe
    at = probe.now.()
    groups = discover_groups(probe)
    affinity = affinity_ids(read_text(probe, "/proc/self/status"))
    cpu = cpu_constraints(groups, probe)
    quotas = quota_entries(cpu)
    finite = Enum.filter(quotas, fn {_dir, value} -> is_integer(value) end)

    v1? =
      Enum.any?(groups, fn {kind, controllers, _} -> kind == "cgroup" and "cpu" in controllers end)

    reliable? =
      Enum.all?(groups, fn
        {"cgroup2", _, dir} -> List.keyfind(cpu, dir, 0) != {dir, :unknown}
        _ -> true
      end)

    cond do
      not reliable? ->
        unknown_elastic(at, :cpu_constraint_unavailable)

      groups != budget.groups or affinity != budget.affinity or quotas != budget.quota_entries ->
        unknown_elastic(at, :scope_changed)

      v1? ->
        unknown_elastic(at, :cgroup_v1)

      finite != [] ->
        cgroup_elastic(budget, finite, groups, at)

      true ->
        host_elastic(budget, groups, at)
    end
  end

  defp host_elastic(budget, groups, at) do
    probe = budget.probe
    online = cpu_ids(read_text(probe, "/sys/devices/system/cpu/online"))

    with true <- online != [] and online == budget.affinity,
         {:ok, stat} <- proc_cpu(read_text(probe, "/proc/stat")),
         pressure when is_map(pressure) <- pressure_set(probe, "/proc/pressure", :host),
         events when is_map(events) <- all_events(probe, groups) do
      %{
        status: :ok,
        observed_at: at,
        scope: {:host, online},
        capacity_millicpus: budget.detected_cpu_millicpus,
        kind: :host,
        cpu: stat,
        pressure: pressure,
        events: events,
        throttling: %{},
        memory_pressure: elastic_memory_observation(budget, groups, at, events, pressure.memory)
      }
    else
      _ -> unknown_elastic(at, :host_scope_or_signals_unavailable)
    end
  end

  defp cgroup_elastic(budget, finite, groups, at) do
    probe = budget.probe
    {dir, capacity} = Enum.min_by(finite, &elem(&1, 1))
    cpuset = cpu_ids(read_text(probe, Path.join(dir, "cpuset.cpus.effective")))
    v2_dirs = for {"cgroup2", _, path} <- groups, do: path
    throttle = Enum.map(v2_dirs, &cpu_stat(probe, &1))

    with true <- cpuset != [] and cpuset == budget.affinity,
         true <- capacity == budget.detected_cpu_millicpus,
         true <- Enum.all?(throttle, &is_map/1),
         stat when is_map(stat) <- cpu_stat(probe, dir),
         pressure when is_map(pressure) <- pressure_set(probe, dir, :cgroup),
         events when is_map(events) <- all_events(probe, groups) do
      counters = Enum.reduce(throttle, %{}, &Map.merge/2)

      %{
        status: :ok,
        observed_at: at,
        scope: {:cgroup_v2, dir, cpuset, finite},
        capacity_millicpus: capacity,
        kind: :cgroup,
        cpu: %{usage_usec: stat[{dir, "usage_usec"}]},
        pressure: pressure,
        events: events,
        throttling: Map.reject(counters, fn {{_path, key}, _value} -> key == "usage_usec" end),
        memory_pressure: elastic_memory_observation(budget, groups, at, events, pressure.memory)
      }
    else
      _ -> unknown_elastic(at, :cgroup_scope_or_signals_unavailable)
    end
  end

  defp cpu_stat(probe, dir) do
    values = counters(read_text(probe, Path.join(dir, "cpu.stat")))
    keys = ["usage_usec", "nr_throttled", "throttled_usec"]
    if Enum.all?(keys, &Map.has_key?(values, &1)), do: Map.new(keys, &{{dir, &1}, values[&1]})
  end

  defp all_events(probe, groups) do
    maps = for {"cgroup2", _, dir} <- groups, do: event_counters(probe, dir)
    if Enum.all?(maps, &is_map/1), do: Enum.reduce(maps, %{}, &Map.merge/2)
  end

  defp pressure_set(probe, directory, kind) do
    values =
      Map.new([:cpu, :memory, :io], fn key ->
        filename = if kind == :host, do: to_string(key), else: "#{key}.pressure"
        {key, psi(read_text(probe, Path.join(directory, filename)), key != :cpu)}
      end)

    if Enum.all?(values, fn {_key, value} -> is_map(value) end), do: values
  end

  @doc false
  def proc_cpu(text) do
    case Regex.run(~r/^cpu\s+([^\n]+)/m, text, capture: :all_but_first) do
      [line] ->
        # Linux user/nice already include guest fields, so sum only the first
        # eight counters. idle+iowait counts as nonbusy, a conservative I/O hint.
        values = line |> String.split() |> Enum.map(&integer/1) |> Enum.take(8)

        if length(values) >= 4 and Enum.all?(values, &(is_integer(&1) and &1 >= 0)) do
          total = Enum.sum(values)
          idle = Enum.at(values, 3) + Enum.at(values, 4, 0)
          {:ok, %{total: total, busy: total - idle}}
        else
          {:error, :invalid_cpu_stat}
        end

      _ ->
        {:error, :invalid_cpu_stat}
    end
  end

  defp unknown_elastic(at, reason), do: %{status: :unknown, reason: reason, observed_at: at}
end
