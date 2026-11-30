defmodule Blitz.ResourcesTest do
  use ExUnit.Case, async: true

  alias Blitz.{Command, Resources}

  test "normalizes sparse CPU affinity rather than assuming consecutive processor ids" do
    assert Resources.affinity_ids("Name:\tbeam\nCpus_allowed_list:\t2-4,8,11-12\n") ==
             [2, 3, 4, 8, 11, 12]

    assert Resources.affinity_ids("") == []
  end

  test "discovers the effective cgroup and each visible ancestor" do
    membership = "0::/user.slice/job.scope\n"
    mount = "33 22 0:28 / /sys/fs/cgroup rw - cgroup2 cgroup rw\n"

    assert Resources.cgroups(membership, mount) == [
             {"cgroup2", [], "/sys/fs/cgroup/user.slice/job.scope"},
             {"cgroup2", [], "/sys/fs/cgroup/user.slice"},
             {"cgroup2", [], "/sys/fs/cgroup"}
           ]
  end

  test "handles a subtree mount and cgroup v1 controllers" do
    membership = "4:cpu,cpuacct:/jobs/ci/child\n5:memory:/jobs/ci/child\n"

    mount =
      "33 22 0:28 /jobs/ci /cg/cpu rw - cgroup cgroup rw,cpu,cpuacct\n" <>
        "34 22 0:29 /jobs/ci /cg/mem rw - cgroup cgroup rw,memory\n"

    assert Resources.cgroups(membership, mount) == [
             {"cgroup", ["cpu", "cpuacct"], "/cg/cpu/child"},
             {"cgroup", ["cpu", "cpuacct"], "/cg/cpu"},
             {"cgroup", ["memory"], "/cg/mem/child"},
             {"cgroup", ["memory"], "/cg/mem"}
           ]
  end

  test "ignores unrelated sibling subtree mounts and honors namespace-relative root" do
    membership = "0::/jobs/ci/child\n"

    mount =
      "33 22 0:28 /jobs/ci2 /cg/sibling rw - cgroup2 cgroup rw\n" <>
        "34 22 0:28 /other /cg/unrelated rw - cgroup2 cgroup rw\n"

    assert Resources.cgroups(membership, mount) == []

    ns_membership = "0::/\n"

    ns_mount =
      "35 22 0:28 /jobs/isolated.scope /sys/fs/cgroup rw - cgroup2 cgroup rw\n" <>
        "36 22 0:28 /other/sibling /cg/unrelated rw - cgroup2 cgroup rw\n"

    assert Resources.cgroups(ns_membership, ns_mount) == [
             {"cgroup2", [], "/sys/fs/cgroup"}
           ]
  end

  test "deducts reclaimable inactive_file and ignores v2 max and v1 unlimited sentinels" do
    v2_stat = "anon 100\nfile 600\ninactive_file 400\n"
    assert Resources.remaining_bytes("1000", "700", v2_stat, "inactive_file") == 700
    assert Resources.remaining_bytes("max", "700", v2_stat, "inactive_file") == nil
    assert Resources.remaining_bytes("1000", "700", "", "inactive_file") == 300
    assert Resources.remaining_bytes("500", "700", "", "inactive_file") == 0
    assert Resources.remaining_bytes("1000", "200", v2_stat, "inactive_file") == 1000

    v1_stat = "cache 500\ntotal_inactive_file 350\n"
    assert Resources.remaining_bytes("1000", "800", v1_stat, "total_inactive_file") == 550

    assert Resources.remaining_bytes(
             "9223372036854771712",
             "800",
             v1_stat,
             "total_inactive_file"
           ) == nil
  end

  test "uses available Darwin pages, not total installed RAM" do
    text =
      "Mach Virtual Memory Statistics: (page size of 16384 bytes)\n" <>
        "Pages free: 100.\nPages inactive: 200.\nPages speculative: 50.\nPages wired down: 900.\n"

    assert Resources.darwin_available(text) == 350 * 16_384
    assert Resources.darwin_available("unavailable") == nil
  end

  test "explicit budget options only lower the detected capacity" do
    budget = Resources.detect([cpu: 1, memory_mib: 256], resource_probe(%{}))
    assert budget.cpu_millicpus == 1000
    assert budget.explicit_memory_mib == 256
    assert Resources.initial_available_mib(budget) == 256
    refute Map.has_key?(budget, :cpu)
    refute Map.has_key?(budget, :memory_mib)
    refute Map.has_key?(budget, :telemetry_status)
    refute Map.has_key?(budget, :scope)
    refute function_exported?(Resources, :headroom, 1)
    refute Map.has_key?(budget, :taskset)
    refute Map.has_key?(budget, :ids)
    assert_raise ArgumentError, fn -> Resources.detect(cpu: 0) end
    assert_raise ArgumentError, fn -> Resources.detect(workers: 5) end
  end

  test "command estimates describe work, and invalid resource keys fail closed" do
    assert Command.new(id: "mix", command: "mix").resources.cpu == 2
    assert Command.new(id: "small", command: "sh").resources.cpu == 1

    assert Command.new(id: "heavy", command: "mix", resources: [cpu: 4, memory_mib: 2048]).resources ==
             %{cpu: 4, memory_mib: 2048, priority: 0}

    assert_raise ArgumentError, fn ->
      Command.new(id: "bad", command: "mix", resources: [cpu: 0])
    end

    assert_raise ArgumentError, fn ->
      Command.new(id: "bad", command: "mix", resources: [cpus: 2])
    end
  end

  test "fractional quota arithmetic preserves every positive millicpu" do
    for {quota, expected} <- [
          {25_000, 250},
          {150_000, 1500},
          {190_000, 1900},
          {390_000, 3900},
          {1, 1}
        ] do
      assert Resources.quota_millicpus(to_string(quota), "100000") == expected
    end

    for quota <- ["max", "-1", "0", "nonsense"] do
      assert Resources.quota_millicpus(quota, "100000") == nil
    end

    assert Resources.quota_millicpus("100000", "0") == nil
  end

  test "OS capacity is independent of parent schedulers with ordered logical fallbacks" do
    assert Resources.cpu_capacity([:unknown, 8, 32], [], [], 1) == 8000
    assert Resources.cpu_capacity([:unknown, :unknown, 64], [], [], 1) == 64_000
    assert Resources.cpu_capacity([:unknown, :unknown, :unknown], [2, 8, 12], [], 1) == 3000
    assert Resources.cpu_capacity([:unknown], [], [], 2) == 2000
    assert Resources.cpu_capacity([:unknown], [], [32_000], 1) == 1000
    assert Resources.cpu_capacity([:unknown], [], [250], 1) == 250
    assert Resources.cpu_capacity([128], Enum.to_list(0..127), [3900, 1900], 1) == 1900

    for capacity <- [250, 1000, 1500, 1900, 2000, 3000, 3900, 8000, 32_000, 64_000, 128_000] do
      assert Resources.cpu_capacity([256], [], [capacity], 1) == capacity
    end
  end

  test "malformed CPU lists never introduce negative or descending ranges" do
    for mask <- ["-1", "3-1", "2-x", "1,,x", "invalid", "0-999999999"] do
      assert Resources.cpu_ids(mask) == []
    end

    assert Resources.cpu_ids("0,2-3,2") == [0, 2, 3]
  end

  test "physical, explicit, usable and current memory are distinct observations" do
    probe =
      resource_probe(%{
        "/cg/job/memory.max" => "2097152000",
        "/cg/job/memory.high" => "1048576000",
        "/cg/job/memory.current" => "524288000",
        "/cg/job/memory.stat" => "inactive_file 104857600"
      })

    budget = Resources.detect([cpu: 1, memory_mib: 1000], probe)
    assert budget.cpu_millicpus == 1000
    assert budget.detected_cpu_millicpus == 1900
    assert budget.explicit_cpu_millicpus == 1000
    assert budget.physical_memory_mib == 2000
    assert budget.usable_physical_memory_mib == 1700
    assert budget.explicit_memory_mib == 1000
    assert Resources.initial_available_mib(budget) == 510
    assert budget.initial_sample.headroom_mib == 510
  end

  test "capacity and headroom use one observation even when kernel values change between reads" do
    mib = 1_048_576

    probe =
      resource_probe(%{
        "/cg/job/memory.high" => Integer.to_string(1000 * mib),
        "/cg/job/memory.stat" => "inactive_file #{100 * mib}"
      })

    reads = :atomics.new(2, [])
    read = probe.read

    probe = %{
      probe
      | read: fn
          "/cg/job/memory.max" ->
            value = if :atomics.add_get(reads, 1, 1) == 1, do: 2000, else: 4096
            {:ok, Integer.to_string(value * mib)}

          "/cg/job/memory.current" ->
            value = if :atomics.add_get(reads, 2, 1) == 1, do: 500, else: 0
            {:ok, Integer.to_string(value * mib)}

          path ->
            read.(path)
        end
    }

    budget = Resources.detect([], probe)
    assert budget.physical_memory_mib == 2000
    assert %{status: :ok, physical_memory_mib: 2000, headroom_mib: 510} = budget.initial_sample
    assert %{status: :ok, physical_memory_mib: 4096, headroom_mib: 850} = Resources.sample(budget)
  end

  test "loss of a known constraint differs from a valid new scope" do
    budget = Resources.detect([], resource_probe(%{}))

    unreadable = resource_probe(%{"/cg/job/cpu.max" => {:error, :eacces}})

    assert %{status: :unknown, required?: true, reason: :required_cpu_constraint_missing} =
             Resources.sample(%{budget | probe: unreadable})

    unlimited = resource_probe(%{"/cg/job/cpu.max" => "max 100000"})

    assert %{status: :unknown, required?: true, reason: :resource_scope_changed} =
             Resources.sample(%{budget | probe: unlimited})

    missing = resource_probe(%{"/cg/job/memory.max" => {:error, :enoent}})

    assert %{status: :unknown, required?: true, reason: :required_constraint_missing} =
             Resources.sample(%{budget | probe: missing})
  end

  test "known zero and required usage failures cannot turn into unsupported fallback" do
    zero = Resources.detect([], resource_probe(%{"/cg/job/memory.max" => "0"}))
    assert zero.physical_memory_mib == 0
    assert zero.initial_sample.status == :ok
    assert zero.initial_sample.headroom_mib == 0
    assert Resources.initial_available_mib(zero) == 0

    unknown =
      Resources.detect(
        [memory_mib: 1024],
        resource_probe(%{"/cg/job/memory.current" => {:error, :eacces}})
      )

    assert unknown.physical_memory_mib == 4096
    assert unknown.initial_sample.status == :unknown
    assert unknown.initial_sample.required?
    assert unknown.explicit_memory_mib == 1024
    assert Resources.initial_available_mib(unknown) == nil
  end

  test "task profiles and normalization retain only intentional resource overrides" do
    for {task, cpu, memory} <- [
          {"deps.get", 1, 256},
          {"format", 1, 256},
          {"credo", 1, 512},
          {"docs", 1, 512},
          {"compile", 2, 768},
          {"test", 2, 768},
          {"dialyzer", 2, 1536},
          {"custom", 2, 768}
        ] do
      command = Command.new(id: task, command: "/usr/bin/mix", args: [task])
      assert command.resources == %{cpu: cpu, memory_mib: memory, priority: 0}
      assert Command.new(command) == command
    end

    original = Command.new(id: "mapped", command: "mix", args: ["test"], resources: [cpu: 3])
    mapped = Command.new(%{original | args: ["dialyzer"]})
    assert mapped.resources == %{cpu: 3, memory_mib: 1536, priority: 0}
    mapped = Command.new(%{mapped | command: "sh", args: ["-c", "mix test"]})
    assert mapped.resources == %{cpu: 3, memory_mib: 128, priority: 0}
    mapped = Command.new(%{mapped | resources: %{cpu: 3, memory_mib: 999, priority: 2}})

    assert Command.new(%{mapped | command: "mix", args: ["deps.get"]}).resources ==
             %{cpu: 3, memory_mib: 999, priority: 2}

    assert Command.demand!("mix", ["--unknown", "format"], %{}).memory_mib == 768
    assert Command.demand!("wrapper", ["mix", "dialyzer"], %{}).memory_mib == 128
  end

  test "effective environment uses last-wins including nil-unset" do
    command =
      Command.new(
        id: "env",
        command: "sh",
        env: [{"B", "first"}, {"A", "old"}, {"B", nil}, {"A", "new"}]
      )

    assert command.env == [{"A", "new"}, {"B", nil}]
    assert Command.new(command) == command
  end

  test "cgroup elastic sample requires matching scope signals and ignores CPU full" do
    extras = elastic_files()
    budget = Resources.detect([], resource_probe(extras))
    sample = Resources.elastic_sample(budget)
    assert sample.status == :ok
    assert sample.capacity_millicpus == 1900
    assert {:cgroup_v2, "/cg/job", _, _} = sample.scope
    assert sample.pressure.cpu == %{some: 0, full: nil}
    assert sample.cpu == %{usage_usec: 100}

    budget =
      Resources.detect(
        [],
        resource_probe(Map.put(extras, "/cg/job/io.pressure", "some total=0\n"))
      )

    assert Resources.elastic_sample(budget).status == :unknown
    extras = Map.put(extras, "/proc/self/status", "Cpus_allowed_list: 0-3\n")
    budget = Resources.detect([], resource_probe(extras))
    assert Resources.elastic_sample(budget).status == :unknown
  end

  test "binding ancestor uses its usage and pressure scope rather than a leaf counter" do
    extras =
      elastic_files()
      |> Map.put("/cg/job/cpu.max", "390000 100000")
      |> Map.put("/cg/cpu.max", "190000 100000")

    budget = Resources.detect([], resource_probe(extras))
    assert %{status: :ok, scope: {:cgroup_v2, "/cg", _, _}} = Resources.elastic_sample(budget)
  end

  test "aggregate host busy is unavailable as elastic proof under restricted affinity" do
    extras =
      elastic_files()
      |> Map.merge(%{
        "/cg/job/cpu.max" => "max 100000",
        "/cg/cpu.max" => "max 100000",
        "/sys/devices/system/cpu/online" => "0-7",
        "/proc/stat" => "cpu 10 0 10 80 0 0 0 0 0 0\n",
        "/proc/pressure/cpu" => "some total=0\n",
        "/proc/pressure/memory" => "some total=0\nfull total=0\n",
        "/proc/pressure/io" => "some total=0\nfull total=0\n"
      })

    budget = Resources.detect([], resource_probe(extras))
    assert %{status: :ok, kind: :host} = Resources.elastic_sample(budget)
    restricted = Map.put(extras, "/proc/self/status", "Cpus_allowed_list: 0-3\n")
    budget = Resources.detect([], resource_probe(restricted))
    assert Resources.elastic_sample(budget).status == :unknown
  end

  defp elastic_files do
    for directory <- ["/cg", "/cg/job"],
        {file, value} <- [
          {"cpu.stat", "usage_usec 100\nnr_throttled 0\nthrottled_usec 0\n"},
          {"cpuset.cpus.effective", "0-7"},
          {"cpu.pressure", "some total=0\n"},
          {"memory.pressure", "some total=0\nfull total=0\n"},
          {"io.pressure", "some total=0\nfull total=0\n"},
          {"memory.events", "high 0\noom 0\noom_kill 0\n"}
        ],
        into: %{},
        do: {Path.join(directory, file), value}
  end

  defp resource_probe(overrides) do
    files =
      Map.merge(
        %{
          "/proc/self/cgroup" => "0::/job",
          "/proc/self/mountinfo" => "33 22 0:28 / /cg rw - cgroup2 cgroup rw",
          "/proc/self/status" => "Cpus_allowed_list:\t0-7\n",
          "/proc/meminfo" => "MemTotal: 8388608 kB\nMemAvailable: 7340032 kB\n",
          "/cg/job/cpu.max" => "190000 100000",
          "/cg/cpu.max" => "390000 100000",
          "/cg/job/memory.max" => "4294967296",
          "/cg/memory.max" => "max",
          "/cg/job/memory.high" => "max",
          "/cg/memory.high" => "max",
          "/cg/job/memory.current" => "0",
          "/cg/job/memory.stat" => "inactive_file 0"
        },
        overrides
      )

    %{
      platform: {:unix, :linux},
      system_info: fn _key -> 8 end,
      schedulers: fn -> 1 end,
      now: fn -> 1 end,
      executable: fn _name -> nil end,
      command: fn _executable, _args, _opts -> raise "unexpected subprocess" end,
      read: fn path ->
        case Map.fetch(files, path) do
          {:ok, {:error, _} = error} -> error
          {:ok, value} -> {:ok, value}
          :error -> {:error, :enoent}
        end
      end
    }
  end
end
