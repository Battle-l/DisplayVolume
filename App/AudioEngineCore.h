#ifndef DV_AUDIO_ENGINE_CORE_H
#define DV_AUDIO_ENGINE_CORE_H

#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DVEngine DVEngine;

typedef struct DVEngineStats {
    bool     shm_connected;
    bool     running;
    bool     source_io_running;
    bool     muted;
    float    volume_scalar;
    uint32_t source_sample_rate;
    uint32_t target_sample_rate;
    float    buffer_latency_ms;
    uint64_t underrun_count;
    uint64_t overflow_count;
} DVEngineStats;

DVEngine* dv_engine_create(void);
void      dv_engine_destroy(DVEngine* eng);

/* Connect (or reconnect) read-only to the HAL driver's POSIX shared memory */
bool      dv_engine_open_shm(DVEngine* eng);
bool      dv_engine_is_shm_connected(DVEngine* eng);
uint64_t  dv_engine_shm_session_id(DVEngine* eng);

/* Start / stop forwarding audio from SHM to the specified CoreAudio output device */
bool      dv_engine_start(DVEngine* eng, AudioDeviceID targetDeviceID);
void      dv_engine_stop(DVEngine* eng);
bool      dv_engine_is_running(DVEngine* eng);
AudioDeviceID dv_engine_target_device(DVEngine* eng);

/* Read current telemetry snapshot (thread-safe) */
void      dv_engine_get_stats(DVEngine* eng, DVEngineStats* outStats);

#ifdef __cplusplus
}
#endif

#endif /* DV_AUDIO_ENGINE_CORE_H */
