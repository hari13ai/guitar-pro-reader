// Bridging header: stb_vorbis (public domain) for decoding the Ogg
// Vorbis waves inside Guitar Pro .gp7bank soundbanks, which Apple
// frameworks cannot decode natively.
#ifndef GPBridging_h
#define GPBridging_h

#include <stdlib.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Decode a complete Ogg Vorbis file in memory.
/// Returns frames per channel (<= 0 on error). `*output` receives
/// interleaved signed 16-bit PCM that the caller must free().
int stb_vorbis_decode_memory(const unsigned char *mem, int len,
                             int *channels, int *sample_rate,
                             short **output);

#ifdef __cplusplus
}
#endif

#endif /* GPBridging_h */
