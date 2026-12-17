defmodule Bundlex.Helper.SharedLibHelperTest do
  use ExUnit.Case, async: true

  import Bundlex.Support.PrecompiledPackage

  alias Bundlex.Helper.SharedLibHelper
  alias Bundlex.Support.SystemLibReader

  @moduletag :tmp_dir

  @macos? match?({:unix, :darwin}, :os.type())

  architecture = :system_architecture |> :erlang.system_info() |> List.to_string()

  @lib_kinds (cond do
                @macos? ->
                  [
                    {"arm64 Mach-O", ["-arch", "arm64"]},
                    {"x86_64 Mach-O", ["-arch", "x86_64"]},
                    {"universal Mach-O", ["-arch", "arm64", "-arch", "x86_64"]}
                  ]

                architecture =~ "x86_64" ->
                  [{"64-bit ELF", []}, {"32-bit ELF", ["-m32", "-nostdlib"]}]

                architecture =~ "aarch64" ->
                  [{"64-bit ELF", []}, {"big-endian ELF", ["-mbig-endian", "-nostdlib"]}]

                true ->
                  [{"native", []}]
              end)

  setup %{tmp_dir: tmp_dir} do
    source = Path.join(tmp_dir, "empty.c")
    File.write!(source, "void empty(void) {}\n")

    %{
      lib_dir: Path.join(tmp_dir, "lib"),
      lib: Path.join(tmp_dir, "lib_under_test"),
      source: source
    }
  end

  describe "read_names/1 reads" do
    for {kind, flags} <- @lib_kinds do
      test "a #{kind} lib", ctx do
        build_libs(ctx.lib_dir, [foo: [:bar, :baz], bar: [], baz: []],
          own_names: :short,
          compiler_flags: unquote(flags)
        )

        lib = Path.join(ctx.lib_dir, full_name(:foo))

        assert {:ok, {own_name, needed_names}} = SharedLibHelper.read_names(lib)
        assert own_name == short_name(:foo)
        assert short_name(:bar) in needed_names
        assert short_name(:baz) in needed_names
        assert_same_as_system_tool(lib)
      end
    end

    test "a lib that is stripped", ctx do
      build_libs(ctx.lib_dir, [foo: [:bar], bar: []], own_names: :short)
      lib = Path.join(ctx.lib_dir, full_name(:foo))
      strip_flags = if @macos?, do: ["-x"], else: []
      assert {_output, 0} = System.cmd("strip", strip_flags ++ [lib], stderr_to_stdout: true)

      assert {:ok, {own_name, needed_names}} = SharedLibHelper.read_names(lib)
      assert own_name == short_name(:foo)
      assert short_name(:bar) in needed_names
      assert_same_as_system_tool(lib)
    end

    test "a lib with a long name", ctx do
      name = "lib#{String.duplicate("long", 50)}.so"
      flag = if @macos?, do: "-install_name", else: "-soname"
      compile_lib!(ctx.source, ctx.lib, ["-Wl,#{flag},#{name}"])

      assert {:ok, {^name, _needed_names}} = SharedLibHelper.read_names(ctx.lib)
      assert_same_as_system_tool(ctx.lib)
    end

    test "a program, which has no name of its own", ctx do
      build_libs(ctx.lib_dir, [foo: []], own_names: :short)
      source = Path.join(ctx.tmp_dir, "program.c")
      File.write!(source, "void foo(void); int main(void) { foo(); return 0; }\n")
      cc!(["-o", ctx.lib, source, "-L#{ctx.lib_dir}", "-lfoo"])

      assert {:ok, {nil, needed_names}} = SharedLibHelper.read_names(ctx.lib)
      assert short_name(:foo) in needed_names
      assert_same_as_system_tool(ctx.lib)
    end

    test "a lib that is linked by a path, without the directories", ctx do
      dep_path = Path.join(ctx.tmp_dir, "libdep.so")
      dep_flags = if @macos?, do: ["-install_name", dep_path], else: []
      compile_lib!(ctx.source, dep_path, dep_flags)
      source = Path.join(ctx.tmp_dir, "caller.c")
      File.write!(source, "void empty(void); void caller(void) { empty(); }\n")
      compile_lib!(source, ctx.lib, [dep_path])

      assert {:ok, {_own_name, needed_names}} = SharedLibHelper.read_names(ctx.lib)
      assert "libdep.so" in needed_names
      assert_same_as_system_tool(ctx.lib)
    end

    if not @macos? do
      test "a lib with the strings in a segment of its own", ctx do
        build_libs(ctx.lib_dir, [foo: []], own_names: :short)
        linker_script = Path.join(ctx.tmp_dir, "separate_strings.ld")

        File.write!(linker_script, """
        PHDRS { text PT_LOAD FILEHDR PHDRS; strings PT_LOAD; dynamic PT_DYNAMIC; }
        SECTIONS {
          . = SIZEOF_HEADERS;
          .dynsym : { *(.dynsym) } :text
          .hash : { *(.hash) } :text
          .gnu.hash : { *(.gnu.hash) } :text
          .text : { *(.text*) } :text
          . = 0x800000;
          .dynstr : { *(.dynstr) } :strings
          .dynamic : { *(.dynamic) } :strings :dynamic
          .got : { *(.got .got.plt) } :strings
          /DISCARD/ : { *(.eh_frame* .note* .comment) }
        }
        """)

        flags = ["-nostdlib", "-T", linker_script, "-Wl,-soname,libcaller.so.1"]

        compile_lib!(
          ctx.source,
          ctx.lib,
          flags ++ ["-L#{ctx.lib_dir}", "-Wl,--no-as-needed", "-lfoo"]
        )

        assert SharedLibHelper.read_names(ctx.lib) ==
                 {:ok, {"libcaller.so.1", [short_name(:foo)]}}

        assert_same_as_system_tool(ctx.lib)
      end
    end

    if @macos? do
      for kind <- ["weak", "reexport", "upward"] do
        test "a lib with a dependency linked with -#{kind}-l", ctx do
          build_libs(ctx.lib_dir, [foo: []], own_names: :short)
          flags = ["-L#{ctx.lib_dir}", "-Wl,-#{unquote(kind)}-lfoo"]
          compile_lib!(ctx.source, ctx.lib, flags)

          assert {:ok, {_own_name, needed_names}} = SharedLibHelper.read_names(ctx.lib)
          assert short_name(:foo) in needed_names
          assert_same_as_system_tool(ctx.lib)
        end
      end

      test "a universal lib whose architectures have different dependencies", ctx do
        arm_dir = Path.join(ctx.tmp_dir, "arm/lib")
        intel_dir = Path.join(ctx.tmp_dir, "intel/lib")
        arm_flags = ["-arch", "arm64"]
        intel_flags = ["-arch", "x86_64"]
        build_libs(arm_dir, [foo: [:bar], bar: []], own_names: :short, compiler_flags: arm_flags)

        build_libs(intel_dir, [foo: [:baz], baz: []],
          own_names: :short,
          compiler_flags: intel_flags
        )

        slices = [arm_dir, intel_dir] |> Enum.map(&Path.join(&1, full_name(:foo)))
        assert {_output, 0} = System.cmd("lipo", ["-create", "-output", ctx.lib | slices])

        assert {:ok, {_own_name, needed_names}} = SharedLibHelper.read_names(ctx.lib)
        assert short_name(:bar) in needed_names
        assert short_name(:baz) in needed_names
        assert_same_as_system_tool(ctx.lib)
      end
    end

    @tag timeout: :timer.minutes(5)
    test "the libs installed on this system" do
      libs = installed_libs()
      assert libs != []

      libs
      |> Task.async_stream(&assert_same_as_system_tool/1, timeout: :infinity, ordered: false)
      |> Stream.run()
    end
  end

  describe "read_names/1 returns an error for" do
    test "a file that is not a lib", ctx do
      assert {:error, reason} = SharedLibHelper.read_names(ctx.source)
      assert reason =~ "is not an ELF or a Mach-O file"
    end

    test "a static lib", ctx do
      object = Path.join(ctx.tmp_dir, "empty.o")
      static_lib = Path.join(ctx.tmp_dir, "libempty.a")
      cc!(["-c", "-o", object, ctx.source])
      assert {_output, 0} = System.cmd("ar", ["rcs", static_lib, object], stderr_to_stdout: true)

      assert {:error, reason} = SharedLibHelper.read_names(static_lib)
      assert reason =~ "is not an ELF or a Mach-O file"
    end

    test "a file that does not exist", ctx do
      assert {:error, reason} = SharedLibHelper.read_names(ctx.lib)
      assert reason =~ "cannot be opened"
    end
  end

  test "read_names/1 does not crash or read wrong names when a lib is cut off", ctx do
    build_libs(ctx.lib_dir, [foo: [:bar], bar: []], own_names: :short)
    content = ctx.lib_dir |> Path.join(full_name(:foo)) |> File.read!()
    {:ok, names} = ctx.lib_dir |> Path.join(full_name(:foo)) |> SharedLibHelper.read_names()

    results =
      0..(byte_size(content) - 1)//32
      |> Enum.map(fn size ->
        File.write!(ctx.lib, binary_part(content, 0, size))
        SharedLibHelper.read_names(ctx.lib)
      end)

    assert [{:error, _reason} | _rest] = results
    assert results |> Enum.all?(&(match?({:error, _reason}, &1) or &1 == {:ok, names}))
  end

  test "read_names/1 does not crash when the header of a lib is damaged", ctx do
    build_libs(ctx.lib_dir, [foo: [:bar], bar: []], own_names: :short)
    content = ctx.lib_dir |> Path.join(full_name(:foo)) |> File.read!()

    0..2047
    |> Enum.each(fn offset ->
      {before, <<_byte, rest::binary>>} = :erlang.split_binary(content, offset)
      File.write!(ctx.lib, [before, 0xFF, rest])
      assert {status, _names_or_reason} = SharedLibHelper.read_names(ctx.lib)
      assert status in [:ok, :error]
    end)
  end

  describe "find_with_dependencies/2" do
    test "finds the libs that the given libs depend on, also indirectly", ctx do
      build_libs(ctx.lib_dir, [foo: [:bar], bar: [:baz], baz: [], unused: []], own_names: :short)

      assert {:ok, libs} = SharedLibHelper.find_with_dependencies(ctx.lib_dir, [link_name(:foo)])

      assert libs == %{
               short_name(:foo) => {short_name(:foo), Path.join(ctx.lib_dir, link_name(:foo))},
               short_name(:bar) => {short_name(:bar), Path.join(ctx.lib_dir, short_name(:bar))},
               short_name(:baz) => {short_name(:baz), Path.join(ctx.lib_dir, short_name(:baz))}
             }
    end

    test "keeps the name a dependency is looked for under next to its own name", ctx do
      build_libs(ctx.lib_dir, [foo: [:bar], bar: []], own_names: :full)

      assert {:ok, libs} = SharedLibHelper.find_with_dependencies(ctx.lib_dir, [link_name(:foo)])

      assert libs == %{
               full_name(:foo) => {full_name(:foo), Path.join(ctx.lib_dir, link_name(:foo))},
               short_name(:bar) => {full_name(:bar), Path.join(ctx.lib_dir, short_name(:bar))}
             }
    end

    test "finds libs that depend on each other", ctx do
      build_libs(ctx.lib_dir, [foo: [:bar], bar: [:foo]], own_names: :full)

      assert {:ok, libs} = SharedLibHelper.find_with_dependencies(ctx.lib_dir, [link_name(:foo)])

      assert libs == %{
               full_name(:foo) => {full_name(:foo), Path.join(ctx.lib_dir, link_name(:foo))},
               short_name(:foo) => {full_name(:foo), Path.join(ctx.lib_dir, short_name(:foo))},
               short_name(:bar) => {full_name(:bar), Path.join(ctx.lib_dir, short_name(:bar))}
             }
    end

    test "returns the error of a dependency that cannot be read", ctx do
      build_libs(ctx.lib_dir, [foo: [:bar], bar: []], own_names: :short)
      ctx.lib_dir |> Path.join(short_name(:bar)) |> File.rm!()
      ctx.lib_dir |> Path.join(short_name(:bar)) |> File.write!("not a shared lib")

      assert {:error, reason} =
               SharedLibHelper.find_with_dependencies(ctx.lib_dir, [link_name(:foo)])

      assert reason =~ short_name(:bar)
    end

    for own_names <- [:short, :full] do
      test "finds exactly the libs a program needs to start, with #{own_names} own names", ctx do
        build_libs(
          ctx.lib_dir,
          [foo: [:bar, :baz], bar: [:qux], baz: [:qux], qux: [], unused: []],
          own_names: unquote(own_names)
        )

        source = Path.join(ctx.tmp_dir, "program.c")
        program = Path.join(ctx.tmp_dir, "program")
        File.write!(source, "void foo(void); int main(void) { foo(); return 0; }\n")

        cc!(["-o", program, source, "-L#{ctx.lib_dir}", "-lfoo" | allow_indirect_deps()])

        {:ok, libs} = SharedLibHelper.find_with_dependencies(ctx.lib_dir, [link_name(:foo)])
        found_dir = Path.join(ctx.tmp_dir, "found")
        File.mkdir_p!(found_dir)

        libs
        |> Enum.each(fn {name, {_own_name, path}} ->
          File.cp!(path, Path.join(found_dir, name))
        end)

        File.rm_rf!(ctx.lib_dir)

        assert starts?(program, found_dir)
        assert map_size(libs) == 4

        libs
        |> Map.keys()
        |> Enum.each(fn name ->
          lib = Path.join(found_dir, name)
          File.rename!(lib, lib <> ".hidden")
          refute starts?(program, found_dir)
          File.rename!(lib <> ".hidden", lib)
        end)
      end
    end
  end

  defp assert_same_as_system_tool(lib) do
    lib
    |> SystemLibReader.read_names()
    |> case do
      {:ok, names} -> assert {lib, SharedLibHelper.read_names(lib)} == {lib, {:ok, names}}
      :error -> assert {:error, _reason} = SharedLibHelper.read_names(lib)
    end
  end

  defp installed_libs() do
    compiler_flag = if @macos?, do: "-print-resource-dir", else: "-print-file-name=libc.so.6"
    {compiler_path, 0} = System.cmd("cc", [compiler_flag])
    compiler_path = compiler_path |> String.trim()
    system_libs_dir = if @macos?, do: compiler_path, else: compiler_path |> Path.dirname()

    erlang_dir = :code.root_dir() |> List.to_string()

    [erlang_dir, system_libs_dir]
    |> Enum.flat_map(&Path.wildcard("#{&1}/**/*.{so,so.*,dylib}"))
    |> Enum.filter(&match?({:ok, %{type: :regular}}, File.lstat(&1)))
  end

  defp starts?(program, lib_dir) do
    variable = if @macos?, do: "DYLD_LIBRARY_PATH", else: "LD_LIBRARY_PATH"

    {_output, status} =
      System.cmd(program, [], env: [{variable, lib_dir}], stderr_to_stdout: true)

    status == 0
  end

  defp allow_indirect_deps() do
    if @macos?, do: [], else: ["-Wl,--allow-shlib-undefined"]
  end
end
