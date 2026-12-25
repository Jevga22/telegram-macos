#include "MediaEncodeChecks.h"

#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/imgutils.h>

struct MCTrack {
    AVFormatContext *file;
    AVCodecContext *codec;
    AVPacket *packet;
    AVFrame *frame;
    int stream;
    bool isAtEnd;
};

void MCTrackClose(MCTrack *track) {
    if (!track) return;
    avformat_close_input(&track->file);
    avcodec_free_context(&track->codec);
    av_packet_free(&track->packet);
    av_frame_free(&track->frame);
    av_free(track);
}

MCTrack *MCTrackOpen(const char *path, bool isVideo, MCTrackInfo *info) {
    MCTrack *track = av_mallocz(sizeof(MCTrack));
    const AVCodec *codec = NULL;
    if (!track) return NULL;
    track->packet = av_packet_alloc();
    track->frame = av_frame_alloc();
    if (!track->packet || !track->frame || avformat_open_input(&track->file, path, NULL, NULL) < 0 || avformat_find_stream_info(track->file, NULL) < 0
        || (track->stream = av_find_best_stream(track->file, isVideo ? AVMEDIA_TYPE_VIDEO : AVMEDIA_TYPE_AUDIO, -1, -1, &codec, 0)) < 0
        || !(track->codec = avcodec_alloc_context3(codec))) goto failed;
    AVStream *stream = track->file->streams[track->stream];
    if (avcodec_parameters_to_context(track->codec, stream->codecpar) < 0) goto failed;
    track->codec->pkt_timebase = stream->time_base;
    if (avcodec_open2(track->codec, codec, NULL) < 0) goto failed;
    const AVCodecParameters *format = stream->codecpar;
    *info = (MCTrackInfo){
        .width = format->width, .height = format->height, .matrix = format->color_space, .primaries = format->color_primaries, .transfer = format->color_trc,
        .profile = format->profile, .isFullRange = format->color_range == AVCOL_RANGE_JPEG, .sampleRate = format->sample_rate, .channels = format->ch_layout.nb_channels,
        .duration = stream->duration * av_q2d(stream->time_base),
    };
    return track;
failed:
    MCTrackClose(track);
    return NULL;
}

static bool MCTrackNext(MCTrack *track, double *time) {
    for (;;) {
        int result = avcodec_receive_frame(track->codec, track->frame);
        if (result == 0) {
            *time = track->frame->pts * av_q2d(track->file->streams[track->stream]->time_base);
            return true;
        }
        if (result != AVERROR(EAGAIN) || track->isAtEnd) return false;
        do {
            av_packet_unref(track->packet);
            track->isAtEnd = av_read_frame(track->file, track->packet) < 0;
        } while (!track->isAtEnd && track->packet->stream_index != track->stream);
        if (avcodec_send_packet(track->codec, track->isAtEnd ? NULL : track->packet) < 0) return false;
    }
}

bool MCTrackNextPicture(MCTrack *track, uint8_t *planes, int64_t count, double *time, bool *isKeyFrame) {
    if (!MCTrackNext(track, time)) return false;
    const AVFrame *frame = track->frame;
    enum AVPixelFormat format = frame->format == AV_PIX_FMT_YUVJ420P ? AV_PIX_FMT_YUV420P : frame->format;
    *isKeyFrame = frame->flags & AV_FRAME_FLAG_KEY;
    return format == AV_PIX_FMT_YUV420P
        && av_image_copy_to_buffer(planes, (int)count, (const uint8_t *const *)frame->data, frame->linesize, format, frame->width, frame->height, 1) == count;
}

int32_t MCTrackNextSound(MCTrack *track, float *samples, int32_t maximumFrames, double *time) {
    if (!MCTrackNext(track, time)) return 0;
    const AVFrame *frame = track->frame;
    int channels = frame->ch_layout.nb_channels;
    if (frame->format != AV_SAMPLE_FMT_FLTP || frame->nb_samples > maximumFrames) return -1;
    for (int index = 0; index < frame->nb_samples * channels; index++) samples[index] = ((const float *)frame->extended_data[index % channels])[index / channels];
    return frame->nb_samples;
}
