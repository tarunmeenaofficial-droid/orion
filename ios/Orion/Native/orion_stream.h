// Thin C shim over moonlight-common-c so Swift never has to implement variadic or
// context-less C callbacks. One stream at a time (moonlight-common-c is a singleton).
#ifndef ORION_STREAM_H
#define ORION_STREAM_H
#include <stdint.h>
#include "Limelight.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    void* ctx;
    int (*videoSetup)(void* ctx, int videoFormat, int width, int height, int fps);
    void (*videoCleanup)(void* ctx);
    int (*submitDecodeUnit)(void* ctx, PDECODE_UNIT du);
    int (*audioInit)(void* ctx, int sampleRate, int channels, int streams, int coupledStreams, int samplesPerFrame,
                     const unsigned char* mapping);
    void (*audioCleanup)(void* ctx);
    void (*audioSample)(void* ctx, const char* data, int length);
    void (*stageFailed)(void* ctx, int stage, int errorCode);
    void (*connectionStarted)(void* ctx);
    void (*connectionTerminated)(void* ctx, int errorCode);
    void (*connectionStatus)(void* ctx, int status);
    void (*log)(void* ctx, const char* message);
} OrionStreamCallbacks;

typedef struct {
    const char* address;          // host IP/name used for the session
    const char* appVersion;       // <appversion> from /serverinfo
    const char* gfeVersion;       // <GfeVersion> (may be NULL)
    const char* rtspSessionUrl;   // <sessionUrl0> from /launch or /resume (may be NULL)
    int serverCodecModeSupport;   // <ServerCodecModeSupport>
    int width, height, fps;
    int bitrateKbps;
    int remote;                   // 1 = Internet/Tailscale path (smaller packets)
    int supportedVideoFormats;    // VIDEO_FORMAT_* mask
    int refreshRateX100;
    uint8_t riKey[16];
    uint32_t riKeyId;
} OrionStreamParams;

// Blocks until the connection is established or fails (call off the main thread).
// Returns 0 on success, otherwise a moonlight-common-c error code.
int orion_stream_start(const OrionStreamParams* p, const OrionStreamCallbacks* cb);
void orion_stream_stop(void);
void orion_stream_interrupt(void);

#ifdef __cplusplus
}
#endif
#endif
