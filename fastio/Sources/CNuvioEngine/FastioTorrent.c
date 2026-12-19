#include "FastioTorrent.h"
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

// Function signatures come from the pinned upstream C header.
struct ft_engine {
    void *library;
    nuvio_engine *engine;
    __typeof__(&nuvio_engine_destroy) destroy;
    __typeof__(&nuvio_engine_add_torrent) add;
    __typeof__(&nuvio_engine_poll_event) poll;
    __typeof__(&nuvio_engine_prepare_stream) prepare;
    __typeof__(&nuvio_engine_get_stats) stats;
    __typeof__(&nuvio_engine_torrent_request_init_sized) init_request;
    __typeof__(&nuvio_engine_event_init_sized) init_event;
    __typeof__(&nuvio_engine_stream_request_init_sized) init_stream;
    __typeof__(&nuvio_engine_stats_init_sized) init_stats;
};

void ft_destroy(ft_engine *e) {
    if (!e) return;
    if (e->engine) e->destroy(e->engine);
    if (e->library) dlclose(e->library);
    free(e);
}

ft_engine *ft_create(const char *library, const char *state, const char *cache,
                     uint64_t memory, uint64_t disk, uint32_t profile, int upload,
                     const char *ca_bundle) {
    ft_engine *e = calloc(1, sizeof(*e));
    if (!e) return NULL;
    e->library = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!e->library) goto fail;
#define FIND(member, symbol) do { member = dlsym(e->library, #symbol); if (!member) goto fail; } while(0)
    __typeof__(&nuvio_engine_api_version) api;
    __typeof__(&nuvio_engine_version_string) version;
    __typeof__(&nuvio_engine_config_init_sized) init;
    __typeof__(&nuvio_engine_create) create;
    FIND(api, nuvio_engine_api_version);
    FIND(version, nuvio_engine_version_string);
    if (api() != NUVIO_ENGINE_API_VERSION || strcmp(version(), "0.1.6") != 0) goto fail;
    FIND(init, nuvio_engine_config_init_sized);
    FIND(create, nuvio_engine_create);
    FIND(e->destroy, nuvio_engine_destroy);
    FIND(e->add, nuvio_engine_add_torrent);
    FIND(e->prepare, nuvio_engine_prepare_stream);
    FIND(e->poll, nuvio_engine_poll_event);
    FIND(e->stats, nuvio_engine_get_stats);
    FIND(e->init_request, nuvio_engine_torrent_request_init_sized);
    FIND(e->init_event, nuvio_engine_event_init_sized);
    FIND(e->init_stream, nuvio_engine_stream_request_init_sized);
    FIND(e->init_stats, nuvio_engine_stats_init_sized);
#undef FIND
    nuvio_engine_config config;
    init(&config, sizeof(config));
    config.data_directory = state;
    config.cache_directory = cache;
    config.memory_cache_capacity_bytes = memory;
    config.disk_cache_capacity_bytes = disk;
    config.torrent_profile = profile;
    config.tls_ca_bundle_path = ca_bundle;
    config.upload_mode = upload ? NUVIO_ENGINE_UPLOAD_UNLIMITED : NUVIO_ENGINE_UPLOAD_DISABLED;
    if (create(&config, &e->engine) != NUVIO_ENGINE_STATUS_OK) goto fail;
    return e;
fail:
    ft_destroy(e);
    return NULL;
}

uint32_t ft_add_magnet(ft_engine *e, const char *magnet, uint64_t *id) {
    nuvio_engine_torrent_request r;
    e->init_request(&r, sizeof(r));
    r.source_type = NUVIO_ENGINE_TORRENT_SOURCE_MAGNET;
    r.magnet_uri = magnet;
    return e->add(e->engine, &r, id);
}

uint32_t ft_add_data(ft_engine *e, const uint8_t *bytes, size_t length, uint64_t *id) {
    nuvio_engine_torrent_request r;
    e->init_request(&r, sizeof(r));
    r.source_type = NUVIO_ENGINE_TORRENT_SOURCE_DATA;
    r.torrent_data = bytes;
    r.torrent_data_size = length;
    return e->add(e->engine, &r, id);
}

uint32_t ft_prepare(ft_engine *e, const char *torrent, uint32_t index, const char *filename, uint64_t *id) {
    nuvio_engine_stream_request r;
    e->init_stream(&r, sizeof(r));
    r.torrent_id = torrent;
    r.file_index = index;
    r.filename_hint = filename;
    return e->prepare(e->engine, &r, id);
}

uint32_t ft_poll(ft_engine *e, nuvio_engine_event *event) {
    e->init_event(event, sizeof(*event));
    return e->poll(e->engine, event);
}

uint32_t ft_stats(ft_engine *e, nuvio_engine_stats *stats) {
    e->init_stats(stats, sizeof(*stats));
    return e->stats(e->engine, stats);
}
