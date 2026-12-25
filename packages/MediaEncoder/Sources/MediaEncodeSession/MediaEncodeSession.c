#include "MediaEncodeSession.h"

#include <libavcodec/avcodec.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/channel_layout.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libswresample/swresample.h>
#include <string.h>

static const int64_t MEMaximumSoundFrames = 1 << 22;
static const int MEOneThreadArea = 640 * 480;

struct MESession {
    AVCodecContext *codec;
    AVFrame *frame;
    AVPacket *packet;
    SwrContext *resampler;
    AVAudioFifo *sounds;
    int64_t soundTime;
    int inputChannels;
    bool isFinished;
};

void MESessionClose(MESession *session) {
    if (!session) return;
    avcodec_free_context(&session->codec);
    av_frame_free(&session->frame);
    av_packet_free(&session->packet);
    swr_free(&session->resampler);
    av_audio_fifo_free(session->sounds);
    av_free(session);
}

static MESession *MESessionOpen(const char *name) {
    const AVCodec *codec = avcodec_find_encoder_by_name(name);
    MESession *session = codec ? av_mallocz(sizeof(MESession)) : NULL;
    if (!session) return NULL;
    session->codec = avcodec_alloc_context3(codec);
    session->frame = av_frame_alloc();
    session->packet = av_packet_alloc();
    if (session->codec && session->frame && session->packet) return session;
    MESessionClose(session);
    return NULL;
}

static bool MESessionPreparePicture(MESession *session, const MEVideoFormat *format) {
    AVCodecContext *codec = session->codec;
    enum AVColorSpace matrix = format->isBT601 ? AVCOL_SPC_SMPTE170M : AVCOL_SPC_BT709;
    codec->width = format->width;
    codec->height = format->height;
    codec->pix_fmt = AV_PIX_FMT_YUV420P;
    codec->time_base = (AVRational){1, format->timescale};
    codec->framerate = (AVRational){format->frameRate, format->frameRateBase};
    codec->gop_size = format->keyFrameInterval;
    codec->max_b_frames = 0;
    codec->bit_rate = format->bitRate;
    codec->rc_max_rate = format->bitRate;
    codec->colorspace = matrix;
    codec->color_primaries = format->isBT601 ? AVCOL_PRI_SMPTE170M : AVCOL_PRI_BT709;
    codec->color_trc = format->isBT601 ? AVCOL_TRC_SMPTE170M : AVCOL_TRC_BT709;
    codec->color_range = format->isFullRange ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG;
    codec->profile = AV_PROFILE_H264_HIGH;
    codec->slices = format->width * format->height > MEOneThreadArea ? 4 : 1;
    codec->thread_count = codec->slices;
    codec->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    if (avcodec_open2(codec, codec->codec, NULL) < 0) return false;
    session->frame->format = codec->pix_fmt;
    session->frame->width = codec->width;
    session->frame->height = codec->height;
    return av_frame_get_buffer(session->frame, 0) == 0;
}

static bool MESessionPrepareSound(MESession *session, const MEAudioFormat *format) {
    static const double matrices[2][2][4] = {{{1}, {1, 1}}, {{0.5, 0.5}, {1, 0, 0, 1}}};
    AVCodecContext *codec = session->codec;
    AVChannelLayout input;
    av_channel_layout_default(&input, format->inputChannels);
    av_channel_layout_default(&codec->ch_layout, format->channels);
    codec->sample_rate = format->sampleRate;
    codec->sample_fmt = AV_SAMPLE_FMT_FLTP;
    codec->time_base = (AVRational){1, format->sampleRate};
    codec->bit_rate = format->bitRate;
    codec->profile = AV_PROFILE_AAC_LOW;
    codec->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    if (avcodec_open2(codec, codec->codec, NULL) < 0 || codec->frame_size <= 0) return false;
    if (swr_alloc_set_opts2(&session->resampler, &codec->ch_layout, codec->sample_fmt, codec->sample_rate, &input, AV_SAMPLE_FMT_FLT, format->inputSampleRate, 0, NULL) < 0
        || swr_set_matrix(session->resampler, matrices[format->inputChannels - 1][format->channels - 1], format->inputChannels) < 0
        || swr_init(session->resampler) < 0) return false;
    session->inputChannels = format->inputChannels;
    session->sounds = av_audio_fifo_alloc(codec->sample_fmt, format->channels, codec->frame_size);
    session->frame->format = codec->sample_fmt;
    session->frame->sample_rate = codec->sample_rate;
    session->frame->nb_samples = codec->frame_size;
    return session->sounds && av_channel_layout_copy(&session->frame->ch_layout, &codec->ch_layout) == 0 && av_frame_get_buffer(session->frame, 0) == 0;
}

MESession *MESessionOpenVideo(const MEVideoFormat *format) {
    if (format->width <= 0 || format->height <= 0 || format->timescale <= 0 || format->frameRate <= 0 || format->frameRateBase <= 0 || format->keyFrameInterval <= 0 || format->bitRate <= 0) return NULL;
    MESession *session = MESessionOpen("libopenh264");
    if (!session || MESessionPreparePicture(session, format)) return session;
    MESessionClose(session);
    return NULL;
}

MESession *MESessionOpenAudio(const MEAudioFormat *format) {
    if (format->inputChannels < 1 || format->inputChannels > 2 || format->channels < 1 || format->channels > 2 || format->inputSampleRate <= 0 || format->sampleRate <= 0 || format->bitRate <= 0) return NULL;
    MESession *session = MESessionOpen("aac");
    if (!session || MESessionPrepareSound(session, format)) return session;
    MESessionClose(session);
    return NULL;
}

const uint8_t *MESessionHeader(const MESession *session, int32_t *count) {
    *count = session->codec->extradata_size;
    return session->codec->extradata;
}

int32_t MESessionPrimingFrames(const MESession *session) { return session->codec->initial_padding; }

bool MESessionWritePicture(MESession *session, const uint8_t *planes, int64_t count, int64_t time) {
    AVCodecContext *codec = session->codec;
    AVFrame *frame = session->frame;
    uint8_t *source[4];
    int lines[4];
    if (session->sounds || session->isFinished || count != av_image_get_buffer_size(codec->pix_fmt, codec->width, codec->height, 1)) return false;
    if (av_image_fill_arrays(source, lines, planes, codec->pix_fmt, codec->width, codec->height, 1) < 0 || av_frame_make_writable(frame) < 0) return false;
    av_image_copy(frame->data, frame->linesize, (const uint8_t **)source, lines, codec->pix_fmt, codec->width, codec->height);
    frame->pts = time;
    return avcodec_send_frame(codec, frame) == 0;
}

static bool MESessionSendSound(MESession *session, int count) {
    AVFrame *frame = session->frame;
    if (av_frame_make_writable(frame) < 0) return false;
    frame->nb_samples = count;
    if (av_audio_fifo_read(session->sounds, (void **)frame->data, count) != count) return false;
    frame->pts = session->soundTime;
    session->soundTime += count;
    return avcodec_send_frame(session->codec, frame) == 0;
}

static bool MESessionConvertSound(MESession *session, const float *samples, int32_t frames) {
    const uint8_t *input = (const uint8_t *)samples;
    int64_t room = swr_get_out_samples(session->resampler, frames);
    if (room < 0 || room > MEMaximumSoundFrames) return false;
    if (room == 0) return true;
    uint8_t **output = NULL;
    if (av_samples_alloc_array_and_samples(&output, NULL, session->codec->ch_layout.nb_channels, (int)room, session->codec->sample_fmt, 0) < 0) return false;
    int count = swr_convert(session->resampler, output, (int)room, samples ? &input : NULL, frames);
    bool isKept = count >= 0 && av_audio_fifo_write(session->sounds, (void **)output, count) == count;
    av_freep(&output[0]);
    av_freep(&output);
    return isKept;
}

bool MESessionWriteSound(MESession *session, const float *samples, int32_t frames) {
    return session->sounds && !session->isFinished && frames > 0 && frames <= MEMaximumSoundFrames && MESessionConvertSound(session, samples, frames);
}

bool MESessionFinish(MESession *session) {
    if (session->isFinished) return false;
    session->isFinished = true;
    return !session->sounds || MESessionConvertSound(session, NULL, 0);
}

static int MESessionFeed(MESession *session) {
    int size = session->codec->frame_size, count = session->sounds ? av_audio_fifo_size(session->sounds) : 0;
    if (count > 0 && (count >= size || session->isFinished)) return MESessionSendSound(session, FFMIN(count, size)) ? 1 : -1;
    if (!session->isFinished) return 0;
    int result = avcodec_send_frame(session->codec, NULL);
    return result == 0 || result == AVERROR_EOF ? 1 : -1;
}

MERead MESessionRead(MESession *session, MEPacket *packet) {
    for (;;) {
        av_packet_unref(session->packet);
        int result = avcodec_receive_packet(session->codec, session->packet);
        if (result == AVERROR_EOF) return MEReadNothing;
        if (result == 0) {
            packet->bytes = session->packet->data;
            packet->count = session->packet->size;
            packet->time = session->packet->pts;
            packet->isKeyFrame = session->packet->flags & AV_PKT_FLAG_KEY;
            return MEReadPacket;
        }
        if (result != AVERROR(EAGAIN)) return MEReadFailed;
        int fed = MESessionFeed(session);
        if (fed <= 0) return fed < 0 ? MEReadFailed : MEReadNothing;
    }
}
