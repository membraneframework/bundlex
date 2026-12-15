defmodule Bundlex.Toolchain.Common.Unix.OSDepsTest do
  use ExUnit.Case, async: false

  import Bundlex.Support.PrecompiledPackage

  alias Bundlex.Toolchain.Common.Unix.OSDeps

  @moduletag :tmp_dir

  @app :os_deps_test_app
  @url "https://example.com/package.tar.gz"
  @package Zarex.sanitize(@url)

  setup %{tmp_dir: tmp_dir} do
    build_path = Path.join(tmp_dir, "build")
    previous_build_path = System.get_env("MIX_BUILD_PATH")
    System.put_env("MIX_BUILD_PATH", build_path)

    on_exit(fn ->
      if previous_build_path,
        do: System.put_env("MIX_BUILD_PATH", previous_build_path),
        else: System.delete_env("MIX_BUILD_PATH")
    end)

    %{
      packages_dir: Path.join(build_path, "bundlex/precompiled"),
      natives_dir: Path.join(build_path, "lib/#{@app}/priv/bundlex/nif")
    }
  end

  test "links a native to the libs of a downloaded package", ctx do
    lib_dir = Path.join([ctx.packages_dir, @package, "lib"])
    build_libs(lib_dir, [foo: [:bar], bar: [], other: [], unused: []], own_names: :short)

    native =
      native(package: {:precompiled, @url, ["libfoo", "other"]}) |> OSDeps.resolve_os_deps()

    assert "-I#{Path.join([ctx.packages_dir, @package, "include"])}" in native.compiler_flags
    assert "-L#{lib_dir}" in native.linker_flags
    assert "-lfoo" in native.linker_flags
    assert "-lother" in native.linker_flags

    assert native.linker_flags
           |> Enum.any?(&(&1 =~ ~r(^-Wl,-rpath,.+/precompiled_libs/#{@package}$)))

    copied_libs = [ctx.natives_dir, "precompiled_libs", @package] |> Path.join() |> entries()

    assert copied_libs == %{
             short_name(:foo) => :file,
             short_name(:bar) => :file,
             short_name(:other) => :file
           }
  end

  test "keeps the libs that another native of the app needs", ctx do
    lib_dir = Path.join([ctx.packages_dir, @package, "lib"])
    build_libs(lib_dir, [foo: [], other: []], own_names: :short)

    native(foo: {:precompiled, @url}) |> OSDeps.resolve_os_deps()
    native(other: {:precompiled, @url}) |> OSDeps.resolve_os_deps()

    copied_libs = [ctx.natives_dir, "precompiled_libs", @package] |> Path.join() |> entries()
    assert copied_libs == %{short_name(:foo) => :file, short_name(:other) => :file}
  end

  test "removes the lib dir of the package that an older Bundlex copied to priv", ctx do
    lib_dir = Path.join([ctx.packages_dir, @package, "lib"])
    build_libs(lib_dir, [foo: [], unused: []], own_names: :short)
    File.mkdir_p!(ctx.natives_dir)
    File.cp_r!(lib_dir, Path.join(ctx.natives_dir, @package))

    native(foo: {:precompiled, @url}) |> OSDeps.resolve_os_deps()

    assert File.ls!(ctx.natives_dir) == ["precompiled_libs"]
  end

  test "removes the link to the lib dir of the package that an older Bundlex put in priv", ctx do
    lib_dir = Path.join([ctx.packages_dir, @package, "lib"])
    build_libs(lib_dir, [foo: [], unused: []], own_names: :short)
    package_libs = entries(lib_dir)
    File.mkdir_p!(ctx.natives_dir)
    File.ln_s!(lib_dir, Path.join(ctx.natives_dir, @package))

    native(foo: {:precompiled, @url}) |> OSDeps.resolve_os_deps()

    assert File.ls!(ctx.natives_dir) == ["precompiled_libs"]
    assert entries(lib_dir) == package_libs
  end

  test "tries the next provider when a lib of a package cannot be read", ctx do
    broken_url = "https://example.com/broken_package.tar.gz"
    broken_lib_dir = Path.join([ctx.packages_dir, Zarex.sanitize(broken_url), "lib"])
    File.mkdir_p!(broken_lib_dir)
    broken_lib_dir |> Path.join(link_name(:foo)) |> File.write!("not a shared lib")

    lib_dir = Path.join([ctx.packages_dir, @package, "lib"])
    build_libs(lib_dir, [foo: []], own_names: :short)

    native =
      native(foo: [{:precompiled, broken_url}, {:precompiled, @url}]) |> OSDeps.resolve_os_deps()

    assert "-L#{lib_dir}" in native.linker_flags
    refute "-L#{broken_lib_dir}" in native.linker_flags
  end

  defp native(os_deps) do
    %Bundlex.Native{name: :native, type: :native, app: @app, interface: :nif, os_deps: os_deps}
  end
end
