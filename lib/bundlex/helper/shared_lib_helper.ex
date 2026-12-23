defmodule Bundlex.Helper.SharedLibHelper do
  @moduledoc false

  @type names :: {own_name :: String.t() | nil, needed_names :: [String.t()]}

  @type libs :: %{(looked_up_name :: String.t()) => {own_name :: String.t(), Path.t()}}

  @elf_load_segment 1
  @elf_dynamic_segment 2

  @elf_last_tag 0
  @elf_string_table_tag 5
  @elf_string_table_size_tag 10
  # DT_SONAME and DT_NEEDED
  @elf_name_tags %{14 => :own, 1 => :needed}

  # LC_ID_DYLIB, and the commands that load a lib: LC_LOAD_DYLIB, LC_LAZY_LOAD_DYLIB,
  # LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LOAD_UPWARD_DYLIB
  @mach_o_lib_commands %{
    0x0D => :own,
    0x0C => :needed,
    0x20 => :needed,
    0x80000018 => :needed,
    0x8000001F => :needed,
    0x80000023 => :needed
  }

  @spec find_with_dependencies(lib_dir :: Path.t(), file_names :: [String.t()]) ::
          {:ok, libs} | {:error, reason :: String.t()}
  def find_with_dependencies(lib_dir, file_names) do
    file_names
    |> Enum.map(&{:linked, &1})
    |> find(lib_dir, %{})
  end

  @spec read_names(Path.t()) :: {:ok, names} | {:error, reason :: String.t()}
  def read_names(path) do
    path
    |> File.open([:read, :binary], &read_names_from/1)
    |> case do
      {:ok, {:ok, names}} -> {:ok, names}
      {:ok, {:error, reason}} -> {:error, "#{path} #{reason}"}
      {:error, reason} -> {:error, "#{path} cannot be opened: #{:file.format_error(reason)}"}
    end
  end

  defp find([], _lib_dir, libs) do
    {:ok, libs}
  end

  defp find(references, lib_dir, libs) do
    with {:ok, found_libs} <- references |> Bunch.Enum.try_map(&read_lib(&1, lib_dir)) do
      {new_libs, needed_names} = found_libs |> Enum.unzip()
      libs = new_libs |> Enum.into(libs)

      needed_names
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.reject(&is_map_key(libs, &1))
      |> Enum.filter(&(lib_dir |> Path.join(&1) |> File.exists?()))
      |> Enum.map(&{:needed, &1})
      |> find(lib_dir, libs)
    end
  end

  defp read_lib({reference, file_name}, lib_dir) do
    path = Path.join(lib_dir, file_name)

    with {:ok, {own_name, needed_names}} <- read_names(path) do
      name = if reference == :linked and own_name != nil, do: own_name, else: file_name
      {:ok, {{name, {own_name || file_name, path}}, needed_names}}
    end
  end

  defp read_names_from(file) do
    file
    |> read(0, 8)
    |> case do
      {:ok, <<0x7F, "ELF", 1, 1, _rest::binary>>} -> read_elf_names(file, 4, :little)
      {:ok, <<0x7F, "ELF", 1, 2, _rest::binary>>} -> read_elf_names(file, 4, :big)
      {:ok, <<0x7F, "ELF", 2, 1, _rest::binary>>} -> read_elf_names(file, 8, :little)
      {:ok, <<0x7F, "ELF", 2, 2, _rest::binary>>} -> read_elf_names(file, 8, :big)
      {:ok, <<0xCAFEBABE::32, slice_count::32>>} -> read_universal_mach_o_names(file, slice_count)
      {:ok, _other_file_start} -> read_mach_o_names(file, 0)
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_elf_names(file, word_size, byte_order) do
    with {:ok, segments} <- read_elf_segments(file, word_size, byte_order),
         {:ok, tags} <- read_elf_dynamic_tags(file, segments, word_size, byte_order),
         {:ok, strings} <- read_elf_string_table(file, segments, tags),
         {:ok, names} <-
           tags
           |> Enum.filter(fn {tag, _offset} -> is_map_key(@elf_name_tags, tag) end)
           |> Bunch.Enum.try_map(&read_elf_name(&1, strings)) do
      own_name = names |> Keyword.get(:own)
      needed_names = names |> Keyword.get_values(:needed)
      {:ok, {own_name, needed_names}}
    end
  end

  defp read_elf_name({tag, offset}, strings) do
    strings
    |> string_at(offset)
    |> case do
      {:ok, name} -> {:ok, {@elf_name_tags[tag], Path.basename(name)}}
      :error -> {:error, "has a malformed dynamic section"}
    end
  end

  defp read_elf_segments(file, word_size, byte_order) do
    header_fields = [2, 2, 4, word_size, word_size, word_size, 4, 2, 2, 2]

    segment_fields = elf_segment_fields(word_size)

    with {:ok, header} <- read(file, 16, Enum.sum(header_fields)),
         [_type, _machine, _version, _entry, offset, _sections, _flags, _size, entry_size, count] =
           unpack(header, header_fields, byte_order),
         {:entry_size, true} <- {:entry_size, entry_size >= Enum.sum(segment_fields)},
         {:ok, entries} <- read(file, offset, entry_size * count) do
      segments =
        entries
        |> chunk(entry_size)
        |> Enum.map(&(&1 |> unpack(segment_fields, byte_order) |> elf_segment(word_size)))

      {:ok, segments}
    else
      {:entry_size, false} -> {:error, "has a malformed ELF header"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp elf_segment_fields(4), do: [4, 4, 4, 4, 4]
  defp elf_segment_fields(8), do: [4, 4, 8, 8, 8, 8]

  defp elf_segment([type, offset, address, _physical_address, size], 4) do
    %{type: type, offset: offset, address: address, size: size}
  end

  defp elf_segment([type, _flags, offset, address, _physical_address, size], 8) do
    %{type: type, offset: offset, address: address, size: size}
  end

  defp read_elf_dynamic_tags(file, segments, word_size, byte_order) do
    with %{offset: offset, size: size} <-
           segments |> Enum.find(&(&1.type == @elf_dynamic_segment)),
         {:ok, entries} <- read(file, offset, size) do
      tags =
        entries
        |> chunk(2 * word_size)
        |> Enum.map(&(&1 |> unpack([word_size, word_size], byte_order) |> List.to_tuple()))
        |> Enum.take_while(fn {tag, _value} -> tag != @elf_last_tag end)

      {:ok, tags}
    else
      nil -> {:error, "is not a dynamic library"}
      {:error, reason} -> {:error, reason}
    end
  end

  # The dynamic section gives the address of the string table in memory. The segment that is
  # loaded there tells where it is in the file.
  defp read_elf_string_table(file, segments, tags) do
    with {@elf_string_table_tag, address} <- tags |> List.keyfind(@elf_string_table_tag, 0),
         {@elf_string_table_size_tag, size} <-
           tags |> List.keyfind(@elf_string_table_size_tag, 0),
         %{} = segment <-
           segments
           |> Enum.find(fn segment ->
             segment.type == @elf_load_segment and address >= segment.address and
               address < segment.address + segment.size
           end) do
      read(file, segment.offset + address - segment.address, size)
    else
      nil -> {:error, "has a malformed dynamic section"}
    end
  end

  defp read_universal_mach_o_names(file, slice_count) do
    with {:ok, entries} <- read(file, 8, slice_count * 20),
         {:ok, [{own_name, _needed_names} | _rest] = slices} <-
           entries
           |> chunk(20)
           |> Bunch.Enum.try_map(fn <<_cpu::64, offset::32, _size_and_alignment::64>> ->
             read_mach_o_names(file, offset)
           end) do
      needed_names = slices |> Enum.flat_map(fn {_own_name, names} -> names end) |> Enum.uniq()
      {:ok, {own_name, needed_names}}
    else
      {:ok, []} -> {:error, "is a universal Mach-O file without content"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_mach_o_names(file, offset) do
    with {:ok, magic} <- read(file, offset, 4),
         {:ok, header_size} <- mach_o_header_size(magic),
         {:ok, <<_cpu_and_type::96, _count::32, commands_size::little-32>>} <-
           read(file, offset + 4, 20),
         {:ok, commands} <- read(file, offset + header_size, commands_size),
         {:ok, names} <- parse_mach_o_commands(commands, []) do
      own_name = names |> Keyword.get(:own)
      needed_names = names |> Keyword.get_values(:needed) |> Enum.uniq()
      {:ok, {own_name, needed_names}}
    end
  end

  defp mach_o_header_size(<<0xFEEDFACE::little-32>>), do: {:ok, 28}
  defp mach_o_header_size(<<0xFEEDFACF::little-32>>), do: {:ok, 32}
  defp mach_o_header_size(_other_magic), do: {:error, "is not an ELF or a Mach-O file"}

  defp parse_mach_o_commands(<<>>, names) do
    {:ok, Enum.reverse(names)}
  end

  defp parse_mach_o_commands(
         <<type::little-32, size::little-32, _rest::binary>> = commands,
         names
       )
       when size >= 8 and size <= byte_size(commands) do
    {command, rest} = :erlang.split_binary(commands, size)

    @mach_o_lib_commands
    |> Map.fetch(type)
    |> case do
      {:ok, kind} ->
        with {:ok, name} <- mach_o_lib_name(command) do
          parse_mach_o_commands(rest, [{kind, name} | names])
        end

      :error ->
        parse_mach_o_commands(rest, names)
    end
  end

  defp parse_mach_o_commands(_commands, _names) do
    {:error, "has malformed Mach-O load commands"}
  end

  defp mach_o_lib_name(command) do
    with <<_type_and_size::64, name_offset::little-32, _rest::binary>> <- command,
         {:ok, path} <- string_at(command, name_offset) do
      {:ok, Path.basename(path)}
    else
      _malformed_command -> {:error, "has malformed Mach-O load commands"}
    end
  end

  defp read(file, offset, size) do
    file
    |> :file.pread(offset, size)
    |> case do
      {:ok, data} when byte_size(data) == size -> {:ok, data}
      {:ok, _shorter_data} -> {:error, "is truncated"}
      :eof -> {:error, "is truncated"}
      {:error, reason} -> {:error, "cannot be read: #{:file.format_error(reason)}"}
    end
  end

  defp unpack(data, field_sizes, byte_order) do
    {fields, _rest} =
      field_sizes
      |> Enum.map_reduce(data, fn size, data ->
        {field, rest} = :erlang.split_binary(data, size)
        {:binary.decode_unsigned(field, byte_order), rest}
      end)

    fields
  end

  defp chunk(data, size) when byte_size(data) >= size do
    {chunk, rest} = :erlang.split_binary(data, size)
    [chunk | chunk(rest, size)]
  end

  defp chunk(_data, _size) do
    []
  end

  defp string_at(strings, offset) when offset < byte_size(strings) do
    string =
      strings
      |> binary_part(offset, byte_size(strings) - offset)
      |> :binary.split(<<0>>)
      |> List.first()

    {:ok, string}
  end

  defp string_at(_strings, _offset) do
    :error
  end
end
