defmodule Bundlex.Toolchain.Common.Unix.PrecompiledLibs do
  @moduledoc false
  # Copies the shared libraries that a native needs at runtime out of a precompiled package

  alias Bundlex.Output

  @spec copy(lib_dir :: Path.t(), lib_names :: [String.t()], output_dir :: Path.t()) :: :ok
  def copy(lib_dir, lib_names, output_dir) do
    {format, extension} =
      case Bundlex.get_target() do
        %{os: "darwin" <> _rest} -> {:mach_o, ".dylib"}
        %{os: _other} -> {:elf, ".so"}
      end

    linked_libs =
      lib_names
      |> Enum.map(&"lib#{&1}#{extension}")
      |> Enum.filter(&(lib_dir |> Path.join(&1) |> File.exists?()))
      |> Enum.map(&{:linked, &1})

    linked_libs
    |> resolve(lib_dir, format, %{})
    |> case do
      {:ok, libs} ->
        File.mkdir_p!(output_dir)
        libs |> Enum.each(&store(&1, output_dir))

      {:error, reason} ->
        Output.warn("""
        Couldn't find which libs of the precompiled package in #{lib_dir} are needed, \
        because #{reason}
        Copying all of them to #{output_dir}, which makes releases bigger. \
        They stay there until that directory is removed.
        """)

        File.mkdir_p!(output_dir)
        File.cp_r!(lib_dir, output_dir)
        :ok
    end
  end

  defp store({name, {stored_name, path}}, output_dir) do
    stored_path = Path.join(output_dir, stored_name)

    lib_stat = File.stat!(path)

    if not copy_of?(stored_path, lib_stat) do
      partial_path = stored_path <> ".partial"
      File.cp!(path, partial_path)
      File.touch!(partial_path, lib_stat.mtime)
      File.rename!(partial_path, stored_path)
    end

    if name != stored_name do
      link = Path.join(output_dir, name)
      File.rm_rf!(link)
      File.ln_s!(stored_name, link)
    end
  end

  # A copy gets the modification time of the lib it is made from
  defp copy_of?(stored_path, %File.Stat{size: size, mtime: mtime}) do
    match?({:ok, %File.Stat{size: ^size, mtime: ^mtime}}, File.stat(stored_path))
  end

  # Maps each name the dynamic loader will look for to the lib's own name and path in the package
  defp resolve([], _lib_dir, _format, libs) do
    {:ok, libs}
  end

  defp resolve(references, lib_dir, format, libs) do
    with {:ok, read_libs} <- read_libs(references, lib_dir, format) do
      {new_libs, needed_names} = read_libs |> Enum.unzip()
      libs = new_libs |> Enum.into(libs)

      needed_names
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.reject(&is_map_key(libs, &1))
      |> Enum.filter(&(lib_dir |> Path.join(&1) |> File.exists?()))
      |> Enum.map(&{:needed, &1})
      |> resolve(lib_dir, format, libs)
    end
  end

  defp read_libs(references, lib_dir, format) do
    references
    |> Task.async_stream(&read_lib(&1, lib_dir, format), timeout: :infinity)
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {:ok, read_lib}}, {:ok, read_libs} -> {:cont, {:ok, [read_lib | read_libs]}}
      {:ok, {:error, reason}}, {:ok, _read_libs} -> {:halt, {:error, reason}}
    end)
  end

  defp read_lib({reference, file_name}, lib_dir, format) do
    path = Path.join(lib_dir, file_name)

    with {:ok, own_name, needed_names} <- read_names(path, format) do
      name = if reference == :linked and own_name != nil, do: own_name, else: file_name
      {:ok, {{name, {own_name || file_name, path}}, needed_names}}
    end
  end

  defp read_names(path, :elf) do
    with {:ok, output} <- run("objdump", ["-p", path]) do
      entries = output |> String.split("\n") |> Enum.map(&String.split/1)

      soname =
        entries
        |> Enum.find_value(fn
          ["SONAME", name] -> name
          _other -> nil
        end)

      needed =
        entries
        |> Enum.flat_map(fn
          ["NEEDED", name] -> [name]
          _other -> []
        end)

      {:ok, soname, needed}
    end
  end

  # `otool -L` prints the install name of a dylib first, then the dylibs it loads
  defp read_names(path, :mach_o) do
    with {:ok, output} <- run("otool", ["-L", path]),
         [own_name | needed_names] <- parse_otool_output(output) do
      {:ok, own_name, needed_names}
    else
      [] -> {:error, "#{path} is not a dynamic library"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_otool_output(output) do
    output
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "\t"))
    |> Enum.map(fn line ->
      line |> String.trim() |> String.split(" (") |> List.first() |> Path.basename()
    end)
    |> Enum.uniq()
  end

  defp run(tool, args) do
    with {:tool, executable} when executable != nil <- {:tool, System.find_executable(tool)},
         {output, 0} <- System.cmd(executable, args, stderr_to_stdout: true) do
      {:ok, output}
    else
      {:tool, nil} -> {:error, "`#{tool}` is not installed"}
      {output, status} -> {:error, "`#{tool}` exited with #{status}:\n#{output}"}
    end
  end
end
