defmodule Blitz.PackageCheck do
  def run(path) do
    {:ok, outer} = :erl_tar.extract(String.to_charlist(path), [:memory])
    outer = Map.new(outer, fn {name, bytes} -> {List.to_string(name), bytes} end)

    require!(
      Enum.all?(~w(VERSION CHECKSUM metadata.config contents.tar.gz), &Map.has_key?(outer, &1)),
      "missing Hex archive envelope"
    )

    {:ok, tokens, _line} = :erl_scan.string(String.to_charlist(outer["metadata.config"]))
    metadata = tokens |> terms([], []) |> Map.new()
    require!(metadata["name"] == "blitz", "unexpected package name")
    require!(metadata["version"] == "0.6.0", "unexpected package version")
    require!("MIT" in metadata["licenses"], "missing MIT license metadata")

    require!(
      metadata["requirements"] in [[], %{}],
      "package must have explicit empty runtime requirements"
    )

    {:ok, files} = :erl_tar.extract({:binary, outer["contents.tar.gz"]}, [:memory, :compressed])
    names = Enum.map(files, fn {name, _bytes} -> List.to_string(name) end)

    Enum.each(names, fn name ->
      parts = Path.split(name)
      require!(Path.type(name) == :relative and ".." not in parts, "unsafe archive path #{name}")

      require!(
        not Enum.any?(parts, &(&1 in ~w(.git .blitz deps _build doc test bench priv))),
        "generated/private content in package: #{name}"
      )

      require!(
        not String.ends_with?(name, [".pem", ".key", ".plt", ".env"]),
        "unexpected private artifact #{name}"
      )
    end)

    required =
      ~w(mix.exs README.md LICENSE CHANGELOG.md AGENTS.md assets/blitz.svg) ++
        Enum.filter(Path.wildcard("lib/**/*"), &File.regular?/1) ++ Path.wildcard("guides/*.md")

    Enum.each(required, &require!(&1 in names, "missing package file #{&1}"))
    IO.puts("Package verified: blitz 0.6.0, MIT, #{length(names)} files, no runtime requirements")
  end

  defp terms([], [], acc), do: Enum.reverse(acc)

  defp terms([{:dot, _line} = dot | rest], current, acc) do
    {:ok, value} = :erl_parse.parse_term(Enum.reverse([dot | current]))
    terms(rest, [], [value | acc])
  end

  defp terms([token | rest], current, acc), do: terms(rest, [token | current], acc)
  defp require!(true, _message), do: :ok
  defp require!(false, message), do: raise(message)
end

case System.argv() do
  [path] -> Blitz.PackageCheck.run(path)
  _ -> raise "usage: elixir scripts/check_package.exs blitz-0.6.0.tar"
end
