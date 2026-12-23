defmodule Bundlex.Toolchain.Common.Unix.OSDepsTest do
  use ExUnit.Case, async: false

  import Bundlex.Support.PrecompiledPackage
  import ExUnit.CaptureIO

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
    package_dir = downloaded_package(ctx, @url, @fingerprint, foo: [], other: [])

    [native] = [native(package: {:precompiled, @url, ["libfoo", "other"]})] |> resolve_and_sync()

    assert "-I#{Path.join(package_dir, "include")}" in native.compiler_flags
    assert "-L#{Path.join(package_dir, "lib")}" in native.linker_flags
    assert "-lfoo" in native.linker_flags
    assert "-lother" in native.linker_flags

    assert native.linker_flags
           |> Enum.any?(&(&1 =~ ~r(^-Wl,-rpath,.+/precompiled_libs/#{@fingerprint}$)))
  end

  describe "the libs stored in the priv of the app" do
    test "are the libs given to the provider and the libs they depend on", ctx do
      downloaded_package(ctx, @url, @fingerprint, foo: [:bar], bar: [], other: [], unused: [])

      [native(package: {:precompiled, @url, ["foo", "other"]})] |> resolve_and_sync()

      assert stored_libs(ctx) == %{
               @fingerprint => %{
                 short_name(:foo) => :file,
                 short_name(:bar) => :file,
                 short_name(:other) => :file
               }
             }
    end

    test "are the libs of all natives of the app", ctx do
      downloaded_package(ctx, @url, @fingerprint, foo: [], other: [])

      [native(foo: {:precompiled, @url}), native(other: {:precompiled, @url})]
      |> resolve_and_sync()

      assert stored_libs(ctx) == %{
               @fingerprint => %{short_name(:foo) => :file, short_name(:other) => :file}
             }
    end

    test "have a link for a name that a lib is looked for under but does not record", ctx do
      downloaded_package(ctx, @url, @fingerprint, [foo: [:bar], bar: []], own_names: :full)

      [native(foo: {:precompiled, @url})] |> resolve_and_sync()

      assert stored_libs(ctx) == %{
               @fingerprint => %{
                 full_name(:foo) => :file,
                 full_name(:bar) => :file,
                 short_name(:bar) => {:link, full_name(:bar)}
               }
             }
    end

    test "do not include a lib that the package has no shared lib for", ctx do
      package_dir = downloaded_package(ctx, @url, @fingerprint, foo: [])
      [package_dir, "lib", "libstatic.a"] |> Path.join() |> File.write!("")

      [native(package: {:precompiled, @url, ["foo", "static", "missing"]})]
      |> resolve_and_sync()

      assert stored_libs(ctx) == %{@fingerprint => %{short_name(:foo) => :file}}
    end

    test "are all libs of the package when one of them cannot be read", ctx do
      package_dir = downloaded_package(ctx, @url, @fingerprint, foo: [], other: [])
      linker_script = Path.join([package_dir, "lib", link_name(:foo)])
      File.rm!(linker_script)
      File.write!(linker_script, "INPUT(#{short_name(:foo)})")

      warning =
        capture_io(:stderr, fn -> [native(foo: {:precompiled, @url})] |> resolve_and_sync() end)

      assert warning =~ "#{linker_script} is not an ELF or a Mach-O file"
      assert warning =~ "Copying all libs of the package"

      assert stored_libs(ctx) == %{
               @fingerprint => %{
                 link_name(:foo) => :file,
                 short_name(:foo) => {:link, full_name(:foo)},
                 full_name(:foo) => :file,
                 link_name(:other) => {:link, full_name(:other)},
                 short_name(:other) => {:link, full_name(:other)},
                 full_name(:other) => :file
               }
             }
    end

    test "are not copied again when they are already there", ctx do
      downloaded_package(ctx, @url, @fingerprint, foo: [])

      stored_lib =
        Path.join([ctx.natives_dir, "precompiled_libs", @fingerprint, short_name(:foo)])

      [native(foo: {:precompiled, @url})] |> resolve_and_sync()
      first_copy = File.stat!(stored_lib)
      [native(foo: {:precompiled, @url})] |> resolve_and_sync()

      assert File.stat!(stored_lib).inode == first_copy.inode
    end
  end

  describe "removes from the priv of the app" do
    test "a lib that no native needs any more", ctx do
      downloaded_package(ctx, @url, @fingerprint, foo: [:bar], bar: [], other: [])
      [native(package: {:precompiled, @url, ["foo", "other"]})] |> resolve_and_sync()

      [native(package: {:precompiled, @url, ["other"]})] |> resolve_and_sync()

      assert stored_libs(ctx) == %{@fingerprint => %{short_name(:other) => :file}}
    end

    test "the libs of a package that no native uses any more", ctx do
      another_url = "https://example.com/another_package.tar.gz"
      downloaded_package(ctx, @url, @fingerprint, foo: [])
      downloaded_package(ctx, another_url, @another_fingerprint, other: [])
      [native(foo: {:precompiled, @url})] |> resolve_and_sync()

      [native(other: {:precompiled, another_url})] |> resolve_and_sync()

      assert stored_libs(ctx) == %{@another_fingerprint => %{short_name(:other) => :file}}
    end

    test "the libs of a native of another interface that no longer uses a package", ctx do
      downloaded_package(ctx, @url, @fingerprint, foo: [])
      nif = native(foo: {:precompiled, @url})
      cnode = %{nif | interface: :cnode}
      cnode_libs_dir = Path.join(ctx.natives_dir, "../cnode/precompiled_libs")
      [nif, cnode] |> resolve_and_sync()
      assert File.ls!(cnode_libs_dir) == [@fingerprint]

      [nif, %{cnode | os_deps: []}] |> resolve_and_sync()

      refute File.exists?(cnode_libs_dir)
      assert stored_libs(ctx) == %{@fingerprint => %{short_name(:foo) => :file}}
    end

    test "the libs of a build of a package that was replaced by another build", ctx do
      package_dir = downloaded_package(ctx, @url, @fingerprint, foo: [])
      [native(foo: {:precompiled, @url})] |> resolve_and_sync()

      File.rm_rf!(package_dir)
      downloaded_package(ctx, @url, @another_fingerprint, foo: [:bar], bar: [])
      [native] = [native(foo: {:precompiled, @url})] |> resolve_and_sync()

      assert native.linker_flags
             |> Enum.any?(&(&1 =~ ~r(^-Wl,-rpath,.+/precompiled_libs/#{@another_fingerprint}$)))

      assert stored_libs(ctx) == %{
               @another_fingerprint => %{short_name(:foo) => :file, short_name(:bar) => :file}
             }
    end

    test "all precompiled libs when no native uses a precompiled package any more", ctx do
      downloaded_package(ctx, @url, @fingerprint, foo: [])
      [native(foo: {:precompiled, @url})] |> resolve_and_sync()
      compiled_native = Path.join(ctx.natives_dir, "native.so")
      File.write!(compiled_native, "")

      [native([])] |> resolve_and_sync()

      assert File.ls!(ctx.natives_dir) == ["native.so"]
    end

    test "what an interrupted copy of a lib left behind", ctx do
      downloaded_package(ctx, @url, @fingerprint, foo: [])
      libs_dir = Path.join([ctx.natives_dir, "precompiled_libs", @fingerprint])
      File.mkdir_p!(libs_dir)
      libs_dir |> Path.join(short_name(:foo) <> ".partial") |> File.write!("half of the lib")

      [native(foo: {:precompiled, @url})] |> resolve_and_sync()

      assert stored_libs(ctx) == %{@fingerprint => %{short_name(:foo) => :file}}
    end

    test "a link that points to a lib that is gone", ctx do
      downloaded_package(ctx, @url, @fingerprint, [foo: [:bar], bar: []], own_names: :full)
      libs_dir = Path.join([ctx.natives_dir, "precompiled_libs", @fingerprint])
      File.mkdir_p!(libs_dir)
      File.ln_s!("removed", Path.join(libs_dir, short_name(:bar)))

      [native(foo: {:precompiled, @url})] |> resolve_and_sync()

      assert stored_libs(ctx)[@fingerprint][short_name(:bar)] == {:link, full_name(:bar)}
    end

    test "the lib dir of the package that an older Bundlex copied there", ctx do
      package_dir = downloaded_package(ctx, @url, @fingerprint, foo: [], unused: [])
      File.mkdir_p!(ctx.natives_dir)
      package_dir |> Path.join("lib") |> File.cp_r!(Path.join(ctx.natives_dir, @package))

      [native(foo: {:precompiled, @url})] |> resolve_and_sync()

      assert File.ls!(ctx.natives_dir) == ["precompiled_libs"]
    end

    test "the link to the lib dir of the package that an older Bundlex put there", ctx do
      package_dir = downloaded_package(ctx, @url, @fingerprint, foo: [], unused: [])
      lib_dir = Path.join(package_dir, "lib")
      package_libs = entries(lib_dir)
      File.mkdir_p!(ctx.natives_dir)
      File.ln_s!(lib_dir, Path.join(ctx.natives_dir, @package))

      [native(foo: {:precompiled, @url})] |> resolve_and_sync()

      assert File.ls!(ctx.natives_dir) == ["precompiled_libs"]
      assert entries(lib_dir) == package_libs
    end

    test "what an older Bundlex left of packages that are not used any more", ctx do
      old_copy = Path.join(ctx.natives_dir, "httpsexample.comold_copy.tar.gz")
      old_link = Path.join(ctx.natives_dir, "httpsexample.comold_link.tar.gz")
      native_file = Path.join(ctx.natives_dir, "http_parser.so")
      File.mkdir_p!(old_copy)
      old_copy |> Path.join("libfoo.so") |> File.write!("")
      File.ln_s!("/not/existing/precompiled/package/lib", old_link)
      File.write!(native_file, "")

      [native([])] |> resolve_and_sync()

      assert File.ls!(ctx.natives_dir) == ["http_parser.so"]
    end
  end

  defp downloaded_package(ctx, url, fingerprint, libs, opts \\ [own_names: :short]) do
    build_downloaded(ctx.packages_dir, url, fingerprint, libs, opts)
  end

  defp resolve_and_sync(natives) do
    {natives, precompiled_libs} = natives |> Enum.map(&OSDeps.resolve_os_deps/1) |> Enum.unzip()
    OSDeps.Precompiled.sync_libs(@app, precompiled_libs)
    natives
  end

  defp stored_libs(ctx) do
    libs_dir = Path.join(ctx.natives_dir, "precompiled_libs")

    libs_dir
    |> File.ls!()
    |> Map.new(&{&1, libs_dir |> Path.join(&1) |> entries()})
  end

  defp native(os_deps) do
    %Bundlex.Native{name: :native, type: :native, app: @app, interface: :nif, os_deps: os_deps}
  end
end
