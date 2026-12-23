defmodule Bundlex.Toolchain.Common.Unix.OSDeps.Precompiled do
  @moduledoc false

  alias Bundlex.Helper.SharedLibHelper
  alias Bundlex.{Output, Toolchain}

  @type libs :: %{(output_dir :: Path.t()) => SharedLibHelper.libs()}

  @fingerprint_file ".fingerprint"
  @libs_dir "precompiled_libs"
  @interfaces [nil, :nif, :cnode, :port]

  @spec resolve(
          name :: atom,
          url :: String.t() | nil,
          lib_names :: String.t() | [String.t()],
          Bundlex.Native.t()
        ) ::
          {:ok, compiler_flags :: [String.t()], linker_flags :: [String.t()], libs}
          | {:skip | :error, reason :: String.t()}
  def resolve(name, url, lib_names, native) do
    is_disabled =
      case Application.get_env(:bundlex, :disable_precompiled_os_deps, false) do
        bool when is_boolean(bool) -> bool
        [apps: apps] when is_list(apps) -> native.app in apps
      end

    if is_disabled do
      {:skip,
       """
       is disabled in the application configuration, check the config.exs file.
       """}
    else
      lib_names = lib_names |> Bunch.listify() |> Enum.map(&remove_lib_prefix/1)

      with {:ok, package} <- maybe_download_package(name, url) do
        libs = find_libs(package, lib_names)

        libs_output_path =
          native.app
          |> Toolchain.output_path(native.interface)
          |> Path.join(libs_path(package))

        {:ok, get_cflags(package), get_libs_flags(package, lib_names),
         %{libs_output_path => libs}}
      end
    end
  end

  # Copies the libs missing in the `priv` of the app and deletes the ones it no longer needs
  @spec sync_libs(Application.app(), [libs]) :: :ok
  def sync_libs(app, precompiled_libs_of_natives) do
    precompiled_libs = merge_libs(precompiled_libs_of_natives)
    output_dirs = Map.keys(precompiled_libs)

    output_paths = @interfaces |> Enum.map(&Toolchain.output_path(app, &1))
    output_paths |> Enum.each(&remove_old_package_dirs/1)

    output_paths
    |> Enum.map(&Path.join(&1, @libs_dir))
    |> Enum.each(fn dir ->
      output_dirs
      |> Enum.filter(&(Path.dirname(&1) == dir))
      |> Enum.map(&Path.basename/1)
      |> case do
        [] -> File.rm_rf!(dir)
        used_names -> remove_other_entries(dir, used_names)
      end
    end)

    precompiled_libs
    |> Enum.each(fn {output_dir, libs} ->
      File.mkdir_p!(output_dir)
      libs |> Enum.each(&store_lib(&1, output_dir))
      stored_names = libs |> Enum.map(fn {_name, {stored_name, _path}} -> stored_name end)
      remove_other_entries(output_dir, Map.keys(libs) ++ stored_names)
    end)
  end

  @spec merge_libs([libs]) :: libs
  def merge_libs(precompiled_libs_list) do
    precompiled_libs_list
    |> Enum.reduce(%{}, fn precompiled_libs, merged_libs ->
      Map.merge(merged_libs, precompiled_libs, fn _output_dir, libs, other_libs ->
        Map.merge(libs, other_libs)
      end)
    end)
  end

  defp store_lib({name, {stored_name, path}}, output_dir) do
    stored_path = Path.join(output_dir, stored_name)

    if not File.exists?(stored_path) do
      # If `mix compile` is stopped while a lib is being copied, the incomplete file must not
      # have the final name, because the next run would take it for the whole lib
      partial_path = stored_path <> ".partial"
      File.cp!(path, partial_path)
      File.rename!(partial_path, stored_path)
    end

    if name != stored_name do
      link = Path.join(output_dir, name)
      File.rm_rf!(link)
      File.ln_s!(stored_name, link)
    end
  end

  # Bundlex versions before 1.6.0 put the whole lib dir of each package directly in
  # `priv/bundlex/<interface>`, under a name made from the URL of the package
  defp remove_old_package_dirs(output_path) do
    output_path
    |> File.ls()
    |> case do
      {:ok, names} ->
        names
        |> Enum.filter(&String.starts_with?(&1, "http"))
        |> Enum.map(&Path.join(output_path, &1))
        |> Enum.reject(&File.regular?/1)
        |> Enum.each(&File.rm_rf!/1)

      {:error, :enoent} ->
        :ok
    end
  end

  defp remove_other_entries(dir, kept_names) do
    dir
    |> File.ls()
    |> case do
      {:ok, names} -> (names -- kept_names) |> Enum.each(&(dir |> Path.join(&1) |> File.rm_rf!()))
      {:error, :enoent} -> :ok
    end
  end

  defp find_libs(package, lib_names) do
    lib_dir = Path.join(package.path, "lib")

    extension =
      case Bundlex.get_target() do
        %{os: "darwin" <> _rest} -> ".dylib"
        %{os: _other} -> ".so"
      end

    lib_names
    |> Enum.map(&"lib#{&1}#{extension}")
    |> Enum.filter(&(lib_dir |> Path.join(&1) |> File.exists?()))
    |> then(&SharedLibHelper.find_with_dependencies(lib_dir, &1))
    |> case do
      {:ok, libs} ->
        libs

      {:error, reason} ->
        Output.warn("""
        Couldn't find which libs of a precompiled package are needed, because #{reason}
        Copying all libs of the package to `priv`, which makes releases bigger.
        """)

        find_all_libs(lib_dir, extension)
    end
  end

  defp find_all_libs(lib_dir, extension) do
    lib_dir
    |> File.ls!()
    |> Enum.filter(fn name ->
      String.contains?(name, extension) and lib_dir |> Path.join(name) |> File.regular?()
    end)
    |> Map.new(fn name ->
      path = lib_dir |> Path.join(name) |> real_path()
      {name, {Path.basename(path), path}}
    end)
  end

  defp real_path(path) do
    path
    |> File.read_link()
    |> case do
      {:ok, target} -> target |> Path.expand(Path.dirname(path)) |> real_path()
      {:error, _not_a_link} -> path
    end
  end

  defp get_libs_flags(package, lib_names) do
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
      "-Wl,-rpath,#{rpath_root}/#{libs_path(package)}",
      "-Wl,-rpath,/opt/homebrew/lib"
    ] ++ lib_flags
  end

  defp libs_path(package) do
    Path.join(@libs_dir, package.fingerprint)
  end

  defp get_cflags(package) do
    ["-I#{Path.join(package.path, "include")}"]
  end

  defp remove_lib_prefix("lib" <> libname), do: libname
  defp remove_lib_prefix(libname), do: libname

  defp maybe_download_package(_name, nil) do
    {:error, "ignored, no URL provided"}
  end

  defp maybe_download_package(name, url) do
    packages_path = Toolchain.bundlex_shared_path() |> Path.join("precompiled")
    File.mkdir_p!(packages_path)
    package_path = Path.join(packages_path, Zarex.sanitize(url))
    fingerprint_path = Path.join(package_path, @fingerprint_file)

    fingerprint_path
    |> File.read()
    |> case do
      {:ok, fingerprint} when fingerprint != "" ->
        {:ok, %{path: package_path, fingerprint: fingerprint}}

      _no_fingerprint ->
        # The package has not been downloaded yet, its download was interrupted, or it was
        # downloaded by Bundlex before 1.6.0, which did not write fingerprints
        File.rm_rf!(package_path)
        File.mkdir!(package_path)

        try do
          temporary_destination = Path.join(packages_path, "temporary")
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
          {:ok, %{path: package_path, fingerprint: fingerprint}}
        rescue
          e ->
            File.rm_rf!(package_path)

            error = """
            couldn't download and extract the precompiled dependency #{inspect(name)} due to:
            #{Output.format_exception(e)}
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
end
