defmodule Bundlex.Toolchain.Common.Unix.OSDeps do
  @moduledoc false

  alias Bundlex.Output
  alias Bundlex.Toolchain.Common.Unix.PrecompiledLibs

  @fingerprint_file ".fingerprint"

  @spec resolve_os_deps(Bundlex.Native.t()) :: Bundlex.Native.t()
  def resolve_os_deps(native) do
    {cflags_list, libs_list} =
      native.os_deps
      |> Enum.map(&handle_old_api(native.name, &1))
      |> Enum.map(fn {name, providers} ->
        resolve_os_dep(name, native.app, Bunch.listify(providers), native, [])
      end)
      |> Enum.unzip()

    compiler_flags = cflags_list |> List.flatten() |> Enum.uniq()
    libs_flags = libs_list |> List.flatten() |> Enum.uniq()

    %{
      native
      | compiler_flags: native.compiler_flags ++ compiler_flags,
        linker_flags: native.linker_flags ++ libs_flags
    }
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
      {:ok, cflags, libs} ->
        {cflags, libs}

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
      {:ok, cflags, libs}
    end
  end

  defp resolve_os_dep_provider(name, {:precompiled, url}, native) do
    resolve_os_dep_provider(name, {:precompiled, url, "#{name}"}, native)
  end

  defp resolve_os_dep_provider(name, {:precompiled, url, lib_names}, native) do
    is_precompiled_disabled =
      case Application.get_env(:bundlex, :disable_precompiled_os_deps, false) do
        bool when is_boolean(bool) -> bool
        [apps: apps] when is_list(apps) -> native.app in apps
      end

    if is_precompiled_disabled do
      {:skip,
       """
       is disabled in the application configuration, check the config.exs file.
       """}
    else
      lib_names = lib_names |> Bunch.listify() |> Enum.map(&remove_lib_prefix/1)

      with {:ok, package} <- maybe_download_precompiled_package(name, url),
           :ok <- copy_precompiled_libs_to_priv(package, lib_names, native) do
        {:ok, get_precompiled_cflags(package), get_precompiled_libs_flags(package, lib_names)}
      end
    end
  end

  defp copy_precompiled_libs_to_priv(package, lib_names, native) do
    output_path = Bundlex.Toolchain.output_path(native.app, native.interface)

    # Bundlex versions before 1.6.0 put the whole lib dir of the package here
    output_path |> Path.join(package.dir_name) |> File.rm_rf!()

    libs_output_path = output_path |> Path.join(precompiled_libs_path(package))

    package.path
    |> Path.join("lib")
    |> PrecompiledLibs.copy(lib_names, libs_output_path)
    |> case do
      :ok -> :ok
      {:error, reason} -> {:error, "couldn't read the libs of the precompiled package: #{reason}"}
    end
  end

  defp get_precompiled_libs_flags(package, lib_names) do
    # TODO: pass the platform via arguments
    # $ORIGIN must be escaped so that it's not treated as an ENV variable
    rpath_root =
      case Bundlex.get_target() do
        %{os: "darwin" <> _rest} -> "@loader_path"
        %{os: "linux"} -> "\\$ORIGIN"
        %{os: _other} -> ""
      end

    lib_flags = lib_names |> Enum.map(&"-l#{&1}")

    [
      "-L#{Path.join(package.path, "lib")}",
      "-Wl,-rpath,#{rpath_root}/#{precompiled_libs_path(package)}",
      "-Wl,-rpath,/opt/homebrew/lib"
    ] ++ lib_flags
  end

  defp precompiled_libs_path(package) do
    Path.join("precompiled_libs", package.fingerprint)
  end

  defp get_precompiled_cflags(package) do
    ["-I#{Path.join(package.path, "include")}"]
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
        #{format_exception(e)}
        """

        {:error, error}
    end
  end

  defp remove_lib_prefix("lib" <> libname), do: libname
  defp remove_lib_prefix(libname), do: libname

  defp maybe_download_precompiled_package(_name, nil) do
    {:error, "ignored, no URL provided"}
  end

  defp maybe_download_precompiled_package(name, url) do
    precompiled_path = Path.join(Bundlex.Toolchain.bundlex_shared_path(), "precompiled")
    File.mkdir_p!(precompiled_path)
    package_dir_name = Zarex.sanitize(url)
    package_path = Path.join(precompiled_path, package_dir_name)
    fingerprint_path = Path.join(package_path, @fingerprint_file)

    fingerprint_path
    |> File.read()
    |> case do
      {:ok, fingerprint} when fingerprint != "" ->
        {:ok, %{dir_name: package_dir_name, path: package_path, fingerprint: fingerprint}}

      _no_fingerprint ->
        # The package has not been downloaded yet, its download was interrupted, or it was
        # downloaded by Bundlex before 1.6.0, which did not write fingerprints
        File.rm_rf!(package_path)
        File.mkdir!(package_path)

        try do
          temporary_destination = Path.join(precompiled_path, "temporary")
          download(url, temporary_destination)
          Output.info("Successfully downloaded precompiled #{name} build from #{url}")

          {_output, 0} =
            System.shell(
              "tar -xf #{temporary_destination} -C #{package_path} --strip-components 1"
            )

          fingerprint =
            temporary_destination |> File.read!() |> :erlang.md5() |> Base.encode16(case: :lower)

          File.rm!(temporary_destination)
          File.write!(fingerprint_path, fingerprint)
          {:ok, %{dir_name: package_dir_name, path: package_path, fingerprint: fingerprint}}
        rescue
          e ->
            File.rm_rf!(package_path)

            error = """
            couldn't download and extract the precompiled dependency #{inspect(name)} due to:
            #{format_exception(e)}
            """

            {:error, error}
        end
    end
  end

  defp download(url, dest) do
    response = Req.get!(url)

    case response.status do
      200 ->
        File.write!(dest, response.body)

      _other ->
        raise BundlexError, """
        Cannot download file from #{url}
        Response status: #{response.status}
        """
    end
  end

  defp format_exception(exception) do
    Exception.format(:error, exception)
    |> String.trim()
    |> String.replace(~r/^/m, "\t")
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
