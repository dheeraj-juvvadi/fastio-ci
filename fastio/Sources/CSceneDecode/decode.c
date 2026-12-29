#include "CSceneDecode.h"
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/intreadwrite.h>
#include <libswscale/swscale.h>

enum { OUTPUT_STRIDE = 1280, OUTPUT_ROWS = 180, MAX_HEADER = 192 * 1024 + 64 };

struct SceneDecoder {
    pthread_mutex_t lock;
    AVCodecContext *codec;
    struct SwsContext *scale;
    AVPacket *packet;
    AVFrame *frame;
    int width, height; // coded dimensions, unaffected by decoder cropping
    uint8_t *header;
    size_t header_size;
    size_t block_size_at; // zero for the helper's single-sample MP4 layout
};

SceneDecoder *scene_decoder_create(void) {
    SceneDecoder *d = av_mallocz(sizeof(*d));
    if (!d) return NULL;
    if (pthread_mutex_init(&d->lock, NULL) != 0) { av_free(d); return NULL; }
    d->packet = av_packet_alloc();
    d->frame = av_frame_alloc();
    if (!d->packet || !d->frame) { scene_decoder_free(d); return NULL; }
    return d;
}

// The owning ScenePreview actor releases the instance after its last call.
void scene_decoder_free(SceneDecoder *d) {
    if (!d) return;
    av_frame_free(&d->frame);
    av_packet_free(&d->packet);
    avcodec_free_context(&d->codec);
    sws_freeContext(d->scale);
    av_free(d->header);
    pthread_mutex_destroy(&d->lock);
    av_free(d);
}

typedef struct {
    const uint8_t *bytes;
    int64_t length, position;
} Input;

static int read_sample(void *opaque, uint8_t *dest, int size) {
    Input *input = opaque;
    if (input->position >= input->length || size <= 0) return AVERROR_EOF;
    int n = (int)FFMIN(input->length - input->position, size);
    memcpy(dest, input->bytes + input->position, (size_t)n);
    input->position += n;
    return n;
}

// MOV may seek between moov and mdat. No URL, file or other resource is
// available to the demuxer. Check the offset before adding signed values.
static int64_t seek_sample(void *opaque, int64_t offset, int whence) {
    Input *input = opaque;
    int64_t base;
    switch (whence & ~AVSEEK_FORCE) {
        case AVSEEK_SIZE: return input->length;
        case SEEK_SET: base = 0; break;
        case SEEK_CUR: base = input->position; break;
        case SEEK_END: base = input->length; break;
        default: return AVERROR(EINVAL);
    }
    if (offset < -base || offset > input->length - base) return AVERROR(EINVAL);
    return input->position = base + offset;
}

static int refuse_open(AVFormatContext *s, AVIOContext **pb, const char *url,
                       int flags, AVDictionary **options) {
    (void)s; (void)pb; (void)url; (void)flags; (void)options;
    return AVERROR(EACCES);
}

static int configure(SceneDecoder *d, const AVCodecParameters *p) {
    AVCodecContext *c = d->codec;
    if (p->codec_type != AVMEDIA_TYPE_VIDEO ||
        (p->codec_id != AV_CODEC_ID_H264 && p->codec_id != AV_CODEC_ID_HEVC &&
         p->codec_id != AV_CODEC_ID_AV1 && p->codec_id != AV_CODEC_ID_VP9 && p->codec_id != AV_CODEC_ID_VP8) ||
        p->width <= 0 || p->height <= 0 || p->width > 4096 || p->height > 4096 ||
        p->width * p->height > 4096 * 2304 || p->extradata_size < 0 ||
        p->extradata_size > 1024 * 1024 || (p->extradata_size && !p->extradata)) return 0;
    if ((p->codec_id == AV_CODEC_ID_H264 || p->codec_id == AV_CODEC_ID_HEVC) && !p->extradata_size) return 0;
    if (c && c->codec_id == p->codec_id && d->width == p->width && d->height == p->height &&
        c->extradata_size == p->extradata_size && (!p->extradata_size ||
        (c->extradata && !memcmp(c->extradata, p->extradata, (size_t)p->extradata_size)))) return 1;

    avcodec_free_context(&d->codec);
    const AVCodec *codec = avcodec_find_decoder(p->codec_id);
    if (!codec || !(c = avcodec_alloc_context3(codec))) return 0;
    if (avcodec_parameters_to_context(c, p) < 0) goto fail;
    c->max_pixels = 4096 * 2304;
    c->thread_count = 2;
    c->thread_type = FF_THREAD_SLICE;
    c->skip_frame = AVDISCARD_NONKEY;
    c->err_recognition = AV_EF_EXPLODE;
    if (avcodec_open2(c, codec, NULL) < 0) goto fail;
    d->codec = c;
    d->width = p->width;
    d->height = p->height;
    return 1;
fail:
    avcodec_free_context(&c);
    return 0;
}

// Learn only the helper's exact, single-packet templates after libavformat
// has identified the stream and returned an unmodified keyframe. Anything
// else (including packet side data) keeps using the demuxer. No pointers
// into the caller's short-lived Data survive the call.
static int mp4_tail(const uint8_t *tail, size_t size) {
    return AV_RB32(tail) == size && AV_RB32(tail + 4) == 1 &&
           AV_RB32(tail + 8) == size + 8 && !memcmp(tail + 12, "mdat", 4);
}

static void remember_header(SceneDecoder *d, const uint8_t *data, size_t length, int mov) {
    const AVPacket *p = d->packet;
    if (p->side_data_elems || p->size <= 0 || (size_t)p->size >= length) return;
    size_t n = length - (size_t)p->size;
    if (n > MAX_HEADER || n < 21 || memcmp(data + n, p->data, (size_t)p->size)) return;
    size_t block = 0;
    if (mov) {
        // Last box in stbl is stsz with one sample of constant size.
        if (n < 28 || AV_RB32(data + n - 28) != 20 || memcmp(data + n - 24, "stsz", 4) ||
            !mp4_tail(data + n - 16, (size_t)p->size)) return;
    } else {
        // Unknown-size Cluster, Timestamp 0, SimpleBlock, four-byte length,
        // a 1..8 byte track number, signed time 0 and keyframe flag.
        static const uint8_t prefix[] = {0x1f, 0x43, 0xb6, 0x75, 0xff, 0xe7, 0x81, 0, 0xa3};
        if (memcmp(data + n - 3, "\0\0\x80", 3)) return;
        for (size_t track = 1; track <= 8 && n >= sizeof(prefix) + 7 + track; ++track) {
            size_t pos = n - 7 - track;
            if ((data[pos + 4] >> (8 - track)) != 1 ||
                memcmp(data + pos - sizeof(prefix), prefix, sizeof(prefix)) ||
                AV_RB32(data + pos) != (0x10000000u | (uint32_t)(length - pos - 4))) continue;
            block = pos;
            break;
        }
        if (!block) return;
    }
    d->header = av_memdup(data, n);
    if (d->header) { d->header_size = n; d->block_size_at = block; }
}

static int reuse_packet(SceneDecoder *d, const uint8_t *data, size_t length, int mov) {
    size_t n = d->header_size, pos = d->block_size_at;
    if (!d->header || !d->codec || n >= length || mov != (pos == 0)) return 0;
    if (mov) {
        if (n < 28 || memcmp(data, d->header, n - 16) || !mp4_tail(data + n - 16, length - n)) return 0;
    } else {
        if (pos + 4 > n || memcmp(data, d->header, pos) ||
            AV_RB32(data + pos) != (0x10000000u | (uint32_t)(length - pos - 4)) ||
            memcmp(data + pos + 4, d->header + pos + 4, n - pos - 4)) return 0;
    }
    // A caller-owned Swift buffer does not guarantee FFmpeg's end padding.
    if (av_new_packet(d->packet, (int)(length - n)) < 0) return 0;
    memcpy(d->packet->data, data + n, length - n);
    d->packet->flags = AV_PKT_FLAG_KEY;
    d->packet->pts = d->packet->dts = 0;
    return 1;
}

static int demux(SceneDecoder *d, const uint8_t *data, size_t length, int mov) {
    Input input = {data, (int64_t)length, 0};
    int ok = 0;
    const AVInputFormat *format = av_find_input_format(mov ? "mov" : "matroska");
    AVFormatContext *fmt = avformat_alloc_context();
    uint8_t *buffer = av_malloc(16384);
    AVIOContext *io = buffer ? avio_alloc_context(buffer, 16384, 0, &input, read_sample, NULL,
                                                  mov ? seek_sample : NULL) : NULL;
    if (!io) av_free(buffer);
    if (!io || !fmt || !format) goto done;
    fmt->pb = io;
    fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
    fmt->io_open = refuse_open;
    fmt->max_streams = 128;
    fmt->max_index_size = 1024 * 1024;
    fmt->probesize = MAX_HEADER;
    if (avformat_open_input(&fmt, NULL, format, NULL) < 0) goto done;
    AVPacket *p = d->packet;
    if (av_read_frame(fmt, p) < 0 || !p->data || p->size <= 0 || (size_t)p->size > length ||
        !(p->flags & AV_PKT_FLAG_KEY) || (p->flags & AV_PKT_FLAG_CORRUPT) ||
        (unsigned)p->stream_index >= fmt->nb_streams ||
        !configure(d, fmt->streams[p->stream_index]->codecpar)) goto done;
    remember_header(d, data, length, mov);
    ok = 1;
done:
    avformat_close_input(&fmt);
    if (io) av_freep(&io->buffer);
    avio_context_free(&io);
    return ok;
}

static int render(SceneDecoder *d, AVFrame *f, uint8_t *out, int *width, int *height) {
    if (f->width <= 0 || f->height <= 0 || f->width > 4096 || f->height > 4096 ||
        !(f->flags & AV_FRAME_FLAG_KEY) || (f->flags & AV_FRAME_FLAG_CORRUPT) || f->decode_error_flags) return 0;
    AVRational sar = f->sample_aspect_ratio;
    double display_width = f->width * (sar.num > 0 && sar.den > 0 ? av_q2d(sar) : 1.0);
    double factor = FFMIN(320.0 / display_width, 180.0 / f->height);
    int w = FFMAX(2, ((int)(factor * display_width + 0.5)) & ~1);
    int h = FFMAX(2, ((int)(factor * f->height + 0.5)) & ~1);
    if (w > OUTPUT_STRIDE / 4 || h > OUTPUT_ROWS) return 0;
    d->scale = sws_getCachedContext(d->scale, f->width, f->height, f->format,
                                    w, h, AV_PIX_FMT_BGRA, SWS_BILINEAR, NULL, NULL, NULL);
    if (!d->scale) return 0;
    int space = f->colorspace == AVCOL_SPC_UNSPECIFIED ? SWS_CS_DEFAULT : (int)f->colorspace;
    const int *matrix = sws_getCoefficients(space);
    if (!matrix || sws_setColorspaceDetails(d->scale, matrix, f->color_range == AVCOL_RANGE_JPEG,
                                             matrix, 1, 0, 1 << 16, 1 << 16) < 0) return 0;
    uint8_t *rows[4] = {out};
    int strides[4] = {OUTPUT_STRIDE};
    if (sws_scale(d->scale, (const uint8_t *const *)f->data, f->linesize,
                  0, f->height, rows, strides) != h) return 0;
    *width = w;
    *height = h;
    return 1;
}

int scene_decode(SceneDecoder *d, const uint8_t *data, size_t length,
                 uint8_t *out, size_t capacity, int *width, int *height) {
    if (!d || !data || length < 8 || length > 8 * 1024 * 1024 ||
        !out || capacity < OUTPUT_STRIDE * OUTPUT_ROWS || !width || !height) return 0;
    int mov = !memcmp(data + 4, "ftyp", 4);
    if (!mov && memcmp(data, "\x1a\x45\xdf\xa3", 4)) return 0;
    if (pthread_mutex_lock(&d->lock) != 0) return 0;
    int ok = 0;
    *width = *height = 0;
    if (!reuse_packet(d, data, length, mov)) {
        av_freep(&d->header);
        if (!demux(d, data, length, mov)) goto done;
    }
    // Drain and flush belong to independent keyframes, not to the lifetime
    // of the codec or scaler. A malformed sample cannot replay old output.
    avcodec_flush_buffers(d->codec);
    if (avcodec_send_packet(d->codec, d->packet) < 0) goto done;
    int result = avcodec_receive_frame(d->codec, d->frame);
    if (result == AVERROR(EAGAIN) && avcodec_send_packet(d->codec, NULL) >= 0)
        result = avcodec_receive_frame(d->codec, d->frame);
    if (result == 0) ok = render(d, d->frame, out, width, height);
done:
    av_frame_unref(d->frame);
    av_packet_unref(d->packet);
    if (!ok) av_freep(&d->header);
    pthread_mutex_unlock(&d->lock);
    return ok;
}
