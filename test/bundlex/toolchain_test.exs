defmodule Bundlex.ToolchainTest do
  use ExUnit.Case, async: false

  alias Bundlex.Toolchain

  @build_path_variables ["MIX_BUILD_PATH", "MIX_BUILD_ROOT"]

  describe "bundlex_shared_path/0" do
    setup do
      variables = System.get_env() |> Map.take(@build_path_variables)
      @build_path_variables |> Enum.each(&System.delete_env/1)

      on_exit(fn ->
        @build_path_variables |> Enum.each(&System.delete_env/1)
        System.put_env(variables)
      end)
    end

    test "is next to the build paths of the environments" do
      assert Toolchain.bundlex_shared_path() == Path.expand("_build/bundlex")
    end

    @tag :tmp_dir
    test "is in the build path when it is set with MIX_BUILD_PATH", %{tmp_dir: tmp_dir} do
      System.put_env("MIX_BUILD_PATH", tmp_dir)

      assert Toolchain.bundlex_shared_path() == Path.join(tmp_dir, "bundlex")
    end
  end
end
