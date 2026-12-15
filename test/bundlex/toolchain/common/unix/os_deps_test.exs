defmodule Bundlex.Toolchain.Common.Unix.OSDepsTest do
  use ExUnit.Case, async: false

  import Bundlex.Support.PrecompiledPackage

  alias Bundlex.Toolchain.Common.Unix.OSDeps

  @moduletag :tmp_dir

  @app :os_deps_test_app
  @url "https://example.com/package.tar.gz"
  @package Zarex.sanitize(@url)
  @fingerprint "0123456789abcdef0123456789abcdef"
  @another_fingerprint "fedcba9876543210fedcba9876543210"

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
    package_dir =
      downloaded_package(ctx, @url, @fingerprint, foo: [:bar], bar: [], other: [], unused: [])

    native =
      native(package: {:precompiled, @url, ["libfoo", "other"]}) |> OSDeps.resolve_os_deps()

    assert "-I#{Path.join(package_dir, "include")}" in native.compiler_flags
    assert "-L#{Path.join(package_dir, "lib")}" in native.linker_flags
    assert "-lfoo" in native.linker_flags
    assert "-lother" in native.linker_flags

    assert native.linker_flags
           |> Enum.any?(&(&1 =~ ~r(^-Wl,-rpath,.+/precompiled_libs/#{@fingerprint}$)))

    assert copied_libs(ctx, @fingerprint) == %{
             short_name(:foo) => :file,
             short_name(:bar) => :file,
             short_name(:other) => :file
           }
  end

  test "keeps the libs that another native of the app needs", ctx do
    downloaded_package(ctx, @url, @fingerprint, foo: [], other: [])

    native(foo: {:precompiled, @url}) |> OSDeps.resolve_os_deps()
    native(other: {:precompiled, @url}) |> OSDeps.resolve_os_deps()

    assert copied_libs(ctx, @fingerprint) == %{
             short_name(:foo) => :file,
             short_name(:other) => :file
           }
  end

  test "copies the libs of another build of a package to a directory of their own", ctx do
    package_dir = downloaded_package(ctx, @url, @fingerprint, foo: [])
    native(foo: {:precompiled, @url}) |> OSDeps.resolve_os_deps()

    File.rm_rf!(package_dir)
    downloaded_package(ctx, @url, @another_fingerprint, foo: [:bar], bar: [])
    native = native(foo: {:precompiled, @url}) |> OSDeps.resolve_os_deps()

    assert native.linker_flags
           |> Enum.any?(&(&1 =~ ~r(^-Wl,-rpath,.+/precompiled_libs/#{@another_fingerprint}$)))

    assert copied_libs(ctx, @another_fingerprint) == %{
             short_name(:foo) => :file,
             short_name(:bar) => :file
           }
  end

  test "removes the lib dir of the package that an older Bundlex copied to priv", ctx do
    package_dir = downloaded_package(ctx, @url, @fingerprint, foo: [], unused: [])
    File.mkdir_p!(ctx.natives_dir)
    package_dir |> Path.join("lib") |> File.cp_r!(Path.join(ctx.natives_dir, @package))

    native(foo: {:precompiled, @url}) |> OSDeps.resolve_os_deps()

    assert File.ls!(ctx.natives_dir) == ["precompiled_libs"]
  end

  test "removes the link to the lib dir of the package that an older Bundlex put in priv", ctx do
    package_dir = downloaded_package(ctx, @url, @fingerprint, foo: [], unused: [])
    lib_dir = Path.join(package_dir, "lib")
    package_libs = entries(lib_dir)
    File.mkdir_p!(ctx.natives_dir)
    File.ln_s!(lib_dir, Path.join(ctx.natives_dir, @package))

    native(foo: {:precompiled, @url}) |> OSDeps.resolve_os_deps()

    assert File.ls!(ctx.natives_dir) == ["precompiled_libs"]
    assert entries(lib_dir) == package_libs
  end

  test "tries the next provider when a lib of a package cannot be read", ctx do
    broken_url = "https://example.com/broken_package.tar.gz"
    broken_package_dir = downloaded_package(ctx, broken_url, @another_fingerprint, [])
    broken_lib_dir = Path.join(broken_package_dir, "lib")
    broken_lib_dir |> Path.join(link_name(:foo)) |> File.write!("not a shared lib")

    package_dir = downloaded_package(ctx, @url, @fingerprint, foo: [])

    native =
      native(foo: [{:precompiled, broken_url}, {:precompiled, @url}]) |> OSDeps.resolve_os_deps()

    assert "-L#{Path.join(package_dir, "lib")}" in native.linker_flags
    refute "-L#{broken_lib_dir}" in native.linker_flags
  end

  defp downloaded_package(ctx, url, fingerprint, libs) do
    package_dir = Path.join(ctx.packages_dir, Zarex.sanitize(url))
    package_dir |> Path.join("lib") |> build_libs(libs, own_names: :short)
    package_dir |> Path.join(".fingerprint") |> File.write!(fingerprint)
    package_dir
  end

  defp copied_libs(ctx, fingerprint) do
    [ctx.natives_dir, "precompiled_libs", fingerprint] |> Path.join() |> entries()
  end

  defp native(os_deps) do
    %Bundlex.Native{name: :native, type: :native, app: @app, interface: :nif, os_deps: os_deps}
  end
end
