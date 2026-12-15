defmodule Bundlex.Toolchain.Common.Unix.PrecompiledLibs do
  @moduledoc false
  # Copies the shared libraries that a native needs at runtime out of a precompiled package

  alias Bundlex.Helper.SharedLibHelper

  @spec copy(lib_dir :: Path.t(), lib_names :: [String.t()], output_dir :: Path.t()) ::
          :ok | {:error, reason :: String.t()}
  def copy(lib_dir, lib_names, output_dir) do
    extension =
      case Bundlex.get_target() do
        %{os: "darwin" <> _rest} -> ".dylib"
        %{os: _other} -> ".so"
      end

    file_names =
      lib_names
      |> Enum.map(&"lib#{&1}#{extension}")
      |> Enum.filter(&(lib_dir |> Path.join(&1) |> File.exists?()))

    with {:ok, libs} <- SharedLibHelper.find_with_dependencies(lib_dir, file_names) do
      File.mkdir_p!(output_dir)
      libs |> Enum.each(&store(&1, output_dir))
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
end
