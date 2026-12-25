#ifndef MediaEncodeChecks_h
#define MediaEncodeChecks_h

#include <stdbool.h>
#include <stdint.h>

typedef struct MCTrack MCTrack;

typedef struct {
    int32_t width, height, matrix, primaries, transfer, profile;
    bool isFullRange;
    int32_t sampleRate, channels;
    double duration;
} MCTrackInfo;

MCTrack *MCTrackOpen(const char *path, bool isVideo, MCTrackInfo *info);
void MCTrackClose(MCTrack *track);
bool MCTrackNextPicture(MCTrack *track, uint8_t *planes, int64_t count, double *time, bool *isKeyFrame);
int32_t MCTrackNextSound(MCTrack *track, float *samples, int32_t maximumFrames, double *time);

#endif
