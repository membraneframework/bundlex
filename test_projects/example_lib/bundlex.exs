defmodule Example.Lib.BundlexProject do
  use Bundlex.Project

  def project do
    [
      libs: libs(),
      natives: natives()
    ]
  end

  defp natives do
    [
      example_lib_ffmpeg: [
        src_base: "example_lib",
        sources: ["ffmpeg_nif.c"],
        interface: :nif,
        os_deps: [
          ffmpeg: [
            {:precompiled,
             Membrane.PrecompiledDependencyProvider.get_dependency_url(:ffmpeg, version: "6.0.1"),
             "libavcodec"},
            {:pkg_config, "libavcodec"}
          ]
        ]
      ]
    ]
  end

  defp libs do
    [
      example_lib: [
        src_base: "example_lib",
        sources: ["example_lib_nif.c"],
        interface: :nif
      ],
      example_lib: [
        src_base: "example_lib",
        sources: ["example_lib_cnode.c"],
        interface: :cnode
      ],
    ]
  end
end
