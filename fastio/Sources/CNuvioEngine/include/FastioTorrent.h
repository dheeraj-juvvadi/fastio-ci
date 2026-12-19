#pragma once
#include "nuvio_engine/nuvio_engine.h"

// The optional engine is loaded from the app's signed Frameworks directory.
typedef struct ft_engine ft_engine;
ft_engine *ft_create(const char *library, const char *state, const char *cache,
                     uint64_t memory, uint64_t disk, uint32_t profile, int upload,
                     const char *ca_bundle);
void ft_destroy(ft_engine *engine);
uint32_t ft_add_magnet(ft_engine *, const char *magnet, uint64_t *request_id);
uint32_t ft_add_data(ft_engine *, const uint8_t *bytes, size_t length, uint64_t *request_id);
uint32_t ft_prepare(ft_engine *, const char *torrent, uint32_t index, const char *filename, uint64_t *request_id);
uint32_t ft_poll(ft_engine *, nuvio_engine_event *);
uint32_t ft_stats(ft_engine *, nuvio_engine_stats *);
