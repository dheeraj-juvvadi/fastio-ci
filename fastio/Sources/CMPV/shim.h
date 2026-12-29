#include <mpv/client.h>
#include <mpv/render_gl.h>
#include "FastioSurface.h"

static inline int fastio_surface_supported(mpv_render_context *ctx) {
    int32_t size = 0;
    mpv_render_param probe = {(mpv_render_param_type)FASTIO_SURFACE_V1, &size};
    return mpv_render_context_get_info(ctx, probe) == 0 && size == sizeof(FastioSurface);
}

static inline int fastio_render_surface(mpv_render_context *ctx, FastioSurface *surface) {
    mpv_render_param params[] = {
        {(mpv_render_param_type)FASTIO_SURFACE_V1, surface},
        {MPV_RENDER_PARAM_INVALID, NULL}
    };
    return mpv_render_context_render(ctx, params);
}

static inline FastioOverlayRect fastio_overlay_rect(const FastioSurface *surface, int index) {
    if (index < 0 || index >= FASTIO_SURFACE_RECTS)
        return (FastioOverlayRect){0};
    return surface->rects[index];
}
