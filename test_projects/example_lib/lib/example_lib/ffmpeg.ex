defmodule ExampleLib.FFmpeg do
  use Bundlex.Loader, nif: :example_lib_ffmpeg

  defnif(avcodec_version())
end
