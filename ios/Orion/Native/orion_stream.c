#include "orion_stream.h"

#include <stdarg.h>
#include <stdio.h>
#include <string.h>

static OrionStreamCallbacks g_cb;

static int drSetup(int videoFormat, int width, int height, int redrawRate, void* context, int drFlags) {
    (void)context; (void)drFlags;
    return g_cb.videoSetup ? g_cb.videoSetup(g_cb.ctx, videoFormat, width, height, redrawRate) : 0;
}
static void drCleanup(void) { if (g_cb.videoCleanup) g_cb.videoCleanup(g_cb.ctx); }
static int drSubmit(PDECODE_UNIT du) { return g_cb.submitDecodeUnit ? g_cb.submitDecodeUnit(g_cb.ctx, du) : DR_OK; }

static int arInit(int audioConfiguration, const POPUS_MULTISTREAM_CONFIGURATION c, void* context, int arFlags) {
    (void)audioConfiguration; (void)context; (void)arFlags;
    return g_cb.audioInit ? g_cb.audioInit(g_cb.ctx, c->sampleRate, c->channelCount, c->streams, c->coupledStreams,
                                           c->samplesPerFrame, c->mapping) : 0;
}
static void arCleanup(void) { if (g_cb.audioCleanup) g_cb.audioCleanup(g_cb.ctx); }
static void arSample(char* data, int length) { if (g_cb.audioSample) g_cb.audioSample(g_cb.ctx, data, length); }

static void clStageFailed(int stage, int err) { if (g_cb.stageFailed) g_cb.stageFailed(g_cb.ctx, stage, err); }
static void clStarted(void) { if (g_cb.connectionStarted) g_cb.connectionStarted(g_cb.ctx); }
static void clTerminated(int err) { if (g_cb.connectionTerminated) g_cb.connectionTerminated(g_cb.ctx, err); }
static void clStatus(int s) { if (g_cb.connectionStatus) g_cb.connectionStatus(g_cb.ctx, s); }
static void clLog(const char* fmt, ...) {
    if (!g_cb.log) return;
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    g_cb.log(g_cb.ctx, buf);
}

int orion_stream_start(const OrionStreamParams* p, const OrionStreamCallbacks* cb) {
    g_cb = *cb;
    SERVER_INFORMATION si;
    LiInitializeServerInformation(&si);
    si.address = p->address;
    si.serverInfoAppVersion = p->appVersion;
    si.serverInfoGfeVersion = p->gfeVersion;
    si.rtspSessionUrl = p->rtspSessionUrl;
    si.serverCodecModeSupport = p->serverCodecModeSupport;

    STREAM_CONFIGURATION sc;
    LiInitializeStreamConfiguration(&sc);
    sc.width = p->width;
    sc.height = p->height;
    sc.fps = p->fps;
    sc.bitrate = p->bitrateKbps;
    sc.streamingRemotely = p->remote ? STREAM_CFG_REMOTE : STREAM_CFG_AUTO;
    sc.packetSize = p->remote ? 1024 : 1392;
    sc.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
    sc.supportedVideoFormats = p->supportedVideoFormats;
    sc.clientRefreshRateX100 = p->refreshRateX100;
    sc.colorSpace = COLORSPACE_REC_709;
    sc.colorRange = COLOR_RANGE_LIMITED;
    sc.encryptionFlags = ENCFLG_ALL;
    memcpy(sc.remoteInputAesKey, p->riKey, 16);
    memset(sc.remoteInputAesIv, 0, 16);
    uint32_t idBE = ((p->riKeyId & 0xff) << 24) | ((p->riKeyId & 0xff00) << 8) | ((p->riKeyId >> 8) & 0xff00) | (p->riKeyId >> 24);
    memcpy(sc.remoteInputAesIv, &idBE, 4);

    CONNECTION_LISTENER_CALLBACKS cl;
    LiInitializeConnectionCallbacks(&cl);
    cl.stageFailed = clStageFailed;
    cl.connectionStarted = clStarted;
    cl.connectionTerminated = clTerminated;
    cl.connectionStatusUpdate = clStatus;
    cl.logMessage = clLog;

    DECODER_RENDERER_CALLBACKS dr;
    LiInitializeVideoCallbacks(&dr);
    dr.setup = drSetup;
    dr.cleanup = drCleanup;
    dr.submitDecodeUnit = drSubmit;
    // Direct submit: frames go straight into the app's own 2-frame decode queue (VideoRenderer),
    // not moonlight's deeper one. On a lost frame moonlight asks the PC for a keyframe (H.264) or a
    // reference-frame invalidation (HEVC: repairs loss without a big keyframe).
    // Intra refresh: the PC refreshes the picture in thin stripes instead of periodic full
    // keyframes, so there are no bitrate spikes that make Wi-Fi stutter (NVENC; ignored otherwise).
    dr.capabilities = CAPABILITY_DIRECT_SUBMIT | CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC |
                      CAPABILITY_REFERENCE_FRAME_INVALIDATION_AV1 | CAPABILITY_INTRA_REFRESH;

    AUDIO_RENDERER_CALLBACKS ar;
    LiInitializeAudioCallbacks(&ar);
    ar.init = arInit;
    ar.cleanup = arCleanup;
    ar.decodeAndPlaySample = arSample;
    ar.capabilities = CAPABILITY_DIRECT_SUBMIT | CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION;

    return LiStartConnection(&si, &sc, &cl, &dr, &ar, NULL, 0, NULL, 0);
}

void orion_stream_stop(void) { LiStopConnection(); }
void orion_stream_interrupt(void) { LiInterruptConnection(); }
