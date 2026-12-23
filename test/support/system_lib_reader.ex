defmodule Bundlex.Support.SystemLibReader do
  @moduledoc false

  alias Bundlex.Helper.SharedLibHelper

  @macos? match?({:unix, :darwin}, :os.type())

  @spec read_names(Path.t()) :: {:ok, SharedLibHelper.names()} | :error
  if @macos? do
    def read_names(path) do
      with {:ok, own_names} <- run(["-arch", "all", "-D", path]),
           {:ok, loaded_names} <- run(["-arch", "all", "-L", path]) do
        own_name =
          own_names |> Enum.reject(&String.ends_with?(&1, ":")) |> List.first() |> base_name()

        lib_line? = &String.starts_with?(&1, "\t")

        # If the lib has a name, otool lists it first for each architecture
        needed_names =
          ["" | loaded_names]
          |> Enum.zip(loaded_names)
          |> Enum.filter(fn {_previous_line, line} -> lib_line?.(line) end)
          |> Enum.reject(fn {previous_line, _line} ->
            own_name != nil and not lib_line?.(previous_line)
          end)
          |> Enum.map(fn {_previous_line, line} ->
            line |> String.split(" (compatibility") |> List.first() |> base_name()
          end)
          |> Enum.uniq()

        {:ok, {own_name, needed_names}}
      end
    end
  else
    def read_names(path) do
      with {:ok, lines} <- run(["-W", "-d", path]),
           true <- lines |> Enum.any?(&(&1 =~ "Dynamic section")) do
        own_name = lines |> names_tagged("(SONAME)") |> List.first()
        {:ok, {own_name, names_tagged(lines, "(NEEDED)")}}
      else
        _no_dynamic_section -> :error
      end
    end

    defp names_tagged(lines, tag) do
      lines
      |> Enum.filter(&(&1 =~ tag))
      |> Enum.map(fn line ->
        [_tag, name] = line |> String.trim_trailing("]") |> String.split("[", parts: 2)
        base_name(name)
      end)
    end
  end

  defp run(args) do
    tool = if @macos?, do: "otool", else: "readelf"
    {output, status} = System.cmd(tool, args, env: [{"LC_ALL", "C"}], stderr_to_stdout: true)

    # otool exits with 0 also when it cannot read a file
    if status == 0 and not (output =~ "is not an object file"),
      do: {:ok, String.split(output, "\n", trim: true)},
      else: :error
  end

  defp base_name(nil), do: nil
  defp base_name(path), do: path |> String.trim() |> Path.basename()
end
