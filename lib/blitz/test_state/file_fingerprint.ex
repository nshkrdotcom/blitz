defmodule Blitz.TestState.FileFingerprint do
  @moduledoc false

  alias Blitz.TestState.{Git, Hash}

  @excluded_segments [".git", ".blitz", "_build", "deps", "doc"]
  @categories [:files, :source, :test, :docs, :format, :credo, :config, :other, :extra]
  @chunk_size 64 * 1024

  @spec canonical_root(String.t()) :: {:ok, String.t()} | {:unknown, term()}
  def canonical_root(path) do
    with {:ok, canonical} <- canonical_path(path),
         {:ok, %{type: :directory}} <- File.stat(canonical) do
      {:ok, canonical}
    else
      {:error, reason} -> {:unknown, {:root_stat, reason}}
      {:ok, _stat} -> {:unknown, :root_not_directory}
      {:unknown, _reason} = unknown -> unknown
    end
  end

  @spec canonical_path(String.t()) :: {:ok, String.t()} | {:unknown, term()}
  def canonical_path(path), do: resolve_components(Path.split(Path.expand(path)), "", 0)

  @spec project(String.t(), String.t(), keyword()) :: map()
  def project(root, project_path, opts \\ []) do
    expanded = Path.expand(project_path, root)

    case canonical_root(expanded) do
      {:ok, canonical} -> snapshot(canonical, project_path, opts, 1)
      {:unknown, reason} -> unknown_snapshot(expanded, project_path, reason)
    end
  end

  @doc false
  def configured_opts(root, paths) do
    [
      mixfile: paths["mix"] || "mix.exs",
      lockfile: paths["lock"],
      config_paths: [".formatter.exs", ".credo.exs" | paths["config"]],
      source_paths: paths["source"],
      test_paths: paths["test"],
      docs_paths: paths["docs"],
      format_patterns: Map.get(paths, "format_patterns", []),
      credo_patterns: Map.get(paths, "credo_patterns", []),
      explicit_paths:
        Enum.reject(paths["source"] ++ paths["test"] ++ paths["docs"], &within?(&1, root)) ++
          Map.get(paths, "docs_inputs", []),
      excluded_paths: paths["outputs"]
    ]
  end

  @spec path_tree(String.t(), keyword()) :: String.t() | nil
  def path_tree(path, opts \\ []) do
    case path_observation(path, opts) do
      {:ok, observation} -> observation.hash
      _unknown -> nil
    end
  end

  @doc false
  def path_observation(path, opts) do
    with {:ok, root} <- canonical_root(path),
         {:ok, entries, counters, [], file_opts} <- read_snapshot(root, opts, 1),
         true <- matches_contents?(entries, root, Keyword.get(opts, :expected_contents, [])) do
      {:ok,
       %{
         root: root,
         entries: entries,
         counters: counters,
         opts: file_opts,
         hash: category_hash(entries, "files")
       }}
    else
      _unknown -> :unknown
    end
  end

  @doc false
  def project_from_observation(observation, project_path) do
    %{root: root, entries: entries, counters: counters, opts: opts, hash: hash} = observation
    build_snapshot(root, project_path, entries, counters, [], opts, hash)
  end

  # Only share raw observations within one dependency observation. Arbitrary
  # Mix code and snapshot retries invalidate both names and content reads.
  @doc false
  def reset_observation(opts) do
    Git.reset_observation(opts)

    if table = opts[:observation_cache] do
      :ets.match_delete(table, {{:file_content, :_}, :_})
    end

    :ok
  end

  @spec project_files(String.t(), String.t(), keyword()) ::
          {:ok, [String.t()]} | {:unknown, term()}
  def project_files(root, project_path, opts \\ []) do
    with {:ok, root} <- canonical_root(Path.expand(project_path, root)),
         {:ok, paths, _counters} <- discover(root, opts) do
      {:ok, paths}
    end
  end

  @spec refine(
          %{
            required(:root) => String.t(),
            required(:project_path) => String.t(),
            optional(atom()) => term()
          },
          keyword()
        ) :: map()
  def refine(%{root: root, project_path: project_path} = seed, opts) do
    snapshot(root, project_path, Keyword.put(opts, :seed, seed), 0)
  end

  @spec inputs(String.t(), [String.t()], keyword()) :: map()
  def inputs(root, paths, opts \\ []) do
    opts = opts |> Keyword.put(:invalidators, paths) |> Keyword.put(:require_mix?, false)
    counters = %{file_opens: 0, file_bytes: 0, tree_visits: 0}
    {entries, counters, reasons} = read_explicit(root, paths, %{}, counters, [], opts)

    %{
      entries: entries,
      hash: category_hash(entries, "explicit"),
      counters: counters,
      reasons: reasons
    }
  end

  # An explicit inspection-input declaration describes configuration reads,
  # not the validation inventory. Include the inspector's resolved config paths
  # and newly selected formatter child configs even when Git ignores them.
  @doc false
  def configuration_inputs(root, declared, opts) do
    patterns =
      opts
      |> Keyword.get(:format_patterns, [])
      |> Enum.filter(&(Path.basename(&1) == ".formatter.exs"))

    pattern_opts = Keyword.merge(opts, format_patterns: patterns, credo_patterns: [])

    with {:ok, counts} <- validate_declared_patterns(root, pattern_opts),
         {:ok, expanded} <- expand_declared_patterns(root, pattern_opts) do
      paths =
        (configuration_paths(opts) ++ expanded[:format_paths] ++ declared)
        |> Enum.map(&Path.expand(&1, root))
        |> Enum.uniq()

      observation = inputs(root, paths, Keyword.delete(opts, :seed))
      counters = Map.merge(observation.counters, counts, fn _key, left, right -> left + right end)
      %{observation | counters: counters}
    else
      {:unknown, reason} ->
        %{entries: %{}, hash: nil, reasons: [reason], counters: %{}}
    end
  end

  defp configuration_paths(opts) do
    [
      "mix.exs",
      "mix.lock",
      "config",
      ".formatter.exs",
      ".credo.exs",
      Keyword.get(opts, :mixfile, "mix.exs"),
      Keyword.get(opts, :lockfile, "mix.lock")
    ] ++ Keyword.get(opts, :config_paths, [])
  end

  @doc false
  def matches_contents?(entries, root, expected) do
    Enum.all?(expected, fn {path, digest} ->
      entry = entries[relative_key(root, Path.expand(path, root))]
      status = if is_nil(digest), do: :missing, else: :present
      match?(%{status: ^status, content_digest: ^digest}, entry)
    end)
  end

  defp snapshot(root, project_path, opts, retries) do
    case read_snapshot(root, opts, retries) do
      {:ok, entries, counters, reasons, opts} ->
        build_snapshot(root, project_path, entries, counters, reasons, opts)

      {:unknown, reason} ->
        unknown_snapshot(root, project_path, reason)
    end
  end

  defp read_snapshot(root, opts, retries) do
    increment(opts, :project_observations, 1)

    with {:ok, pattern_counters} <- validate_declared_patterns(root, opts),
         {:ok, opts} <- expand_declared_patterns(root, opts),
         {:ok, files, counters} <- discover(root, opts) do
      counters = Map.merge(counters, pattern_counters, fn _key, left, right -> left + right end)
      lockfile = Keyword.get(opts, :lockfile, "mix.lock")

      config_paths =
        Keyword.get(opts, :config_paths, ["config/config.exs", ".formatter.exs", ".credo.exs"])

      invalidators = Keyword.get(opts, :invalidators, [])

      explicit =
        ["mix.exs", Keyword.get(opts, :mixfile, "mix.exs"), lockfile] ++
          config_paths ++ invalidators ++ Keyword.get(opts, :explicit_paths, [])

      # All category views below use this one table; no category reads files.
      {entries, counters, reasons} = read_paths(root, files, %{}, counters, [], opts)

      {entries, counters, reasons} =
        read_explicit(root, explicit, entries, counters, reasons, opts)

      changed? = Enum.any?(reasons, &match?({:changed_during_snapshot, _}, &1))

      if changed? and retries > 0 do
        reset_observation(opts)
        read_snapshot(root, Keyword.delete(opts, :seed), retries - 1)
      else
        {:ok, entries, counters, reasons, Keyword.put(opts, :discovered_paths, files)}
      end
    end
  end

  defp expand_declared_patterns(root, opts) do
    expanded =
      Enum.reduce(
        [{:format_patterns, :format_paths}, {:credo_patterns, :credo_paths}],
        opts,
        fn {patterns_key, paths_key}, acc ->
          selected =
            Keyword.get(acc, patterns_key, [])
            |> Enum.flat_map(fn pattern ->
              Path.wildcard(Path.expand(pattern, root), match_dot: true)
            end)
            |> Enum.uniq()

          acc
          |> Keyword.put(paths_key, selected)
          |> Keyword.update(:explicit_paths, selected, &Enum.uniq(&1 ++ selected))
        end
      )

    {:ok, expanded}
  rescue
    _error -> {:unknown, :invalid_declared_input_pattern}
  end

  defp validate_declared_patterns(root, opts) do
    patterns = Keyword.get(opts, :format_patterns, []) ++ Keyword.get(opts, :credo_patterns, [])

    prefixes =
      patterns
      |> Enum.map(fn pattern ->
        pattern
        |> Path.expand(root)
        |> Path.split()
        |> Enum.take_while(&(not String.contains?(&1, ["*", "?", "{", "["])))
        |> Path.join()
      end)
      |> Enum.uniq()

    counters = %{file_opens: 0, file_bytes: 0, tree_visits: 0}

    result =
      Enum.reduce_while(prefixes, {:ok, counters}, fn prefix, {:ok, counts} ->
        result =
          case Keyword.get(opts, :glob_validator) do
            nil -> validate_pattern_prefix(root, prefix, opts, counts)
            validator -> validator.(root, prefix, opts, counts)
          end

        case result do
          {:ok, next_counts} -> {:cont, {:ok, next_counts}}
          {:unknown, _reason} = unknown -> {:halt, unknown}
        end
      end)

    with {:ok, counts} <- result,
         :ok <- validate_pattern_directories(root, patterns, opts),
         do: {:ok, counts}
  rescue
    _error -> {:unknown, :invalid_declared_input_pattern}
  end

  defp validate_pattern_directories(root, patterns, opts) do
    patterns
    |> Enum.flat_map(fn pattern ->
      pattern |> Path.expand(root) |> Path.dirname() |> Path.wildcard(match_dot: true)
    end)
    |> Enum.uniq()
    |> Enum.reduce_while(:ok, fn directory, :ok ->
      validate_pattern_directory(root, directory, opts)
    end)
  end

  defp validate_pattern_directory(root, directory, opts) do
    case File.lstat(directory) do
      {:ok, %{type: :directory}} ->
        case validate_selected_ownership(root, directory, opts) do
          :ok -> {:cont, :ok}
          unknown -> {:halt, unknown}
        end

      {:ok, %{type: :regular}} ->
        {:cont, :ok}

      {:error, :enoent} ->
        {:cont, :ok}

      {:error, reason} ->
        {:halt, {:unknown, {:declared_pattern_traversal, directory, reason}}}

      _other ->
        {:halt, {:unknown, {:unsupported_declared_pattern_root, directory}}}
    end
  end

  defp validate_selected_ownership(root, directory, opts) do
    cond do
      directory == root ->
        :ok

      not within?(directory, root) or excluded?(directory, root, opts) ->
        {:unknown, {:outside_owned_pattern, directory}}

      true ->
        with {:ok, %{type: :directory}} <- File.lstat(directory),
             {:error, :enoent} <- File.lstat(Path.join(directory, "mix.exs")) do
          validate_selected_ownership(root, Path.dirname(directory), opts)
        else
          {:error, reason} -> {:unknown, {:declared_pattern_traversal, directory, reason}}
          _other -> {:unknown, {:outside_owned_pattern, directory}}
        end
    end
  end

  defp validate_pattern_prefix(root, prefix, opts, counters) do
    case File.lstat(prefix) do
      {:ok, %{type: :directory}} ->
        case walk(root, prefix, opts, [], counters) do
          {:ok, _files, next_counts} -> {:ok, next_counts}
          {:unknown, _reason} = unknown -> unknown
        end

      {:ok, %{type: :regular}} ->
        {:ok, counters}

      {:error, :enoent} ->
        {:ok, counters}

      {:error, reason} ->
        {:unknown, {:declared_pattern_traversal, prefix, reason}}

      _other ->
        {:unknown, {:unsupported_declared_pattern_root, prefix}}
    end
  end

  defp discover(root, opts) do
    git_opts =
      Keyword.get(opts, :git_options, []) ++
        Keyword.take(opts, [:store_dir, :counters, :observation_cache, :declared_roots])

    case Git.files(root, git_opts) do
      {:ok, :nonrepo} ->
        walk(root, root, opts, [], %{file_opens: 0, file_bytes: 0, tree_visits: 0})

      {:ok, paths} ->
        owned_paths(root, paths, opts)

      {:unknown, _reason} = unknown ->
        unknown
    end
  end

  defp owned_paths(root, paths, opts) do
    directories = paths |> Enum.flat_map(&ancestor_dirs(Path.dirname(&1))) |> Enum.uniq()

    ownership =
      Enum.reduce_while(directories, {:ok, MapSet.new()}, fn directory, {:ok, nested} ->
        case File.lstat(Path.join([root, directory, "mix.exs"])) do
          {:ok, %{type: type}} when type in [:regular, :symlink] ->
            {:cont, {:ok, MapSet.put(nested, directory)}}

          {:error, :enoent} ->
            {:cont, {:ok, nested}}

          {:ok, _stat} ->
            {:cont, {:ok, nested}}

          {:error, reason} ->
            {:halt, {:unknown, {:ownership, directory, reason}}}
        end
      end)

    with {:ok, nested} <- ownership do
      files =
        Enum.reject(paths, fn path ->
          excluded?(Path.expand(path, root), root, opts) or
            declared_project_entry?(Path.expand(path, root), opts) or
            Enum.any?(nested, &within?(path, &1))
        end)

      {:ok, Enum.sort(Enum.uniq(files)), %{file_opens: 0, file_bytes: 0, tree_visits: 0}}
    end
  end

  defp walk(root, directory, opts, files, counters) do
    increment(opts, :tree_visits, 1)
    counters = Map.update!(counters, :tree_visits, &(&1 + 1))

    case File.ls(directory) do
      {:ok, names} ->
        walk_children(names, root, directory, opts, files, counters)

      {:error, reason} ->
        {:unknown, {:traversal, Path.relative_to(directory, root), reason}}
    end
  end

  defp walk_children(names, root, directory, opts, files, counters) do
    Enum.reduce_while(Enum.sort(names), {:ok, files, counters}, fn name, {:ok, acc, counts} ->
      path = Path.join(directory, name)

      case walk_entry(root, path, opts, acc, counts) do
        {:ok, next, next_counts} -> {:cont, {:ok, next, next_counts}}
        {:unknown, _reason} = unknown -> {:halt, unknown}
      end
    end)
    |> case do
      {:ok, paths, counts} -> {:ok, Enum.sort(paths), counts}
      unknown -> unknown
    end
  end

  defp walk_entry(root, path, opts, files, counters) do
    if excluded?(path, root, opts) do
      {:ok, files, counters}
    else
      case File.lstat(path) do
        {:ok, %{type: :directory}} ->
          walk_directory(root, path, opts, files, counters)

        {:ok, %{type: type}} when type in [:regular, :symlink] ->
          {:ok, [Path.relative_to(path, root) | files], counters}

        {:ok, _stat} ->
          {:unknown, {:unsupported_file_kind, Path.relative_to(path, root)}}

        {:error, reason} ->
          {:unknown, {:traversal, Path.relative_to(path, root), reason}}
      end
    end
  end

  defp walk_directory(root, path, opts, files, counters) do
    case File.lstat(Path.join(path, "mix.exs")) do
      {:ok, %{type: type}} when type in [:regular, :symlink] -> {:ok, files, counters}
      {:error, :enoent} -> walk(root, path, opts, files, counters)
      {:ok, _stat} -> walk(root, path, opts, files, counters)
      {:error, reason} -> {:unknown, {:ownership, Path.relative_to(path, root), reason}}
    end
  end

  defp read_paths(root, paths, entries, counters, reasons, opts) do
    Enum.reduce(paths, {entries, counters, reasons}, fn relative, {acc, counts, errors} ->
      read_entry(root, relative, acc, counts, errors, opts)
    end)
  end

  defp read_explicit(root, paths, entries, counters, reasons, opts) do
    Enum.reduce(Enum.uniq(paths), {entries, counters, reasons}, fn path, {acc, counts, errors} ->
      absolute = Path.expand(path, root)
      relative = relative_key(root, absolute)

      case File.lstat(absolute) do
        {:ok, %{type: :directory}} ->
          read_explicit_directory(root, absolute, {acc, counts, errors}, opts)

        _file ->
          read_entry(root, relative, acc, counts, errors, opts)
      end
    end)
  end

  defp read_explicit_directory(root, absolute, {acc, counts, errors}, opts) do
    case walk(absolute, absolute, opts, [], counts) do
      {:ok, children, next_counts} ->
        child_paths = Enum.map(children, &relative_key(root, Path.join(absolute, &1)))
        read_paths(root, child_paths, acc, next_counts, errors, opts)

      {:unknown, reason} ->
        {acc, counts, [reason | errors]}
    end
  end

  defp read_entry(root, relative, entries, counters, reasons, opts) do
    if Map.has_key?(entries, relative) do
      {entries, counters, reasons}
    else
      path = absolute_key(root, relative)
      seed_entry = get_in(Keyword.get(opts, :seed, %{}), [:entries, relative])

      {entry, counts} =
        if reusable_seed?(seed_entry, path) do
          {seed_entry, counters}
        else
          observe(path, root, counters, opts)
        end

      reason = Map.get(entry, :reason)
      reasons = if reason, do: [{reason, relative} | reasons], else: reasons

      reasons =
        if relative in [
             "mix.exs",
             relative_key(root, Path.expand(Keyword.get(opts, :mixfile, "mix.exs"), root))
           ] and entry.status == :missing and Keyword.get(opts, :require_mix?, true),
           do: [:missing_mix_exs | reasons],
           else: reasons

      {Map.put(entries, relative, entry), counts, reasons}
    end
  end

  defp observe(path, root, counters, opts) do
    case File.lstat(path, time: :posix) do
      {:ok, %{type: :regular} = before} ->
        regular_file(path, before, counters, opts)

      {:ok, %{type: :symlink} = before} ->
        observe_link(path, root, before, counters, opts)

      {:ok, %{type: :directory}} ->
        {%{status: :unknown, kind: :directory, reason: :directory_symlink_or_gitlink}, counters}

      {:ok, %{type: type}} ->
        {%{status: :unknown, kind: type, reason: :unsupported_file_kind}, counters}

      {:error, :enoent} ->
        {%{status: :missing, kind: :file, content_digest: nil}, counters}

      {:error, reason} ->
        {%{status: :unknown, kind: :file, reason: {:file_stat, reason}}, counters}
    end
  end

  defp observe_link(path, root, before, counters, opts) do
    with {:ok, link} <- File.read_link(path),
         {:ok, target} <- canonical_path(Path.expand(link, Path.dirname(path))),
         true <- declared_target?(target, root, opts),
         {:ok, %{type: :regular} = target_stat} <- File.stat(target, time: :posix) do
      {entry, counters} = stream_file(target, target_stat, counters, opts)

      link_identity = %{
        kind: :symlink,
        link: link,
        target: target,
        identity: signature(before),
        target_identity: signature(target_stat)
      }

      {verify_link(path, entry, link_identity), counters}
    else
      false ->
        {%{status: :unknown, kind: :symlink, reason: :undeclared_symlink_target}, counters}

      _error ->
        {%{status: :unknown, kind: :symlink, reason: :unreadable_or_directory_symlink}, counters}
    end
  end

  defp verify_link(path, entry, identity) do
    with {:ok, current} <- File.lstat(path, time: :posix),
         true <- signature(current) == identity.identity do
      Map.merge(entry, identity)
    else
      _changed -> %{status: :unknown, kind: :symlink, reason: :changed_during_snapshot}
    end
  end

  # Share content, not a project's classification, discovered paths or
  # symlink authorization. A stat change within the observation forces a read.
  defp regular_file(path, before, counters, opts) do
    case opts[:observation_cache] do
      nil -> stream_file(path, before, counters, opts)
      table -> observed_file(table, path, before, counters, opts)
    end
  end

  defp observed_file(table, path, before, counters, opts) do
    key = {:file_content, path}
    identity = signature(before)

    case :ets.lookup(table, key) do
      [{^key, %{identity: ^identity} = entry}] ->
        {entry, counters}

      _other ->
        {entry, counts} = stream_file(path, before, counters, opts)
        if entry.status == :present, do: :ets.insert(table, {key, entry})
        {entry, counts}
    end
  end

  defp stream_file(path, before, counters, opts) do
    case File.open(path, [:read, :binary]) do
      {:ok, device} ->
        increment(opts, :file_opens, 1)
        counters = Map.update!(counters, :file_opens, &(&1 + 1))

        result =
          try do
            read_chunks(device, :crypto.hash_init(:sha256), 0)
          after
            File.close(device)
          end

        finish_file(path, before, result, counters, opts)

      {:error, reason} ->
        {%{status: :unknown, kind: :file, reason: {:file_read, reason}}, counters}
    end
  end

  defp read_chunks(device, context, bytes) do
    case IO.binread(device, @chunk_size) do
      :eof ->
        {:ok, Hash.digest(:crypto.hash_final(context)), bytes}

      chunk when is_binary(chunk) ->
        read_chunks(device, :crypto.hash_update(context, chunk), bytes + byte_size(chunk))

      {:error, reason} ->
        {:unknown, {:file_read, reason}}
    end
  end

  defp finish_file(path, before, {:ok, digest, bytes}, counters, opts) do
    increment(opts, :file_bytes, bytes)
    counters = Map.update!(counters, :file_bytes, &(&1 + bytes))

    case File.lstat(path, time: :posix) do
      {:ok, after_stat} ->
        if signature(before) == signature(after_stat) and bytes == before.size do
          {%{status: :present, kind: :file, content_digest: digest, identity: signature(before)},
           counters}
        else
          {%{status: :unknown, kind: :file, reason: :changed_during_snapshot}, counters}
        end

      {:error, _reason} ->
        {%{status: :unknown, kind: :file, reason: :changed_during_snapshot}, counters}
    end
  end

  defp finish_file(_path, _before, {:unknown, reason}, counters, _opts),
    do: {%{status: :unknown, kind: :file, reason: reason}, counters}

  defp build_snapshot(root, project_path, entries, counters, reasons, opts, files_hash \\ nil) do
    hashes = snapshot_hashes(entries, root, opts, files_hash)

    lockfile = relative_key(root, Path.expand(Keyword.get(opts, :lockfile, "mix.lock"), root))
    reasons = Enum.uniq(reasons)
    required_known? = reasons == []

    Map.merge(hashes, %{
      root: root,
      project_path: project_path,
      status: if(required_known?, do: :ok, else: :unknown),
      reason: List.first(reasons),
      unknown_reasons: reasons,
      entries: entries,
      discovered_paths: MapSet.new(Keyword.get(opts, :discovered_paths, [])),
      counters: combine_counters(counters, Keyword.get(opts, :seed)),
      mix_exs_hash:
        category_hash(
          Map.take(entries, [
            relative_key(root, Path.expand(Keyword.get(opts, :mixfile, "mix.exs"), root))
          ]),
          "mix.exs"
        ),
      mix_lock_hash: category_hash(Map.take(entries, [lockfile]), "mix.lock")
    })
  end

  defp snapshot_hashes(entries, root, opts, files_hash) do
    case opts[:inspection_projection] do
      :all_files -> %{files_hash: files_hash || category_hash(entries, "files")}
      _other -> full_snapshot_hashes(encoded_entries(entries), root, opts, files_hash)
    end
  end

  defp full_snapshot_hashes(encoded, root, opts, files_hash) do
    Map.new(@categories, fn category ->
      {hash_key(category), snapshot_category_hash(category, encoded, root, opts, files_hash)}
    end)
  end

  defp snapshot_category_hash(:files, _entries, _root, _opts, hash) when is_binary(hash), do: hash

  defp snapshot_category_hash(:files, encoded, _root, _opts, _hash),
    do: encoded_category_hash(encoded, "files")

  defp snapshot_category_hash(category, encoded, root, opts, _hash) do
    selected =
      Enum.filter(encoded, fn {path, _entry} -> category?(category, path, root, opts) end)

    encoded_category_hash(selected, Atom.to_string(category))
  end

  defp category_hash(entries, label) do
    if Enum.any?(entries, fn {_path, entry} -> entry.status == :unknown end) do
      nil
    else
      semantic =
        Enum.map(entries, fn {path, entry} ->
          {path, Map.drop(entry, [:identity, :target_identity])}
        end)

      Hash.hash("files:" <> label, Enum.sort_by(semantic, &elem(&1, 0)))
    end
  end

  defp encoded_entries(entries) do
    entries
    |> Enum.map(fn
      {path, %{status: :unknown}} -> {path, {:unknown, :unknown_file}}
      {path, entry} -> {path, encode_file_entry(path, entry)}
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp encode_file_entry(path, entry) do
    case Hash.canonical({path, Map.drop(entry, [:identity, :target_identity])}) do
      {:ok, encoded} -> {:ok, IO.iodata_to_binary(encoded)}
      {:unknown, _reason} = unknown -> unknown
    end
  end

  defp encoded_category_hash(entries, label),
    do: Hash.hash_encoded_list("files:" <> label, Enum.map(entries, &elem(&1, 1)))

  defp category?(:source, path, root, opts), do: source?(path, root, opts)

  defp category?(:test, path, root, opts),
    do:
      not docs?(path, root, opts) and
        path_under?(path, Keyword.get(opts, :test_paths, ["test"]), root)

  defp category?(:docs, path, root, opts), do: docs?(path, root, opts)

  defp category?(:format, path, root, opts),
    do:
      path == ".formatter.exs" or String.ends_with?(path, [".ex", ".exs"]) or
        path_under?(path, Keyword.get(opts, :format_paths, []), root)

  defp category?(:credo, path, root, opts),
    do:
      path == ".credo.exs" or String.ends_with?(path, [".ex", ".exs"]) or
        path_under?(path, Keyword.get(opts, :credo_paths, []), root)

  defp category?(:config, path, root, opts), do: config?(path, root, opts)

  defp category?(:other, path, root, opts) do
    not source?(path, root, opts) and not category?(:test, path, root, opts) and
      not docs?(path, root, opts) and not config?(path, root, opts) and
      path != relative_key(root, Path.expand(Keyword.get(opts, :lockfile, "mix.lock"), root))
  end

  defp category?(:extra, path, root, opts),
    do: path_under?(path, Keyword.get(opts, :invalidators, []), root)

  defp source?(path, root, opts) do
    path == "mix.exs" or config?(path, root, opts) or
      (not docs?(path, root, opts) and
         path_under?(path, Keyword.get(opts, :source_paths, ["lib", "src", "priv"]), root))
  end

  defp docs?(path, root, opts) do
    String.ends_with?(path, ".md") or
      path_under?(path, Keyword.get(opts, :docs_paths, ["docs", "guides"]), root)
  end

  defp config?(path, root, opts) do
    Path.basename(path) in [".formatter.exs", ".credo.exs"] or
      path_under?(path, ["config" | Keyword.get(opts, :config_paths, [])], root)
  end

  defp path_under?(path, paths, root) do
    Enum.any?(paths, fn candidate ->
      within?(absolute_key(root, path), Path.expand(candidate, root))
    end)
  end

  defp excluded?(path, root, opts) do
    relative = Path.relative_to(path, root)
    excluded = Keyword.get(opts, :excluded_paths, []) ++ List.wrap(Keyword.get(opts, :store_dir))

    Enum.any?(Path.split(relative), &(&1 in @excluded_segments)) or
      Enum.any?(excluded, &within?(path, Path.expand(&1, root)))
  end

  defp declared_target?(target, root, opts) do
    roots = [root | Keyword.get(opts, :declared_roots, [])]
    inputs = Keyword.get(opts, :invalidators, []) |> Enum.map(&Path.expand(&1, root))
    Enum.any?(roots, &within?(target, Path.expand(&1))) or target in inputs
  end

  defp declared_project_entry?(path, opts) do
    path in Keyword.get(opts, :declared_roots, []) and File.dir?(path)
  end

  defp reusable_seed?(%{kind: :file, status: :present, identity: identity}, path) do
    case File.lstat(path, time: :posix) do
      {:ok, stat} -> signature(stat) == identity
      {:error, _reason} -> false
    end
  end

  defp reusable_seed?(
         %{
           kind: :symlink,
           status: :present,
           identity: identity,
           target: target,
           target_identity: target_identity
         },
         path
       ) do
    with {:ok, link_stat} <- File.lstat(path, time: :posix),
         {:ok, target_stat} <- File.lstat(target, time: :posix) do
      signature(link_stat) == identity and signature(target_stat) == target_identity
    else
      _other -> false
    end
  end

  defp reusable_seed?(_entry, _path), do: false

  defp signature(stat),
    do:
      Map.take(stat, [:type, :size, :mtime, :ctime, :inode, :major_device, :minor_device, :mode])

  defp resolve_components([], current, _depth), do: {:ok, current}

  defp resolve_components(_components, _current, depth) when depth > 40,
    do: {:unknown, :symlink_loop}

  defp resolve_components([component | rest], current, depth) do
    path = if current == "", do: component, else: Path.join(current, component)

    case File.lstat(path) do
      {:ok, %{type: :symlink}} ->
        case File.read_link(path) do
          {:ok, link} ->
            replacement = Path.expand(link, Path.dirname(path))
            resolve_components(Path.split(replacement) ++ rest, "", depth + 1)

          {:error, reason} ->
            {:unknown, {:symlink_resolution, reason}}
        end

      {:ok, _stat} ->
        resolve_components(rest, path, depth)

      {:error, reason} ->
        {:unknown, {:path_resolution, reason}}
    end
  end

  defp ancestor_dirs("."), do: []
  defp ancestor_dirs(directory), do: [directory | ancestor_dirs(Path.dirname(directory))]
  defp within?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp relative_key(root, absolute),
    do:
      if(within?(absolute, root),
        do: Path.relative_to(absolute, root),
        else: "external:" <> absolute
      )

  defp absolute_key(_root, "external:" <> absolute), do: absolute
  defp absolute_key(root, relative), do: Path.expand(relative, root)

  defp hash_key(:files), do: :files_hash
  defp hash_key(:source), do: :source_hash
  defp hash_key(:test), do: :test_hash
  defp hash_key(:docs), do: :docs_hash
  defp hash_key(:format), do: :format_hash
  defp hash_key(:credo), do: :credo_hash
  defp hash_key(:config), do: :config_hash
  defp hash_key(:other), do: :other_hash
  defp hash_key(:extra), do: :extra_hash

  defp unknown_snapshot(root, project_path, reason) do
    @categories
    |> Map.new(&{hash_key(&1), nil})
    |> Map.merge(%{
      root: root,
      project_path: project_path,
      status: :unknown,
      reason: reason,
      unknown_reasons: [reason],
      mix_exs_hash: nil,
      mix_lock_hash: nil,
      entries: %{},
      discovered_paths: MapSet.new(),
      counters: %{file_opens: 0, file_bytes: 0, tree_visits: 0}
    })
  end

  defp combine_counters(counters, %{counters: previous}),
    do: Map.merge(previous, counters, fn _key, left, right -> left + right end)

  defp combine_counters(counters, _seed), do: counters

  defp increment(opts, key, count) do
    case Keyword.get(opts, :counters) do
      nil -> :ok
      table -> :ets.update_counter(table, key, count, {key, 0})
    end
  end
end
