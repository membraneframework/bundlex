#include <erl_nif.h>
#include <libavcodec/avcodec.h>

static ERL_NIF_TERM export_avcodec_version(ErlNifEnv *env, int argc,
                                           const ERL_NIF_TERM argv[]) {
  (void)argc;
  (void)argv;
  return enif_make_uint(env, avcodec_version());
}

static ErlNifFunc nif_funcs[] = {
    {"avcodec_version", 0, export_avcodec_version, 0}};

ERL_NIF_INIT(Elixir.ExampleLib.FFmpeg.Nif, nif_funcs, NULL, NULL, NULL, NULL)
