#ifndef DISPLAY_VOLUME_SHM_H
#define DISPLAY_VOLUME_SHM_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* POSIX shared memory name (must be <= 31 chars on macOS) */
#define DV_SHM_NAME             "/dispvol_shm_v1"
#define DV_SHM_MAGIC            0x44564F4Cu /* 'DVOL' */
#define DV_SHM_VERSION          1u

/* Ring buffer size in stereo frames (must be a power of 2) */
#define DV_RING_FRAMES          65536u
#define DV_RING_MASK            (DV_RING_FRAMES - 1u)
#define DV_CHANNELS             2u

/* Device identity */
#define DV_DEVICE_UID           "com.ray.DisplayVolume.device"
#define DV_MODEL_UID            "com.ray.DisplayVolume.model"
#define DV_DEFAULT_DEVICE_NAME  "Display Volume"
#define DV_MANUFACTURER         "DisplayVolume"

/* Custom CoreAudio property selectors on the virtual AudioDevice */
#define kDVPropertyDeviceNameOverride  0x64766E6Du /* 'dvnm' - CFStringRef */
#define kDVPropertyDeviceHidden        0x64766864u /* 'dvhd' - CFPropertyList (CFBoolean) */

/*
 * Lock-free single-producer (coreaudiod HAL driver) / read-only consumer (companion app)
 * shared memory ring buffer.
 *
 * Consumer NEVER writes to this struct (mapped PROT_READ / O_RDONLY), eliminating
 * cross-UID permission issues between _coreaudiod and the logged-in user.
 */
typedef struct DisplayVolumeSHM {
    uint32_t magic;
    uint32_t version;
    uint64_t session_id;        /* Changes whenever HAL driver initializes */

    /* Written by HAL driver with release semantics; read by app with acquire semantics */
    uint64_t write_frame_index; /* Monotonic total frames written in current stream_epoch */
    uint64_t write_host_time;   /* mach_absolute_time of latest write */
    uint32_t stream_epoch;      /* Incremented on StartIO or sample-rate change */
    uint32_t io_running;        /* 1 if any CoreAudio client is running IO, else 0 */
    uint32_t sample_rate;       /* Active nominal sample rate (e.g. 48000) */
    uint32_t channels;          /* Always 2 (interleaved Float32 L, R) */

    /* Native system volume & mute state from HAL controls */
    uint32_t volume_bits;       /* IEEE-754 float scalar [0.0, 1.0] stored as uint32_t */
    uint32_t muted;             /* 1 if muted, 0 otherwise */

    /* Latest coreaudiod WriteMix IO burst size in frames (e.g. 512, 1024, 2048, 4096) */
    uint32_t io_buffer_frames;
    uint32_t _reserved[9];

    /* Interleaved Float32 stereo PCM ring buffer: DV_RING_FRAMES * DV_CHANNELS floats */
    float samples[DV_RING_FRAMES * DV_CHANNELS];
} DisplayVolumeSHM;

static inline void dv_store_u32(uint32_t *ptr, uint32_t val) {
    __atomic_store_n(ptr, val, __ATOMIC_RELEASE);
}

static inline uint32_t dv_load_u32(const uint32_t *ptr) {
    return __atomic_load_n(ptr, __ATOMIC_ACQUIRE);
}

static inline void dv_store_u64(uint64_t *ptr, uint64_t val) {
    __atomic_store_n(ptr, val, __ATOMIC_RELEASE);
}

static inline uint64_t dv_load_u64(const uint64_t *ptr) {
    return __atomic_load_n(ptr, __ATOMIC_ACQUIRE);
}

static inline void dv_store_float(uint32_t *bits_ptr, float val) {
    union { float f; uint32_t u; } conv;
    conv.f = val;
    __atomic_store_n(bits_ptr, conv.u, __ATOMIC_RELEASE);
}

static inline float dv_load_float(const uint32_t *bits_ptr) {
    union { float f; uint32_t u; } conv;
    conv.u = __atomic_load_n(bits_ptr, __ATOMIC_ACQUIRE);
    return conv.f;
}

static inline void dv_thread_fence_acquire(void) {
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
}

static inline void dv_thread_fence_release(void) {
    __atomic_thread_fence(__ATOMIC_RELEASE);
}

#ifdef __cplusplus
}
#endif

#endif /* DISPLAY_VOLUME_SHM_H */
