defmodule Bundlex.Support.PrecompiledPackage do
  @moduledoc false
  # Builds the `lib` dir of a precompiled package out of small shared libs.
  #
  # Each lib is laid out the way packages ship it: a file named with the full version
  # and symlinks to it under a short name and under the name the linker looks for.

  import ExUnit.Assertions

  @macos? match?({:unix, :darwin}, :os.type())

  @spec full_name(atom) :: String.t()
  def full_name(lib), do: if(@macos?, do: "lib#{lib}.1.2.3.dylib", else: "lib#{lib}.so.1.2.3")

  @spec short_name(atom) :: String.t()
  def short_name(lib), do: if(@macos?, do: "lib#{lib}.1.dylib", else: "lib#{lib}.so.1")

  @spec link_name(atom) :: String.t()
  def link_name(lib), do: if(@macos?, do: "lib#{lib}.dylib", else: "lib#{lib}.so")

  # `libs` maps each lib to the libs it depends on. A lib records its dependencies under
  # their short names and itself under its short or its full name.
  @spec build_libs(Path.t(), keyword([atom]), own_names: :short | :full) :: :ok
  def build_libs(lib_dir, libs, own_names: own_names) do
    stubs_dir = lib_dir |> Path.dirname() |> Path.join("stubs")
    File.mkdir_p!(stubs_dir)
    File.mkdir_p!(lib_dir)

    # The libs are linked against stubs that have no dependencies and record their short
    # names. This makes the libs record these names and lets them depend on each other.
    libs
    |> Enum.each(fn {lib, _deps} ->
      source = Path.join(stubs_dir, "#{lib}_stub.c")
      File.write!(source, "void #{lib}(void) {}\n")
      compile!(source, Path.join(stubs_dir, link_name(lib)), short_name(lib), [])
    end)

    libs
    |> Enum.each(fn {lib, deps} ->
      own_name = if own_names == :full, do: full_name(lib), else: short_name(lib)
      source = Path.join(stubs_dir, "#{lib}.c")
      calls = deps |> Enum.map_join(&call/1)
      File.write!(source, "void #{lib}(void) {}\n" <> calls)

      dep_flags = deps |> Enum.map(&"-l#{&1}")
      link_flags = ["-L#{stubs_dir}" | dep_flags]
      compile!(source, Path.join(lib_dir, full_name(lib)), own_name, link_flags)
      lib |> full_name() |> File.ln_s!(Path.join(lib_dir, short_name(lib)))
      lib |> full_name() |> File.ln_s!(Path.join(lib_dir, link_name(lib)))
    end)
  end

  @spec entries(Path.t()) :: %{String.t() => :file | {:link, String.t()}}
  def entries(dir) do
    dir
    |> File.ls!()
    |> Map.new(fn name ->
      dir
      |> Path.join(name)
      |> File.read_link()
      |> case do
        {:ok, target} -> {name, {:link, target}}
        {:error, _reason} -> {name, :file}
      end
    end)
  end

  defp call(dep), do: "void #{dep}(void); void call_#{dep}(void) { #{dep}(); }\n"

  defp compile!(source, output, own_name, link_flags) do
    flags =
      if @macos? do
        ["-dynamiclib", "-install_name", "@rpath/#{own_name}"]
      else
        ["-shared", "-fPIC", "-Wl,-soname,#{own_name}"]
      end

    args = flags ++ ["-o", output, source] ++ link_flags
    assert {_output, 0} = System.cmd("cc", args, stderr_to_stdout: true)
  end
end
