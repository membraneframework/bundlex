defmodule Bundlex.Toolchain.Common.Unix.PrecompiledLibsTest do
  use ExUnit.Case, async: false

  import Bundlex.Support.PrecompiledPackage
  import ExUnit.CaptureIO

  alias Bundlex.Toolchain.Common.Unix.PrecompiledLibs

  @moduletag :tmp_dir

  @build_time {{2020, 1, 1}, {0, 0, 0}}
  @another_build_time {{2021, 1, 1}, {0, 0, 0}}

  setup %{tmp_dir: tmp_dir} do
    %{
      lib_dir: Path.join(tmp_dir, "package/lib"),
      another_lib_dir: Path.join(tmp_dir, "another_package/lib"),
      output_dir: Path.join(tmp_dir, "priv/libs")
    }
  end

  describe "when the libs record the names their dependants look for" do
    test "copies the linked lib and the libs of the package it depends on", ctx do
      build_libs(ctx.lib_dir, [foo: [:bar], bar: [:baz], baz: [], unused: []], own_names: :short)

      assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)

      assert entries(ctx.output_dir) == %{
               short_name(:foo) => :file,
               short_name(:bar) => :file,
               short_name(:baz) => :file
             }
    end
  end

  describe "when the libs record other names than their dependants look for" do
    test "links the name a dependency is looked for under to the lib", ctx do
      build_libs(ctx.lib_dir, [foo: [:bar], bar: [], unused: []], own_names: :full)

      assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)

      assert entries(ctx.output_dir) == %{
               full_name(:foo) => :file,
               full_name(:bar) => :file,
               short_name(:bar) => {:link, full_name(:bar)}
             }
    end

    test "handles libs that depend on each other", ctx do
      build_libs(ctx.lib_dir, [foo: [:bar], bar: [:foo]], own_names: :full)

      assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)

      assert entries(ctx.output_dir) == %{
               full_name(:foo) => :file,
               short_name(:foo) => {:link, full_name(:foo)},
               full_name(:bar) => :file,
               short_name(:bar) => {:link, full_name(:bar)}
             }
    end

    test "adds the libs of another native to the same output dir", ctx do
      build_libs(ctx.lib_dir, [foo: [:bar], bar: [], other: [:bar]], own_names: :full)

      assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)
      assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["other", "bar"], ctx.output_dir)

      assert entries(ctx.output_dir) == %{
               full_name(:foo) => :file,
               full_name(:other) => :file,
               full_name(:bar) => :file,
               short_name(:bar) => {:link, full_name(:bar)}
             }
    end

    test "replaces a link that points to a lib that is gone", ctx do
      build_libs(ctx.lib_dir, [foo: [:bar], bar: []], own_names: :full)
      File.mkdir_p!(ctx.output_dir)
      File.ln_s!("removed", Path.join(ctx.output_dir, short_name(:bar)))

      assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)

      assert entries(ctx.output_dir)[short_name(:bar)] == {:link, full_name(:bar)}
    end
  end

  test "skips a lib name the package has no shared lib for", ctx do
    build_libs(ctx.lib_dir, [foo: []], own_names: :short)
    ctx.lib_dir |> Path.join("libstatic.a") |> File.write!("")

    assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo", "static", "missing"], ctx.output_dir)

    assert entries(ctx.output_dir) == %{short_name(:foo) => :file}
  end

  test "does not copy a lib again when the package has not changed", ctx do
    build_libs(ctx.lib_dir, [foo: []], own_names: :short)
    ctx.lib_dir |> Path.join(full_name(:foo)) |> File.touch!(@build_time)
    stored_lib = Path.join(ctx.output_dir, short_name(:foo))

    assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)
    first_copy = File.stat!(stored_lib)
    assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)

    assert File.stat!(stored_lib).inode == first_copy.inode
  end

  test "copies a lib again when its modification time has changed", ctx do
    build_libs(ctx.lib_dir, [foo: []], own_names: :short)
    ctx.lib_dir |> Path.join(full_name(:foo)) |> File.touch!(@build_time)
    stored_lib = Path.join(ctx.output_dir, short_name(:foo))

    assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)
    first_copy = File.stat!(stored_lib)
    ctx.lib_dir |> Path.join(full_name(:foo)) |> File.touch!(@another_build_time)
    assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)

    assert File.stat!(stored_lib).inode != first_copy.inode
  end

  test "replaces a lib with a build of another size and the same modification time", ctx do
    build_libs(ctx.lib_dir, [foo: []], own_names: :short)
    build_libs(ctx.another_lib_dir, [foo: [:bar], bar: []], own_names: :short)
    ctx.lib_dir |> Path.join(full_name(:foo)) |> File.touch!(@build_time)
    ctx.another_lib_dir |> Path.join(full_name(:foo)) |> File.touch!(@build_time)

    assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)
    assert :ok = PrecompiledLibs.copy(ctx.another_lib_dir, ["foo"], ctx.output_dir)

    another_build = ctx.another_lib_dir |> Path.join(full_name(:foo)) |> File.read!()
    stored_lib = ctx.output_dir |> Path.join(short_name(:foo)) |> File.read!()
    assert stored_lib == another_build
  end

  test "replaces what an interrupted copy left behind", ctx do
    build_libs(ctx.lib_dir, [foo: []], own_names: :short)
    File.mkdir_p!(ctx.output_dir)
    partial_copy = ctx.output_dir |> Path.join(short_name(:foo) <> ".partial")
    File.write!(partial_copy, "half of the lib")

    assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)

    assert entries(ctx.output_dir) == %{short_name(:foo) => :file}
    lib = ctx.lib_dir |> Path.join(full_name(:foo)) |> File.read!()
    stored_lib = ctx.output_dir |> Path.join(short_name(:foo)) |> File.read!()
    assert stored_lib == lib
  end

  describe "when the tool that reads the libs is missing" do
    test "copies all libs of the package and warns", ctx do
      build_libs(ctx.lib_dir, [foo: [], unused: []], own_names: :short)
      hide_tools(ctx.tmp_dir)

      warning =
        capture_io(:stderr, fn ->
          assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)
        end)

      assert warning =~ "is not installed"
      assert entries(ctx.output_dir) == entries(ctx.lib_dir)
    end

    test "replaces the libs copied before with the ones of another build", ctx do
      build_libs(ctx.lib_dir, [foo: []], own_names: :short)
      build_libs(ctx.another_lib_dir, [foo: [:bar], bar: []], own_names: :short)
      hide_tools(ctx.tmp_dir)

      capture_io(:stderr, fn ->
        assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)
        assert :ok = PrecompiledLibs.copy(ctx.another_lib_dir, ["foo"], ctx.output_dir)
      end)

      another_build = ctx.another_lib_dir |> Path.join(full_name(:foo)) |> File.read!()
      stored_lib = ctx.output_dir |> Path.join(full_name(:foo)) |> File.read!()
      assert stored_lib == another_build
    end
  end

  test "copies all libs of the package and warns when a lib is not a shared lib", ctx do
    build_libs(ctx.lib_dir, [bar: []], own_names: :short)
    ctx.lib_dir |> Path.join(link_name(:foo)) |> File.write!("not a shared lib")

    warning =
      capture_io(:stderr, fn ->
        assert :ok = PrecompiledLibs.copy(ctx.lib_dir, ["foo"], ctx.output_dir)
      end)

    assert warning =~ "Copying all of them"
    assert entries(ctx.output_dir) == entries(ctx.lib_dir)
  end

  defp hide_tools(dir_without_tools) do
    path = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)
    System.put_env("PATH", dir_without_tools)
  end
end
