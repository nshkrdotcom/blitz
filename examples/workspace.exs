# Run from a workspace with a child Mix project at apps/core.
workspace = [
  projects: ["apps/core"],
  tasks: [
    deps_get: [args: ["deps.get"], preflight?: false],
    format: [args: ["format", "--check-formatted"]]
  ]
]

# Ordinary planning automatically adds acquisition when necessary.
Blitz.MixWorkspace.plan(workspace, :format)
Blitz.MixWorkspace.run!(workspace, :format, [])
