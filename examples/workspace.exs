# Run in a workspace with a child project at apps/core and a pinned toolchain.
workspace = [
  projects: ["apps/core"],
  dependencies: %{"apps/core" => []},
  tasks: [format: [args: ["format", "--check-formatted"], read_only?: true]]
]

# No automatic configuration evaluation or dependency fetching during planning.
[%{commands: [_]}] = Blitz.MixWorkspace.plan(workspace, :format)
:ok = Blitz.MixWorkspace.run!(workspace, :format, [])
