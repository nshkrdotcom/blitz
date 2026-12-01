commands =
  for name <- ["first", "second"] do
    Blitz.command(id: name, command: "printf", args: ["%s\n", name])
  end

[[first, second]] = Blitz.run!([%{commands: commands}], budget: [cpu: 1])
["first"] = first.output_tail
["second"] = second.output_tail
