#include "CSceneDecode.h"
#include <math.h>
#include <string.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/samplefmt.h>

// The caller supplies only local file bytes or exact ranges from nvp's
// resident tiers. A miss ends the attempt, even if parsing could continue.
typedef struct {
    void *context;
    SeekAudioRead read_at;
    SeekAudioStop stop;
    int64_t size, position;
    int failed;
} SeekInput;

static int stopped(void *opaque) {
    SeekInput *input = opaque;
    return input->failed || input->stop(input->context);
}

static int read_audio_bytes(void *opaque, uint8_t *buffer, int count) {
    SeekInput *input = opaque;
    if (stopped(input)) return AVERROR_EXIT;
    if (input->position >= input->size || count <= 0) return AVERROR_EOF;
    int wanted = (int)FFMIN(FFMIN(count, 131072), input->size - input->position);
    if (input->read_at(input->context, input->position, buffer, wanted) != wanted) {
        input->failed = 1;
        return AVERROR(EIO);
    }
    input->position += wanted;
    return wanted;
}

static int64_t seek_audio_bytes(void *opaque, int64_t offset, int whence) {
    SeekInput *input = opaque;
    if (stopped(input)) return AVERROR_EXIT;
    whence &= ~AVSEEK_FORCE;
    if (whence == AVSEEK_SIZE) return input->size;
    int64_t base;
    switch (whence) {
        case SEEK_SET: base = 0; break;
        case SEEK_CUR: base = input->position; break;
        case SEEK_END: base = input->size; break;
        default: return AVERROR(EINVAL);
    }
    if (offset < -base || offset > input->size - base) return AVERROR(EINVAL);
    input->position = base + offset;
    return input->position;
}

static int reject_secondary(AVFormatContext *s, AVIOContext **pb, const char *url,
                            int flags, AVDictionary **options) {
    (void)s; (void)pb; (void)url; (void)flags; (void)options;
    return AVERROR(EACCES);
}

static int supported_audio(enum AVCodecID codec) {
    switch (codec) {
        case AV_CODEC_ID_AAC: case AV_CODEC_ID_AC3: case AV_CODEC_ID_EAC3:
        case AV_CODEC_ID_MP3: case AV_CODEC_ID_OPUS: case AV_CODEC_ID_VORBIS:
        case AV_CODEC_ID_FLAC: case AV_CODEC_ID_DTS: case AV_CODEC_ID_PCM_S16LE:
        case AV_CODEC_ID_PCM_S24LE: return 1;
        default: return 0;
    }
}

// Keep the original sample rate. SoundAnalysis handles the final conversion.
static int append_audio(const AVFrame *frame, double pts, double start,
                        int16_t *mono, int capacity, int *rate, int *written) {
    const int sr = frame->sample_rate, channels = frame->ch_layout.nb_channels;
    if (sr < 8000 || sr > 48000 || (*rate && sr != *rate) || sr * 3 > capacity ||
        channels < 1 || channels > 8 || frame->nb_samples < 1 || frame->nb_samples > 16384 ||
        (frame->flags & AV_FRAME_FLAG_CORRUPT) || frame->decode_error_flags || !isfinite(pts)) return 0;
    *rate = sr;
    if (pts + (double)frame->nb_samples / sr <= start) return 1;
    double gap = pts - (start + (double)*written / sr);
    // Timestamp rounding is normal for Matroska. Do not stitch across a
    // missing section or substitute the first audio after the seek interval.
    if (gap > 0.025 || (*written > 0 && gap < -0.025)) return 0;
    int first = *written ? 0 : (int)llround(fmax(0, start - pts) * sr);
    const int planar = av_sample_fmt_is_planar(frame->format);
    enum AVSampleFormat format = av_get_packed_sample_fmt(frame->format);
    for (int i = first; i < frame->nb_samples && *written < sr * 3; ++i) {
        double sum = 0;
        for (int ch = 0; ch < channels; ++ch) {
            const uint8_t *data = frame->extended_data[planar ? ch : 0];
            if (!data) return 0;
            int index = planar ? i : i * channels + ch;
            switch (format) {
                case AV_SAMPLE_FMT_FLT: sum += ((const float *)data)[index]; break;
                case AV_SAMPLE_FMT_DBL: sum += ((const double *)data)[index]; break;
                case AV_SAMPLE_FMT_S16: sum += ((const int16_t *)data)[index] / 32768.0; break;
                case AV_SAMPLE_FMT_S32: sum += ((const int32_t *)data)[index] / 2147483648.0; break;
                default: return 0;
            }
        }
        if (!isfinite(sum)) return 0;
        mono[(*written)++] = (int16_t)lrint(fmin(32767, fmax(-32768, sum * 32768 / channels)));
    }
    return 1;
}

int seek_audio_decode(void *context, SeekAudioRead read_at, SeekAudioStop stop,
                      int64_t size, int audio_ordinal, double start,
                      int16_t *mono, int capacity, int *sample_rate) {
    if (!context || !read_at || !stop || !mono || !sample_rate || !isfinite(start) ||
        start < 0 || start > 604800 || size < 12 || size > (1LL << 44) ||
        audio_ordinal < 1 || audio_ordinal > 64 || capacity < 1) return 0;
    SeekInput input = { context, read_at, stop, size, 0, 0 };
    uint8_t signature[12];
    if (stopped(&input) || read_at(context, 0, signature, 12) != 12) return 0;
    const char *format = !memcmp(signature, "\x1a\x45\xdf\xa3", 4) ? "matroska" :
                         !memcmp(signature + 4, "ftyp", 4) ? "mov" :
                         !memcmp(signature, "RIFF", 4) && !memcmp(signature + 8, "WAVE", 4) ? "wav" : NULL;
    if (!format) return 0;
    const AVInputFormat *demuxer = av_find_input_format(format);
    AVFormatContext *fmt = avformat_alloc_context();
    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    AVCodecContext *decoder = NULL;
    uint8_t *buffer = av_malloc(32768);
    AVIOContext *io = buffer ? avio_alloc_context(buffer, 32768, 0, &input,
                                                 read_audio_bytes, NULL, seek_audio_bytes) : NULL;
    if (!io) av_free(buffer);
    int written = 0, rate = 0, result = 0;
    if (!demuxer || !fmt || !io || !packet || !frame) goto done;
    fmt->pb = io;
    fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
    fmt->io_open = reject_secondary;
    fmt->interrupt_callback = (AVIOInterruptCB){ stopped, &input };
    fmt->max_streams = 128;
    fmt->max_index_size = 1024 * 1024;
    fmt->probesize = 256 * 1024;
    if (avformat_open_input(&fmt, NULL, demuxer, NULL) < 0 || stopped(&input)) goto done;
    // Never probe or instantiate video decoders. Only the selected internal
    // audio track may contribute, in mpv's one-based audio track order.
    AVStream *audio = NULL;
    for (unsigned i = 0; i < fmt->nb_streams; ++i) {
        AVStream *stream = fmt->streams[i];
        if (stream->codecpar->codec_type == AVMEDIA_TYPE_AUDIO && --audio_ordinal == 0) {
            audio = stream;
        } else {
            stream->discard = AVDISCARD_ALL;
        }
    }
    if (!audio || audio->time_base.num <= 0 || audio->time_base.den <= 0) goto done;
    const AVCodecParameters *params = audio->codecpar;
    if (!supported_audio(params->codec_id) || params->extradata_size < 0 ||
        params->extradata_size > 256 * 1024 || params->ch_layout.nb_channels > 8 ||
        params->sample_rate > 48000) goto done;
    const AVCodec *codec = avcodec_find_decoder(params->codec_id);
    if (!codec || !(decoder = avcodec_alloc_context3(codec)) ||
        avcodec_parameters_to_context(decoder, params) < 0) goto done;
    decoder->thread_count = 1;
    decoder->max_samples = 16384;
    decoder->err_recognition = AV_EF_EXPLODE;
    decoder->pkt_timebase = audio->time_base;
    if (avcodec_open2(decoder, codec, NULL) < 0) goto done;
    const double origin = fmt->start_time == AV_NOPTS_VALUE ? 0 : (double)fmt->start_time / AV_TIME_BASE;
    if (!isfinite(origin) || fabs(origin) > 604800) goto done;
    int64_t timestamp = av_rescale_q(llround((start + origin) * AV_TIME_BASE), AV_TIME_BASE_Q, audio->time_base);
    if (av_seek_frame(fmt, audio->index, timestamp, AVSEEK_FLAG_BACKWARD) < 0) goto done;
    for (int packets = 0; packets < 2048 && !stopped(&input); ++packets) {
        if (av_read_frame(fmt, packet) < 0 || stopped(&input)) goto done;
        if (packet->stream_index != audio->index) { av_packet_unref(packet); continue; }
        if (packet->size > 256 * 1024 || (packet->flags & AV_PKT_FLAG_CORRUPT) ||
            avcodec_send_packet(decoder, packet) < 0) goto done;
        av_packet_unref(packet);
        for (;;) {
            int status = avcodec_receive_frame(decoder, frame);
            if (status == AVERROR(EAGAIN)) break;
            if (status < 0 || stopped(&input) || frame->best_effort_timestamp == AV_NOPTS_VALUE) goto done;
            double pts = frame->best_effort_timestamp * av_q2d(audio->time_base) - origin;
            if (!append_audio(frame, pts, start, mono, capacity, &rate, &written)) goto done;
            av_frame_unref(frame);
            if (written == rate * 3) {
                *sample_rate = rate;
                result = written;
                goto done;
            }
        }
    }
done:
    av_frame_free(&frame);
    av_packet_free(&packet);
    avcodec_free_context(&decoder);
    avformat_close_input(&fmt);
    if (io) av_freep(&io->buffer);
    avio_context_free(&io);
    return result;
}
