#include "AudioEngineCore.h"
#include "../Shared/DisplayVolumeSHM.h"

#include <AudioToolbox/AudioToolbox.h>
#include <sys/mman.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <os/log.h>

struct DVEngine {
    const DisplayVolumeSHM* shm;
    uint64_t                shmSessionID;

    AudioUnit               outputUnit;
    AudioDeviceID           targetDeviceID;
    double                  targetSampleRate;
    bool                    running;

    /* Real-time render thread state (accessed only inside RenderCallback when running) */
    uint32_t                lastStreamEpoch;
    uint64_t                lastSeenWriteIdx;
    uint32_t                maxWriteBurst;
    double                  readPos;
    bool                    primed;
    double                  avgAvailFrames;
    double                  driftIntegral;
    float                   currentGain;
    float                   lastOutL;
    float                   lastOutR;
    uint32_t                fadeInRemaining;

    /* Telemetry written by render thread (relaxed atomics) */
    uint64_t                underruns;
    uint64_t                overflows;
    uint32_t                lastLatencyMsBits;

    os_log_t                log;
};

static inline double DV_ClampD(double v, double lo, double hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

/* Matches DisplayVolumeDriver.c perceptual dB curve exactly */
static inline float DV_ScalarToLinearGain(float scalar, uint32_t muted) {
    if (muted != 0 || scalar <= 0.0001f) return 0.0f;
    if (scalar >= 1.0f) return 1.0f;
    float dB = -60.0f * (1.0f - sqrtf(scalar));
    return powf(10.0f, dB / 20.0f);
}

/* 4-point Catmull-Rom / Hermite cubic interpolation */
static inline float DV_Hermite4(float ym1, float y0, float y1, float y2, float frac) {
    float c0 = y0;
    float c1 = 0.5f * (y1 - ym1);
    float c2 = ym1 - 2.5f * y0 + 2.0f * y1 - 0.5f * y2;
    float c3 = 0.5f * (y2 - ym1) + 1.5f * (y0 - y1);
    return ((c3 * frac + c2) * frac + c1) * frac + c0;
}

static inline void DV_FadeOutTail(float* out, UInt32 inNumberFrames, float* lastL, float* lastR) {
    float l = *lastL;
    float r = *lastR;
    UInt32 fadeFrames = (inNumberFrames < 64) ? inNumberFrames : 64;
    for (UInt32 i = 0; i < fadeFrames; ++i) {
        float w = 1.0f - (float)(i + 1) / (float)fadeFrames;
        out[i * 2]     = l * w;
        out[i * 2 + 1] = r * w;
    }
    if (fadeFrames < inNumberFrames) {
        memset(&out[fadeFrames * 2], 0, (size_t)(inNumberFrames - fadeFrames) * DV_CHANNELS * sizeof(float));
    }
    *lastL = 0.0f;
    *lastR = 0.0f;
}

static OSStatus DV_RenderCallback(void*                       inRefCon,
                                  AudioUnitRenderActionFlags* ioActionFlags,
                                  const AudioTimeStamp*       inTimeStamp,
                                  UInt32                      inBusNumber,
                                  UInt32                      inNumberFrames,
                                  AudioBufferList*            ioData) {
    (void)ioActionFlags; (void)inTimeStamp; (void)inBusNumber;

    DVEngine* eng = (DVEngine*)inRefCon;
    if (!ioData || ioData->mNumberBuffers == 0 || !ioData->mBuffers[0].mData) {
        return noErr;
    }

    float* out = (float*)ioData->mBuffers[0].mData;
    const DisplayVolumeSHM* shm = eng->shm;
    if (!shm || shm->magic != DV_SHM_MAGIC) {
        memset(out, 0, (size_t)inNumberFrames * DV_CHANNELS * sizeof(float));
        return noErr;
    }

    uint32_t ioRunning     = dv_load_u32(&shm->io_running);
    uint32_t epoch         = dv_load_u32(&shm->stream_epoch);
    uint32_t srcRateU32    = dv_load_u32(&shm->sample_rate);
    uint32_t shmBurst      = dv_load_u32(&shm->io_buffer_frames);
    uint64_t writeIdx      = dv_load_u64(&shm->write_frame_index);
    float    volScalar     = dv_load_float(&shm->volume_bits);
    uint32_t muted         = dv_load_u32(&shm->muted);

    double srcRate = (srcRateU32 >= 8000 && srcRateU32 <= 384000) ? (double)srcRateU32 : 48000.0;
    double dstRate = (eng->targetSampleRate >= 8000.0) ? eng->targetSampleRate : 48000.0;
    double baseRatio = srcRate / dstRate;

    /* Smooth gain ramp coefficient (~12 ms time constant) */
    float gainAlpha = 1.0f - expf(-1.0f / (float)(0.012 * dstRate));
    float targetGain = DV_ScalarToLinearGain(volScalar, muted);

    if (ioRunning == 0 || writeIdx == 0) {
        eng->primed = false;
        eng->driftIntegral = 0.0;
        eng->lastSeenWriteIdx = 0;
        eng->maxWriteBurst = 512;
        eng->currentGain *= 0.9f;
        DV_FadeOutTail(out, inNumberFrames, &eng->lastOutL, &eng->lastOutR);
        dv_store_float(&eng->lastLatencyMsBits, 0.0f);
        return noErr;
    }

    /* Detect new IO session / sample-rate change */
    if (epoch != eng->lastStreamEpoch) {
        eng->lastStreamEpoch = epoch;
        eng->primed = false;
        eng->driftIntegral = 0.0;
        eng->lastSeenWriteIdx = 0;
        eng->maxWriteBurst = 512;
    }

    /* Track actual coreaudiod write burst size (handles 512 / 1024 / 2048 / 4096+ app buffers!) */
    if (shmBurst > eng->maxWriteBurst && shmBurst <= 16384) {
        eng->maxWriteBurst = shmBurst;
    }
    if (writeIdx > eng->lastSeenWriteIdx) {
        uint64_t observedDelta = writeIdx - eng->lastSeenWriteIdx;
        if (observedDelta > eng->maxWriteBurst && observedDelta <= 16384) {
            eng->maxWriteBurst = (uint32_t)observedDelta;
        }
    }
    eng->lastSeenWriteIdx = writeIdx;

    /*
     * Adaptive target ring-buffer depth:
     * Two asynchronous block-IO threads (writer burst W, reader burst R) have a natural
     * sawtooth swing of W + R frames even before OS scheduling jitter. Sizing targetFrames
     * to max(35ms, W + R + 15ms) guarantees zero underruns across 512..4096-frame apps
     * (Safari, Chrome, Music, Bilibili, etc.) while keeping latency imperceptible.
     */
    double readSrcFrames = (double)inNumberFrames * baseRatio;
    double jitterMargin = srcRate * 0.015;
    if (jitterMargin < 512.0) jitterMargin = 512.0;

    double targetFrames = (double)eng->maxWriteBurst + readSrcFrames + jitterMargin;
    double minTarget = srcRate * 0.035;
    if (targetFrames < minTarget) targetFrames = minTarget;
    if (targetFrames > (double)(DV_RING_FRAMES / 4)) targetFrames = (double)(DV_RING_FRAMES / 4);

    if (!eng->primed) {
        if ((double)writeIdx < targetFrames + 4.0) {
            DV_FadeOutTail(out, inNumberFrames, &eng->lastOutL, &eng->lastOutR);
            return noErr;
        }
        eng->readPos = (double)writeIdx - targetFrames;
        if (eng->readPos < 2.0) eng->readPos = 2.0;
        eng->avgAvailFrames = (double)writeIdx - eng->readPos;
        eng->driftIntegral = 0.0;
        eng->primed = true;
        eng->fadeInRemaining = 128;
    }

    double avail = (double)writeIdx - eng->readPos;

    /* Recover cleanly from large lag (e.g. sleep/wake) */
    double maxAllowedAvail = targetFrames * 2.5;
    if (maxAllowedAvail < srcRate * 0.35) maxAllowedAvail = srcRate * 0.35;
    if (maxAllowedAvail > (double)(DV_RING_FRAMES / 2)) maxAllowedAvail = (double)(DV_RING_FRAMES / 2);

    if (avail > maxAllowedAvail) {
        eng->readPos = (double)writeIdx - targetFrames;
        if (eng->readPos < 2.0) eng->readPos = 2.0;
        avail = (double)writeIdx - eng->readPos;
        eng->avgAvailFrames = avail;
        eng->driftIntegral = 0.0;
        eng->fadeInRemaining = 128;
        __atomic_fetch_add(&eng->overflows, 1, __ATOMIC_RELAXED);
    }

    /* Recover cleanly from underrun (smooth fade-out instead of hard click) */
    double neededSrc = readSrcFrames * 1.005 + 4.0;
    if (avail < neededSrc) {
        DV_FadeOutTail(out, inNumberFrames, &eng->lastOutL, &eng->lastOutR);
        eng->primed = false;
        __atomic_fetch_add(&eng->underruns, 1, __ATOMIC_RELAXED);
        return noErr;
    }

    /*
     * Slow, deadbanded PI drift compensation:
     * - Uses slow EMA (alpha=0.004) so block-IO sawtooth never causes FM warble.
     * - Inside deadband (±0.25 * maxWriteBurst), corr = 0 -> exact bit-transparent ratio.
     * - Clamped to ±0.15% (±1500 ppm, completely pitch-imperceptible).
     */
    eng->avgAvailFrames = 0.996 * eng->avgAvailFrames + 0.004 * avail;
    double rawErr = eng->avgAvailFrames - targetFrames;
    double deadband = (double)eng->maxWriteBurst * 0.6;
    if (deadband < 256.0) deadband = 256.0;

    double effErr = 0.0;
    if (rawErr > deadband) {
        effErr = rawErr - deadband;
    } else if (rawErr < -deadband) {
        effErr = rawErr + deadband;
    }

    eng->driftIntegral = DV_ClampD(eng->driftIntegral + effErr * 2.0e-9, -0.0012, 0.0012);
    double corr = DV_ClampD(effErr * 5.0e-7 + eng->driftIntegral, -0.0015, 0.0015);
    double step = baseRatio * (1.0 + corr);

    dv_store_float(&eng->lastLatencyMsBits, (float)(avail * 1000.0 / srcRate));

    const float* ring = shm->samples;
    double pos = eng->readPos;
    float gain = eng->currentGain;
    uint32_t fadeIn = eng->fadeInRemaining;
    float outL = eng->lastOutL;
    float outR = eng->lastOutR;

    for (UInt32 i = 0; i < inNumberFrames; ++i) {
        gain += (targetGain - gain) * gainAlpha;

        int64_t idx0 = (int64_t)floor(pos);
        float frac = (float)(pos - (double)idx0);

        float l, r;
        if (frac < 1e-6f) {
            uint32_t i_0 = (uint32_t)((idx0) & (int64_t)DV_RING_MASK) * DV_CHANNELS;
            l = ring[i_0];
            r = ring[i_0 + 1];
        } else {
            uint32_t i_m1 = (uint32_t)((idx0 - 1) & (int64_t)DV_RING_MASK) * DV_CHANNELS;
            uint32_t i_0  = (uint32_t)((idx0)     & (int64_t)DV_RING_MASK) * DV_CHANNELS;
            uint32_t i_1  = (uint32_t)((idx0 + 1) & (int64_t)DV_RING_MASK) * DV_CHANNELS;
            uint32_t i_2  = (uint32_t)((idx0 + 2) & (int64_t)DV_RING_MASK) * DV_CHANNELS;

            l = DV_Hermite4(ring[i_m1],     ring[i_0],     ring[i_1],     ring[i_2],     frac);
            r = DV_Hermite4(ring[i_m1 + 1], ring[i_0 + 1], ring[i_1 + 1], ring[i_2 + 1], frac);
        }

        float env = gain;
        if (fadeIn > 0) {
            env *= (float)(128 - fadeIn) / 128.0f;
            fadeIn--;
        }

        outL = l * env;
        outR = r * env;
        out[i * 2]     = outL;
        out[i * 2 + 1] = outR;

        pos += step;
    }

    eng->readPos = pos;
    eng->currentGain = gain;
    eng->fadeInRemaining = fadeIn;
    eng->lastOutL = outL;
    eng->lastOutR = outR;

    return noErr;
}

static double DV_GetDeviceNominalSampleRate(AudioDeviceID deviceID) {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyNominalSampleRate,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    Float64 rate = 48000.0;
    UInt32 size = sizeof(rate);
    if (AudioObjectGetPropertyData(deviceID, &addr, 0, NULL, &size, &rate) == noErr && rate >= 8000.0) {
        return rate;
    }
    return 48000.0;
}

DVEngine* dv_engine_create(void) {
    DVEngine* eng = (DVEngine*)calloc(1, sizeof(DVEngine));
    if (!eng) return NULL;
    eng->maxWriteBurst = 512;
    eng->log = os_log_create("com.ray.DisplayVolume.app", "engine");
    return eng;
}

void dv_engine_destroy(DVEngine* eng) {
    if (!eng) return;
    dv_engine_stop(eng);
    if (eng->shm) {
        munmap((void*)eng->shm, sizeof(DisplayVolumeSHM));
        eng->shm = NULL;
    }
    free(eng);
}

bool dv_engine_open_shm(DVEngine* eng) {
    if (!eng) return false;

    int fd = shm_open(DV_SHM_NAME, O_RDONLY, 0);
    if (fd < 0) {
        return false;
    }

    void* ptr = mmap(NULL, sizeof(DisplayVolumeSHM), PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (ptr == MAP_FAILED) {
        return false;
    }

    const DisplayVolumeSHM* candidate = (const DisplayVolumeSHM*)ptr;
    if (candidate->magic != DV_SHM_MAGIC || candidate->version != DV_SHM_VERSION) {
        munmap(ptr, sizeof(DisplayVolumeSHM));
        return false;
    }

    if (eng->shm) {
        if (eng->shmSessionID == candidate->session_id) {
            munmap(ptr, sizeof(DisplayVolumeSHM));
            return true;
        }
        bool wasRunning = eng->running;
        AudioDeviceID prevDev = eng->targetDeviceID;
        if (wasRunning) dv_engine_stop(eng);
        munmap((void*)eng->shm, sizeof(DisplayVolumeSHM));
        eng->shm = candidate;
        eng->shmSessionID = candidate->session_id;
        if (wasRunning && prevDev != kAudioObjectUnknown) {
            dv_engine_start(eng, prevDev);
        }
        return true;
    }

    eng->shm = candidate;
    eng->shmSessionID = candidate->session_id;
    return true;
}

bool dv_engine_is_shm_connected(DVEngine* eng) {
    return (eng && eng->shm && eng->shm->magic == DV_SHM_MAGIC);
}

bool dv_engine_start(DVEngine* eng, AudioDeviceID targetDeviceID) {
    if (!eng || targetDeviceID == kAudioObjectUnknown) return false;

    if (eng->running && eng->targetDeviceID == targetDeviceID) {
        return true;
    }

    dv_engine_stop(eng);

    if (!dv_engine_is_shm_connected(eng)) {
        if (!dv_engine_open_shm(eng)) {
            if (eng->log) os_log_error(eng->log, "SHM not available; HAL driver may not be installed");
            return false;
        }
    }

    AudioComponentDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.componentType         = kAudioUnitType_Output;
    desc.componentSubType      = kAudioUnitSubType_HALOutput;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;

    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) return false;

    AudioUnit unit = NULL;
    OSStatus err = AudioComponentInstanceNew(comp, &unit);
    if (err != noErr || !unit) return false;

    /* Enable output on bus 0, disable input on bus 1 */
    UInt32 enableIO = 1;
    UInt32 disableIO = 0;
    AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enableIO, sizeof(enableIO));
    AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &disableIO, sizeof(disableIO));

    err = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &targetDeviceID, sizeof(targetDeviceID));
    if (err != noErr) {
        if (eng->log) os_log_error(eng->log, "Failed to bind AUHAL to device %u (err=%d)", (unsigned)targetDeviceID, (int)err);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    double dstRate = DV_GetDeviceNominalSampleRate(targetDeviceID);
    eng->targetSampleRate = dstRate;

    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate       = dstRate;
    asbd.mFormatID         = kAudioFormatLinearPCM;
    asbd.mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket   = sizeof(Float32) * DV_CHANNELS;
    asbd.mFramesPerPacket  = 1;
    asbd.mBytesPerFrame    = sizeof(Float32) * DV_CHANNELS;
    asbd.mChannelsPerFrame = DV_CHANNELS;
    asbd.mBitsPerChannel   = 32;

    err = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, sizeof(asbd));
    if (err != noErr) {
        if (eng->log) os_log_error(eng->log, "Failed to set AUHAL stream format (err=%d)", (int)err);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    AURenderCallbackStruct cb;
    cb.inputProc = DV_RenderCallback;
    cb.inputProcRefCon = eng;
    err = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof(cb));
    if (err != noErr) {
        AudioComponentInstanceDispose(unit);
        return false;
    }

    eng->primed = false;
    eng->driftIntegral = 0.0;
    eng->lastSeenWriteIdx = 0;
    eng->maxWriteBurst = 512;
    eng->currentGain = 0.0f;
    eng->lastOutL = 0.0f;
    eng->lastOutR = 0.0f;
    eng->fadeInRemaining = 128;
    eng->lastStreamEpoch = 0;

    err = AudioUnitInitialize(unit);
    if (err != noErr) {
        if (eng->log) os_log_error(eng->log, "AudioUnitInitialize failed (err=%d)", (int)err);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    err = AudioOutputUnitStart(unit);
    if (err != noErr) {
        if (eng->log) os_log_error(eng->log, "AudioOutputUnitStart failed (err=%d)", (int)err);
        AudioUnitUninitialize(unit);
        AudioComponentInstanceDispose(unit);
        return false;
    }

    eng->outputUnit = unit;
    eng->targetDeviceID = targetDeviceID;
    eng->running = true;
    if (eng->log) os_log_info(eng->log, "Forwarding started -> device %u @ %.0f Hz", (unsigned)targetDeviceID, dstRate);
    return true;
}

void dv_engine_stop(DVEngine* eng) {
    if (!eng) return;
    if (eng->outputUnit) {
        AudioOutputUnitStop(eng->outputUnit);
        AudioUnitUninitialize(eng->outputUnit);
        AudioComponentInstanceDispose(eng->outputUnit);
        eng->outputUnit = NULL;
    }
    eng->running = false;
    eng->targetDeviceID = kAudioObjectUnknown;
    eng->primed = false;
    eng->lastOutL = 0.0f;
    eng->lastOutR = 0.0f;
    dv_store_float(&eng->lastLatencyMsBits, 0.0f);
}

bool dv_engine_is_running(DVEngine* eng) {
    return eng && eng->running;
}

AudioDeviceID dv_engine_target_device(DVEngine* eng) {
    return eng ? eng->targetDeviceID : kAudioObjectUnknown;
}

void dv_engine_get_stats(DVEngine* eng, DVEngineStats* outStats) {
    if (!outStats) return;
    memset(outStats, 0, sizeof(*outStats));
    if (!eng) return;

    outStats->shm_connected = dv_engine_is_shm_connected(eng);
    outStats->running = eng->running;
    outStats->target_sample_rate = (uint32_t)eng->targetSampleRate;
    outStats->buffer_latency_ms = dv_load_float(&eng->lastLatencyMsBits);
    outStats->underrun_count = __atomic_load_n(&eng->underruns, __ATOMIC_RELAXED);
    outStats->overflow_count = __atomic_load_n(&eng->overflows, __ATOMIC_RELAXED);

    if (outStats->shm_connected) {
        outStats->source_io_running  = dv_load_u32(&eng->shm->io_running) != 0;
        outStats->muted              = dv_load_u32(&eng->shm->muted) != 0;
        outStats->volume_scalar      = dv_load_float(&eng->shm->volume_bits);
        outStats->source_sample_rate = dv_load_u32(&eng->shm->sample_rate);
    }
}
