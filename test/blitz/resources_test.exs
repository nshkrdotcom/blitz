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
      "35 22 0:28 /docker/abc123 /sys/fs/cgroup rw - cgroup2 cgroup rw\n" <>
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
    budget = Resources.detect(cpu: 1, memory_mib: 256)
    assert budget.cpu <= 1 and budget.cpu > 0
    assert is_nil(budget.memory_mib) or budget.memory_mib <= 256
    assert budget.memory_ceiling <= 256
    refute Map.has_key?(budget, :taskset)
    refute Map.has_key?(budget, :ids)
    assert_raise ArgumentError, fn -> Resources.detect(cpu: 0) end
    assert_raise ArgumentError, fn -> Resources.detect(workers: 5) end
  end

  test "command estimates describe work, and invalid resource keys fail closed" do
    assert Command.demand!("mix", %{}) == %{cpu: 2, memory_mib: 768, priority: 0}
    assert Command.demand!("mix", cpu: 0.5).cpu == 0.5
    assert Command.demand!("mix", ["test"], %{}).cpu == 2
    assert Command.demand!("mix", ["format"], %{}).memory_mib == 256
    assert Command.demand!("sh", [], %{}).cpu == 1

    assert Command.new(id: "heavy", command: "mix", resources: [cpu: 4, memory_mib: 2048]).resources ==
             %{cpu: 4, memory_mib: 2048, priority: 0}

    assert_raise ArgumentError, fn ->
      Command.new(id: "bad", command: "mix", resources: [cpu: 0])
    end

    assert_raise ArgumentError, fn ->
      Command.new(id: "bad", command: "mix", resources: [cpus: 2])
    end
  end

  test "resolved public resources retain explicit overrides when argv is mapped" do
    command = Command.new(id: "mapped", command: "mix", args: ["test"])
    assert command.resources == %{cpu: 2, memory_mib: 768, priority: 0}

    format = Command.new(%{command | args: ["format"]})
    assert format.resources == %{cpu: 1, memory_mib: 256, priority: 0}
    assert Command.new(format).resources == format.resources

    # An explicit CPU value equal to the old default is still an override.
    pinned = Command.new(id: "pinned", command: "mix", args: ["test"], resources: [cpu: 2])

    assert Command.new(%{pinned | args: ["format"]}).resources ==
             %{cpu: 2, memory_mib: 256, priority: 0}

    mapped = %{
      command
      | command: "sh",
        args: [],
        resources: Map.put(command.resources, :priority, 7)
    }

    assert Command.new(mapped).resources == %{cpu: 1, memory_mib: 128, priority: 7}
  end

  test "initially unavailable optional telemetry permits serial work but required telemetry does not" do
    mib = 1_048_576
    assert Resources.combine_headroom(nil, []) == nil
    assert Resources.combine_headroom(nil, [nil, nil]) == nil
    assert Resources.combine_headroom(nil, [nil, :unknown]) == :unknown
    assert Resources.combine_headroom(nil, [100 * mib]) == :unknown
    assert Resources.combine_headroom(200 * mib, [100 * mib, nil]) == 85
    assert Resources.combine_headroom(200 * mib, [:unknown]) == :unknown

    budget = %{memory_ceiling: 256, telemetry_required?: false}
    assert Resources.admission_headroom(budget, 0, 0, false, nil) == :single
    assert Resources.admission_headroom(budget, 128, 1, false, nil) == 0
    assert Resources.admission_headroom(budget, 0, 0, true, nil) == 0
    assert Resources.admission_headroom(budget, 0, 0, false, :unknown) == 0
  end

  test "fractional quotas and strict outstanding reservations" do
    assert Resources.quota(["150000", "100000"]) == [1.5]
    assert Resources.quota(["25000", "100000"]) == [0.25]
    assert Resources.quota(["max", "100000"]) == []
    budget = %{memory_ceiling: 800, telemetry_required?: true}
    assert Resources.admission_headroom(budget, 300, 1, true, 600) == 300
    assert Resources.admission_headroom(budget, 300, 1, true, 100) == 0
    assert Resources.admission_headroom(budget, 0, 0, false, nil) == 0

    assert Resources.admission_headroom(%{budget | telemetry_required?: false}, 0, 0, false, nil) ==
             :single
  end
end
