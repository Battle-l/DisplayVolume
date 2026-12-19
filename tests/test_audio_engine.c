#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <math.h>

#include "../Shared/DisplayVolumeSHM.h"
#include "../App/AudioEngineCore.c"

static int run_case(double srcRate, double dstRate, uint32_t wChunk, uint32_t rChunk,
                    double initPhaseMs, double jitterMs, double driftPpm, bool setShmBurst) {
    DisplayVolumeSHM* shm = calloc(1, sizeof(DisplayVolumeSHM));
    shm->magic = DV_SHM_MAGIC;
    shm->version = DV_SHM_VERSION;
    shm->session_id = 1;
    shm->channels = 2;
    dv_store_u32(&shm->sample_rate, (uint32_t)srcRate);
    dv_store_float(&shm->volume_bits, 1.0f);
    dv_store_u32(&shm->muted, 0);
    dv_store_u32(&shm->io_running, 1);
    dv_store_u32(&shm->stream_epoch, 1);

    DVEngine eng;
    memset(&eng, 0, sizeof(eng));
    eng.shm = shm;
    eng.targetSampleRate = dstRate;
    eng.maxWriteBurst = 512;
    eng.running = true;

    double freq = 440.0;
    uint64_t writeIdx = 0;
    double srcTime = 0.0;
    double dstTime = initPhaseMs / 1000.0;
    double dstClockScale = 1.0 + driftPpm * 1e-6;

    int numBlocks = 300;
    float* outBuf = calloc((size_t)rChunk * 2, sizeof(float));
    float* captured = calloc((size_t)numBlocks * rChunk, sizeof(float));
    size_t capLen = 0;

    uint32_t rng = 12345;
    int blocksRun = 0;
    while (blocksRun < numBlocks) {
        rng = rng * 1664525u + 1013904223u;
        double jit = ((double)(rng >> 16) / 65535.0 - 0.5) * 2.0 * (jitterMs / 1000.0);
        if (srcTime + jit <= dstTime) {
            for (uint32_t i = 0; i < wChunk; ++i) {
                double t = (double)(writeIdx + i) / srcRate;
                float s = (float)sin(2.0 * M_PI * freq * t);
                uint32_t pos = (uint32_t)((writeIdx + i) & DV_RING_MASK);
                shm->samples[pos * 2]     = s;
                shm->samples[pos * 2 + 1] = s;
            }
            writeIdx += wChunk;
            if (setShmBurst) dv_store_u32(&shm->io_buffer_frames, wChunk);
            dv_store_u64(&shm->write_frame_index, writeIdx);
            srcTime += (double)wChunk / srcRate;
        } else {
            AudioBufferList abl;
            abl.mNumberBuffers = 1;
            abl.mBuffers[0].mNumberChannels = 2;
            abl.mBuffers[0].mDataByteSize = rChunk * 2 * sizeof(float);
            abl.mBuffers[0].mData = outBuf;
            AudioUnitRenderActionFlags flags = 0;
            AudioTimeStamp ts;
            memset(&ts, 0, sizeof(ts));
            DV_RenderCallback(&eng, &flags, &ts, 0, rChunk, &abl);
            for (uint32_t i = 0; i < rChunk; ++i) {
                captured[capLen++] = outBuf[i * 2];
            }
            dstTime += ((double)rChunk / dstRate) * dstClockScale;
            blocksRun++;
        }
    }

    size_t start = capLen / 2;
    size_t N = capLen - start;
    double expMaxDiff = 2.0 * M_PI * freq / dstRate;
    int glitches = 0, zeroRuns = 0, curZ = 0;
    for (size_t i = start; i < capLen; ++i) {
        if (fabsf(captured[i]) < 1e-6f) {
            curZ++;
            if (curZ == 16) zeroRuns++;
        } else curZ = 0;
        if (i > start && fabs(captured[i] - captured[i - 1]) > expMaxDiff * 2.5) glitches++;
    }

    double sSum = 0, cSum = 0;
    for (size_t i = 0; i < N; ++i) {
        double ph = 2.0 * M_PI * freq * ((double)i / dstRate);
        sSum += captured[start + i] * sin(ph);
        cSum += captured[start + i] * cos(ph);
    }
    double a = 2.0 * sSum / (double)N, b = 2.0 * cSum / (double)N;
    double fundPow = 0.5 * (a * a + b * b) * (double)N, errPow = 0;
    for (size_t i = 0; i < N; ++i) {
        double ph = 2.0 * M_PI * freq * ((double)i / dstRate);
        double e = captured[start + i] - (a * sin(ph) + b * cos(ph));
        errPow += e * e;
    }
    double thdn = 10.0 * log10((errPow + 1e-18) / (fundPow + 1e-18));

    bool ok = (eng.underruns == 0 && eng.overflows == 0 && zeroRuns == 0 && glitches == 0 &&
               (fabs(driftPpm) > 1.0 || thdn < -55.0));

    printf("[%.0f->%.0f w=%4u r=%4u ph=%4.1fms jit=%3.1fms drift=%+4.0fppm] u=%llu o=%llu z=%d g=%d THD+N=%6.1f dB %s\n",
           srcRate, dstRate, wChunk, rChunk, initPhaseMs, jitterMs, driftPpm,
           eng.underruns, eng.overflows, zeroRuns, glitches, thdn, ok ? "PASS" : "FAIL");

    free(outBuf); free(captured); free(shm);
    return ok ? 0 : 1;
}

static int run_long_drift_case(double srcRate, double dstRate, uint32_t wChunk, uint32_t rChunk,
                               double jitterMs, double driftPpm, int durationSec) {
    DisplayVolumeSHM* shm = calloc(1, sizeof(DisplayVolumeSHM));
    shm->magic = DV_SHM_MAGIC;
    shm->version = DV_SHM_VERSION;
    shm->session_id = 1;
    shm->channels = 2;
    dv_store_u32(&shm->sample_rate, (uint32_t)srcRate);
    dv_store_float(&shm->volume_bits, 1.0f);
    dv_store_u32(&shm->muted, 0);
    dv_store_u32(&shm->io_running, 1);
    dv_store_u32(&shm->stream_epoch, 1);

    DVEngine eng;
    memset(&eng, 0, sizeof(eng));
    eng.shm = shm;
    eng.targetSampleRate = dstRate;
    eng.maxWriteBurst = 512;
    eng.running = true;

    uint64_t writeIdx = 0;
    double srcTime = 0.0;
    double dstTime = 0.003;
    double dstClockScale = 1.0 + driftPpm * 1e-6;
    int totalBlocks = (int)(((double)durationSec * dstRate) / (double)rChunk);
    float* outBuf = calloc((size_t)rChunk * 2, sizeof(float));

    uint32_t rng = 67891u;
    double minAvail = 1e12, maxAvail = -1e12;
    int blocksRun = 0;
    while (blocksRun < totalBlocks) {
        rng = rng * 1664525u + 1013904223u;
        double jit = ((double)(rng >> 16) / 65535.0 - 0.5) * 2.0 * (jitterMs / 1000.0);
        if (srcTime + jit <= dstTime) {
            for (uint32_t i = 0; i < wChunk; ++i) {
                uint32_t pos = (uint32_t)((writeIdx + i) & DV_RING_MASK);
                float s = (float)sin(2.0 * M_PI * 440.0 * ((double)(writeIdx + i) / srcRate));
                shm->samples[pos * 2]     = s;
                shm->samples[pos * 2 + 1] = s;
            }
            writeIdx += wChunk;
            dv_store_u32(&shm->io_buffer_frames, wChunk);
            dv_store_u64(&shm->write_frame_index, writeIdx);
            srcTime += (double)wChunk / srcRate;
        } else {
            AudioBufferList abl;
            abl.mNumberBuffers = 1;
            abl.mBuffers[0].mNumberChannels = 2;
            abl.mBuffers[0].mDataByteSize = rChunk * 2 * sizeof(float);
            abl.mBuffers[0].mData = outBuf;
            AudioUnitRenderActionFlags flags = 0;
            AudioTimeStamp ts;
            memset(&ts, 0, sizeof(ts));
            DV_RenderCallback(&eng, &flags, &ts, 0, rChunk, &abl);
            if (eng.primed && blocksRun > 200) {
                double av = (double)writeIdx - eng.readPos;
                if (av < minAvail) minAvail = av;
                if (av > maxAvail) maxAvail = av;
            }
            dstTime += ((double)rChunk / dstRate) * dstClockScale;
            blocksRun++;
        }
    }

    double neededSrc = ((double)rChunk * (srcRate / dstRate)) * 1.005 + 4.0;
    bool ok = (eng.underruns == 0 && eng.overflows == 0 && minAvail > neededSrc);

    printf("[LONG %4ds %.0f->%.0f w=%4u r=%4u jit=%3.1fms drift=%+5.0fppm] u=%llu o=%llu avail=[%4.0f..%4.0f] avg=%4.0f int=%+.6f %s\n",
           durationSec, srcRate, dstRate, wChunk, rChunk, jitterMs, driftPpm,
           eng.underruns, eng.overflows, minAvail, maxAvail, eng.avgAvail2, eng.driftIntegral,
           ok ? "PASS" : "FAIL");

    free(outBuf);
    free(shm);
    return ok ? 0 : 1;
}

int main(void) {
    int fails = 0;
    fails += run_case(48000, 48000,  512,  512, 0.0, 0.5,    0.0, true);
    fails += run_case(48000, 48000,  512,  256, 0.0, 0.5,    0.0, true);
    fails += run_case(48000, 48000, 1024,  512, 0.0, 0.5,    0.0, true);
    fails += run_case(48000, 48000, 2048,  512, 0.0, 0.5,    0.0, true);
    fails += run_case(48000, 48000, 4096,  512, 0.0, 0.5,    0.0, true);
    fails += run_case(48000, 48000, 2048,  512, 0.0, 0.5,    0.0, false); /* Legacy driver fallback */
    fails += run_case(48000, 48000, 4096,  512, 0.0, 0.5,    0.0, false); /* Legacy driver fallback */
    fails += run_case(48000, 48000,  512, 1024, 0.0, 0.5,    0.0, true);
    fails += run_case(44100, 48000,  512,  512, 5.0, 1.0,    0.0, true);
    fails += run_case(48000, 48000,  512,  512, 3.0, 2.0, -100.0, true);
    fails += run_case(48000, 48000,  512,  512, 7.0, 2.0, +100.0, true);

    /* Long-duration clock-drift stability regression tests (30-60 min simulated playback) */
    fails += run_long_drift_case(48000, 48000,  512, 512, 1.5, +150.0, 1800);
    fails += run_long_drift_case(48000, 48000,  512, 512, 1.5, -150.0, 1800);
    fails += run_long_drift_case(48000, 48000, 4096, 512, 1.5, +150.0, 3600);
    fails += run_long_drift_case(48000, 48000, 4096, 512, 1.5, -150.0, 3600);
    fails += run_long_drift_case(48000, 48000, 4096, 256, 1.5, -150.0, 1800);
    fails += run_long_drift_case(48000, 48000,  512, 512, 2.0, +500.0, 1800);
    fails += run_long_drift_case(48000, 48000,  512, 512, 2.0, -500.0, 1800);
    return fails ? 1 : 0;
}
