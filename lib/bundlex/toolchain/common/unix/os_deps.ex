defmodule Bundlex.Toolchain.Common.Unix.OSDeps do
  @moduledoc false

  alias __MODULE__.Precompiled
  alias Bundlex.Output

  @spec resolve_os_deps(Bundlex.Native.t()) :: {Bundlex.Native.t(), Precompiled.libs()}
  def resolve_os_deps(native) do
    {cflags_list, libs_list, precompiled_libs_list} =
      native.os_deps
      |> Enum.map(&handle_old_api(native.name, &1))
      |> Enum.map(fn {name, providers} ->
        resolve_os_dep(name, native.app, Bunch.listify(providers), native, [])
      end)
      |> :lists.unzip3()

    compiler_flags = cflags_list |> List.flatten() |> Enum.uniq()
    libs_flags = libs_list |> List.flatten() |> Enum.uniq()

    native = %{
      native
      | compiler_flags: native.compiler_flags ++ compiler_flags,
        linker_flags: native.linker_flags ++ libs_flags
    }

    {native, Precompiled.merge_libs(precompiled_libs_list)}
  end

  defp handle_old_api(native_name, entry) do
    is_old_api =
      case entry do
        {:pkg_config, value} ->
          is_binary(value) or (is_list(value) and value != [] and Enum.all?(value, &is_binary/1))

        {name, _providers} when is_atom(name) ->
          false

        {_providers, _lib_names} ->
          true
      end

    if is_old_api do
      Output.warn("""
      Native #{inspect(native_name)} uses deprecated syntax for `os_deps`. \
      See `Bundlex.Project.os_dep` for the new syntax.
      """)

      {providers, lib_names} = entry

      name = lib_names |> Bunch.listify() |> Enum.join("_") |> String.to_atom()

      providers =
        providers
        |> Bunch.listify()
        |> Enum.map(fn
          {:precompiled, url} -> {:precompiled, url, lib_names}
          :pkg_config -> {:pkg_config, lib_names}
        end)

      {name, providers}
    else
      entry
    end
  end

  defp resolve_os_dep(name, app, [], _native, []) do
    Output.raise("""
    Couldn't load OS dependency #{inspect(name)} of package #{app}, \
    because no providers were specified. \
    Make sure to follow installation instructions that may be available in the readme of #{app}.
    """)
  end

  defp resolve_os_dep(name, app, [], _native, errors) do
    Output.raise("""
    Couldn't load OS dependency #{inspect(name)} of package #{app}. \
    Make sure to follow installation instructions that may be available in the readme of #{app}.

    Tried the following providers:

    #{errors |> Enum.reverse() |> Enum.join("\n")}
    """)
  end

  defp resolve_os_dep(name, app, [provider | providers], native, errors) do
    case resolve_os_dep_provider(name, provider, native) do
      {:ok, cflags, libs, precompiled_libs} ->
        {cflags, libs, precompiled_libs}

      {:skip, reason} ->
        resolve_os_dep(name, app, providers, native, [
          "Provider `#{inspect(provider)}` #{reason}" | errors
        ])

      {:error, reason} ->
        warn_provider_change(reason, provider, providers)

        resolve_os_dep(name, app, providers, native, [
          "Provider `#{inspect(provider)}` #{reason}" | errors
        ])
    end
  end

  defp resolve_os_dep_provider(name, :pkg_config, native) do
    resolve_os_dep_provider(name, {:pkg_config, "#{name}"}, native)
  end

  defp resolve_os_dep_provider(_name, {:pkg_config, pkg_configs}, _native) do
    pkg_configs = Bunch.listify(pkg_configs)

    with {:ok, cflags} <- get_flags_from_pkg_config(pkg_configs, :cflags),
         {:ok, libs} <- get_flags_from_pkg_config(pkg_configs, :libs) do
      {:ok, cflags, libs, %{}}
    end
  end

  defp resolve_os_dep_provider(name, {:precompiled, url}, native) do
    resolve_os_dep_provider(name, {:precompiled, url, "#{name}"}, native)
  end

  defp resolve_os_dep_provider(name, {:precompiled, url, lib_names}, native) do
    Precompiled.resolve(name, url, lib_names, native)
  end

  defp get_flags_from_pkg_config(pkg_configs, flags_type) do
    try do
      flags_type = "--#{flags_type}"
      System.put_env("PATH", System.get_env("PATH", "") <> ":/usr/local/bin:/opt/homebrew/bin")

      case System.cmd("which", ["pkg-config"]) do
        {_path, 0} ->
          :ok

        {_path, _error} ->
          raise BundlexError, """
          pkg-config not found. Bundlex needs pkg-config to find packages in system.
          On Mac OS, you can install pkg-config via Homebrew by typing `brew install pkg-config`.
          """
      end

      pkg_configs
      |> Enum.map(fn pkg_config ->
        case System.cmd("pkg-config", [flags_type, pkg_config], stderr_to_stdout: true) do
          {output, 0} ->
            String.trim_trailing(output)

          {output, error} ->
            raise BundlexError, """
            pkg-config error:
            Code: #{error}
            #{output}
            """
        end
      end)
      |> then(&{:ok, &1})
    rescue
      e ->
        error = """
        couldn't load #{inspect(pkg_configs)} libraries with pkg-config due to:
        #{Output.format_exception(e)}
        """

        {:error, error}
    end
  end

  # pkg_config .pc name can differ on different systems/vendors
  # no warning is emited if next provider is same type, example:
  # {:pkg_config, "SDL2"},
  # {:pkg_config, "sdl2"}
  defp warn_provider_change(reason, provider, [next_provider | _rest]) do
    if provider_type(provider) !== provider_type(next_provider) do
      Output.warn("""
      Couldn't load OS dependency using #{inspect(provider)}

      #{reason}

      Loading using #{inspect(next_provider)}
      """)
    end
  end

  defp warn_provider_change(_reason, _provider, _providers), do: nil

  defp provider_type(provider) when is_atom(provider), do: provider
  defp provider_type(provider), do: elem(provider, 0)
end
