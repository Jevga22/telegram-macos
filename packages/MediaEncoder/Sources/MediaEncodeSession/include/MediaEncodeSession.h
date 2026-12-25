#ifndef MediaEncodeSession_h
#define MediaEncodeSession_h

#include <stdbool.h>
#include <stdint.h>

typedef struct MESession MESession;

typedef struct {
    int32_t width, height;
    int32_t frameRate, frameRateBase;
    int32_t keyFrameInterval;
    int32_t timescale;
    int64_t bitRate;
    bool isBT601, isFullRange;
} MEVideoFormat;

typedef struct {
    int32_t inputSampleRate, inputChannels;
    int32_t sampleRate, channels;
    int64_t bitRate;
} MEAudioFormat;

typedef struct {
    const uint8_t *bytes;
    int32_t count;
    int64_t time;
    bool isKeyFrame;
} MEPacket;

typedef enum { MEReadFailed = -1, MEReadNothing = 0, MEReadPacket = 1 } MERead;

MESession *MESessionOpenVideo(const MEVideoFormat *format);
MESession *MESessionOpenAudio(const MEAudioFormat *format);
void MESessionClose(MESession *session);

const uint8_t *MESessionHeader(const MESession *session, int32_t *count);
int32_t MESessionPrimingFrames(const MESession *session);

bool MESessionWritePicture(MESession *session, const uint8_t *planes, int64_t count, int64_t time);
bool MESessionWriteSound(MESession *session, const float *samples, int32_t frames);
bool MESessionFinish(MESession *session);
MERead MESessionRead(MESession *session, MEPacket *packet);

#endif
