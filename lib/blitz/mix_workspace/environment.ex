defmodule Blitz.MixWorkspace.Environment do
  @moduledoc false
  @prefixes ~w(MIX_ HEX_ ERL_ ELIXIR_ ERTS_ REBAR_ LC_)
  @keys ~w(PATH HOME USERPROFILE XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME
    XDG_STATE_HOME LANG CC CXX CPP AR RANLIB CFLAGS CXXFLAGS CPPFLAGS LDFLAGS
    MAKE MAKEFLAGS PKG_CONFIG PKG_CONFIG_PATH PKG_CONFIG_LIBDIR LD_LIBRARY_PATH
    DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH)

  def effective(command, opts) do
    Enum.reduce(command.env, Keyword.get_lazy(opts, :inherited_env, &System.get_env/0), fn
      {key, nil}, env -> Map.delete(env, key)
      {key, value}, env -> Map.put(env, key, value)
    end)
  end

  def selected(command, opts) do
    env = effective(command, opts)

    keys =
      @keys ++
        Keyword.get(opts, :env_keys, []) ++
        Keyword.get(opts, :explicit_env_keys, []) ++
        Enum.map(command.env, &elem(&1, 0)) ++
        Enum.filter(Map.keys(env), fn key ->
          Enum.any?(@prefixes, &String.starts_with?(key, &1))
        end)

    for key <- Enum.sort(Enum.uniq(keys)) do
      {key,
       case Map.fetch(env, key) do
         {:ok, value} -> {:present, value}
         :error -> :absent
       end}
    end
  end

  def execution_command(command, opts) do
    effective = effective(command, opts)

    unset =
      for key <- Map.keys(System.get_env()), not Map.has_key?(effective, key), do: {key, nil}

    %{command | env: Enum.sort(Map.to_list(effective) ++ unset)}
  end
end
