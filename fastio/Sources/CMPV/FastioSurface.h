#ifndef FASTIO_SURFACE_H
#define FASTIO_SURFACE_H

#include <stdint.h>

// Private, versioned extension to mpv_render_context_render. This header
// is compiled into both ends. Stock libmpv never receives a render request
// using this ABI. Probe it with mpv_render_context_get_info first.
#define FASTIO_SURFACE_V1 0x46494F01
#define FASTIO_SURFACE_RECTS 12

typedef struct FastioOverlayRect {
    int32_t x, y, width, height;
} FastioOverlayRect;

typedef struct FastioSurface {
    // Input. Width and height are the window raster used by the OSC.
    int32_t width, height;
    int64_t last_overlay;
    // Output. The caller owns one CF retain on the VideoToolbox buffer.
    void *pixel_buffer;
    // Premultiplied BGRA, borrowed until the next render on this context.
    // -1 means unchanged, zero clears the overlay.
    int64_t overlay;
    const uint8_t *pixels;
    int32_t stride, count;
    FastioOverlayRect rects[FASTIO_SURFACE_RECTS];
} FastioSurface;

#endif
