defmodule Bundlex.NativeTest do
  use ExUnit.Case, async: false

  import Bundlex.Support.PrecompiledPackage

  alias Bundlex.{Native, Platform, Project}

  @moduletag :tmp_dir

  @app :native_test_app
  @url "https://example.com/package.tar.gz"
  @fingerprint "0123456789abcdef0123456789abcdef"

  setup %{tmp_dir: tmp_dir} do
    build_path = Path.join(tmp_dir, "build")
    previous_build_path = System.get_env("MIX_BUILD_PATH")
    System.put_env("MIX_BUILD_PATH", build_path)

    on_exit(fn ->
      if previous_build_path,
        do: System.put_env("MIX_BUILD_PATH", previous_build_path),
        else: System.delete_env("MIX_BUILD_PATH")
    end)

    build_path
    |> Path.join("bundlex/precompiled")
    |> build_downloaded(@url, @fingerprint, foo: [], other: [])

    %{
      build_path: build_path,
      libs_dir: Path.join(build_path, "lib/#{@app}/priv/bundlex/nif/precompiled_libs")
    }
  end

  test "stores the precompiled libs that the natives of a project need", ctx do
    project =
      project(
        natives: [
          first: [sources: ["first.c"], interface: :nif, os_deps: [foo: {:precompiled, @url}]],
          second: [sources: ["second.c"], interface: :nif, os_deps: [other: {:precompiled, @url}]]
        ]
      )

    assert {:ok, _commands} = Native.resolve_natives(project, Platform.get_target!())

    assert ctx.libs_dir |> Path.join(@fingerprint) |> entries() == %{
             short_name(:foo) => :file,
             short_name(:other) => :file
           }
  end

  test "does not store precompiled libs for a static lib", ctx do
    lib = [sources: ["lib.c"], os_deps: [foo: {:precompiled, @url}]]

    assert {:ok, _commands} =
             Native.resolve_natives(project(libs: [lib: lib]), Platform.get_target!())

    assert ctx.build_path |> Path.join("lib/**/precompiled_libs") |> Path.wildcard() == []
  end

  test "removes the precompiled libs of a project that has no natives any more", ctx do
    native = [sources: ["native.c"], interface: :nif, os_deps: [foo: {:precompiled, @url}]]

    assert {:ok, _commands} =
             Native.resolve_natives(project(natives: [native: native]), Platform.get_target!())

    assert {:ok, []} = Native.resolve_natives(project(natives: []), Platform.get_target!())

    refute File.exists?(ctx.libs_dir)
  end

  defp project(config) do
    %Project{app: @app, config: config, src_path: "c_src", module: __MODULE__}
  end
end
