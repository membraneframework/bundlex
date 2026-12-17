defmodule Bundlex.Support.PrecompiledPackage do
  @moduledoc false

  import ExUnit.Assertions

  @macos? match?({:unix, :darwin}, :os.type())

  @spec full_name(atom) :: String.t()
  def full_name(lib), do: if(@macos?, do: "lib#{lib}.1.2.3.dylib", else: "lib#{lib}.so.1.2.3")

  @spec short_name(atom) :: String.t()
  def short_name(lib), do: if(@macos?, do: "lib#{lib}.1.dylib", else: "lib#{lib}.so.1")

  @spec link_name(atom) :: String.t()
  def link_name(lib), do: if(@macos?, do: "lib#{lib}.dylib", else: "lib#{lib}.so")

  @spec build_libs(Path.t(), keyword([atom]),
          own_names: :short | :full,
          compiler_flags: [String.t()]
        ) :: :ok
  def build_libs(lib_dir, libs, opts) do
    own_names = Keyword.fetch!(opts, :own_names)
    compiler_flags = Keyword.get(opts, :compiler_flags, [])
    stubs_dir = lib_dir |> Path.dirname() |> Path.join("stubs")
    File.mkdir_p!(stubs_dir)
    File.mkdir_p!(lib_dir)

    # Linking against stubs lets the libs depend on each other
    libs
    |> Enum.each(fn {lib, _deps} ->
      source = Path.join(stubs_dir, "#{lib}_stub.c")
      File.write!(source, "void #{lib}(void) {}\n")
      compile!(source, Path.join(stubs_dir, link_name(lib)), short_name(lib), compiler_flags)
    end)

    libs
    |> Enum.each(fn {lib, deps} ->
      own_name = if own_names == :full, do: full_name(lib), else: short_name(lib)
      source = Path.join(stubs_dir, "#{lib}.c")
      calls = deps |> Enum.map_join(&call/1)
      File.write!(source, "void #{lib}(void) {}\n" <> calls)

      dep_flags = deps |> Enum.map(&"-l#{&1}")
      flags = compiler_flags ++ ["-L#{stubs_dir}" | dep_flags]
      compile!(source, Path.join(lib_dir, full_name(lib)), own_name, flags)
      lib |> full_name() |> File.ln_s!(Path.join(lib_dir, short_name(lib)))
      lib |> full_name() |> File.ln_s!(Path.join(lib_dir, link_name(lib)))
    end)
  end

  @spec compile_lib!(Path.t(), Path.t(), [String.t()]) :: :ok
  def compile_lib!(source, output, flags) do
    type_flags = if @macos?, do: ["-dynamiclib"], else: ["-shared", "-fPIC"]
    cc!(type_flags ++ ["-o", output, source] ++ flags)
  end

  @spec cc!([String.t()]) :: :ok
  def cc!(args) do
    assert {_output, 0} = System.cmd("cc", args, stderr_to_stdout: true)
    :ok
  end

  @spec build_downloaded(Path.t(), String.t(), String.t(), keyword([atom]),
          own_names: :short | :full
        ) :: Path.t()
  def build_downloaded(packages_dir, url, fingerprint, libs, opts \\ [own_names: :short]) do
    package_dir = Path.join(packages_dir, Zarex.sanitize(url))
    package_dir |> Path.join("lib") |> build_libs(libs, opts)
    package_dir |> Path.join(".fingerprint") |> File.write!(fingerprint)
    package_dir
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

  defp compile!(source, output, own_name, flags) do
    own_name_flags =
      if @macos?,
        do: ["-install_name", "@rpath/#{own_name}"],
        else: ["-Wl,-soname,#{own_name}"]

    compile_lib!(source, output, own_name_flags ++ flags)
  end
end
