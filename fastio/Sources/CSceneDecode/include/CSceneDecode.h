#pragma once
#include <stdint.h>
#include <stddef.h>

typedef struct SceneDecoder SceneDecoder;
SceneDecoder *scene_decoder_create(void);
void scene_decoder_free(SceneDecoder *decoder);
// Input is the helper's one-block Matroska sample. Output is caller-owned
// BGRA with a fixed 1280-byte row stride and a maximum of 180 rows.
int scene_decode(SceneDecoder *decoder, const uint8_t *data, size_t length,
                 uint8_t *out, size_t capacity, int *width, int *height);
