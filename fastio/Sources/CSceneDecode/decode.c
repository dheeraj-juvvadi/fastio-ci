#include "CSceneDecode.h"
#include <string.h>
#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libswscale/swscale.h>

struct SceneDecoder {
    AVCodecContext *codec;
    struct SwsContext *scale;
};

SceneDecoder *scene_decoder_create(void) {
    return av_mallocz(sizeof(SceneDecoder));
}

void scene_decoder_free(SceneDecoder *d) {
    if (!d) return;
    avcodec_free_context(&d->codec);
    sws_freeContext(d->scale);
    av_free(d);
}

typedef struct {
    const uint8_t *bytes;
    size_t left;
} Input;

static int read_sample(void *opaque, uint8_t *dest, int size) {
    Input *input = opaque;
    if (!input->left || size <= 0) return AVERROR_EOF;
    int n = (int)FFMIN(input->left, (size_t)size);
    memcpy(dest, input->bytes, n);
    input->bytes += n;
    input->left -= n;
    return n;
}

// Never let the demuxer open a secondary resource.
static int refuse_open(AVFormatContext *s, AVIOContext **pb, const char *url,
                       int flags, AVDictionary **options) {
    return AVERROR(EACCES);
}

static int configure(SceneDecoder *d, const AVCodecParameters *p) {
    AVCodecContext *c = d->codec;
    if (p->codec_type != AVMEDIA_TYPE_VIDEO ||
        (p->codec_id != AV_CODEC_ID_H264 && p->codec_id != AV_CODEC_ID_HEVC) ||
        p->width <= 0 || p->height <= 0 || p->width > 4096 || p->height > 4096 ||
        p->extradata_size <= 0 || p->extradata_size > 1024 * 1024 || !p->extradata) return 0;
    if (c && c->codec_id == p->codec_id && c->width == p->width && c->height == p->height &&
        c->extradata_size == p->extradata_size && c->extradata &&
        !memcmp(c->extradata, p->extradata, p->extradata_size)) {
        avcodec_flush_buffers(c);
        return 1;
    }
    avcodec_free_context(&d->codec);
    const AVCodec *codec = avcodec_find_decoder(p->codec_id);
    if (!codec || !(c = d->codec = avcodec_alloc_context3(codec))) return 0;
    if (avcodec_parameters_to_context(c, p) < 0) return 0;
    c->max_pixels = 4096 * 2304;
    c->thread_count = 2;
    c->thread_type = FF_THREAD_SLICE;
    c->skip_frame = AVDISCARD_NONKEY;
    c->err_recognition = AV_EF_EXPLODE;
    return avcodec_open2(c, codec, NULL) >= 0;
}

static int render(SceneDecoder *d, AVFrame *f, uint8_t *out, int *width, int *height) {
    if (f->width <= 0 || f->height <= 0 || !(f->flags & AV_FRAME_FLAG_KEY) ||
        (f->flags & AV_FRAME_FLAG_CORRUPT) || f->decode_error_flags) return 0;
    int w = 0, h = 0;
    av_reduce(&w, &h, f->width, f->height, INT_MAX);
    double factor = FFMIN(320.0 / w, 180.0 / h);
    w = FFMAX(2, ((int)(factor * w)) & ~1);
    h = FFMAX(2, ((int)(factor * h)) & ~1);
    d->scale = sws_getCachedContext(d->scale, f->width, f->height, f->format,
                                    w, h, AV_PIX_FMT_BGRA, SWS_BILINEAR, NULL, NULL, NULL);
    if (!d->scale) return 0;
    int space = f->colorspace == AVCOL_SPC_UNSPECIFIED ? SWS_CS_DEFAULT : f->colorspace;
    const int *matrix = sws_getCoefficients(space);
    if (sws_setColorspaceDetails(d->scale, matrix, f->color_range == AVCOL_RANGE_JPEG,
                                 matrix, 1, 0, 1 << 16, 1 << 16) < 0) return 0;
    uint8_t *rows[4] = {out};
    int strides[4] = {1280};
    if (sws_scale(d->scale, (const uint8_t *const *)f->data, f->linesize,
                  0, f->height, rows, strides) != h) return 0;
    *width = w;
    *height = h;
    return 1;
}

int scene_decode(SceneDecoder *d, const uint8_t *data, size_t length,
                 uint8_t *out, size_t capacity, int *width, int *height) {
    if (!d || !data || length < 4 || length > 8 * 1024 * 1024 ||
        memcmp(data, "\x1a\x45\xdf\xa3", 4) || !out || capacity < 1280 * 180 ||
        !width || !height) return 0;
    Input input = {data, length};
    int ok = 0;
    const AVInputFormat *matroska = av_find_input_format("matroska");
    AVFormatContext *fmt = avformat_alloc_context();
    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    uint8_t *buffer = av_malloc(16384);
    AVIOContext *io = buffer ? avio_alloc_context(buffer, 16384, 0, &input, read_sample, NULL, NULL) : NULL;
    if (!io) av_free(buffer);
    if (!io || !fmt || !packet || !frame || !matroska) goto done;
    fmt->pb = io;
    fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
    fmt->io_open = refuse_open;
    fmt->max_streams = 128;
    if (avformat_open_input(&fmt, NULL, matroska, NULL) < 0 ||
        av_read_frame(fmt, packet) < 0 || !(packet->flags & AV_PKT_FLAG_KEY) ||
        (packet->flags & AV_PKT_FLAG_CORRUPT) || (unsigned)packet->stream_index >= fmt->nb_streams ||
        !configure(d, fmt->streams[packet->stream_index]->codecpar) ||
        avcodec_send_packet(d->codec, packet) < 0) goto done;
    // Drain delayed HEVC/H.264 output before reading the independent keyframe.
    int result = avcodec_receive_frame(d->codec, frame);
    if (result == AVERROR(EAGAIN) && avcodec_send_packet(d->codec, NULL) >= 0)
        result = avcodec_receive_frame(d->codec, frame);
    if (result == 0) ok = render(d, frame, out, width, height);
done:
    av_frame_free(&frame);
    av_packet_free(&packet);
    avformat_close_input(&fmt);
    if (io) av_freep(&io->buffer);
    avio_context_free(&io);
    if (!ok) avcodec_free_context(&d->codec);
    return ok;
}
