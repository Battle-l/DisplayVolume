#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <math.h>
#include <os/log.h>

#include "../Shared/DisplayVolumeSHM.h"

/*==================================================================================================
  Constants & Object IDs
==================================================================================================*/

#define kPlugIn_BundleID                "com.ray.DisplayVolume.driver"
#define kFactory_UUID_String            "7E4C9A12-3B51-4D8E-9C61-2F8A41E05B3D"

enum {
    kObjectID_PlugIn                    = kAudioObjectPlugInObject,
    kObjectID_Device                    = 2,
    kObjectID_Stream_Output             = 3,
    kObjectID_Volume_Output_Master      = 4,
    kObjectID_Mute_Output_Master        = 5
};

static const Float64 kSupportedSampleRates[] = { 44100.0, 48000.0, 88200.0, 96000.0 };
static const UInt32  kNumSupportedSampleRates = (UInt32)(sizeof(kSupportedSampleRates) / sizeof(kSupportedSampleRates[0]));

static const UInt32  kZeroTimeStampPeriodFrames = 16384;
static const Float32 kVolumeMinDB = -60.0f;
static const Float32 kVolumeMaxDB = 0.0f;

static const AudioServerPlugInCustomPropertyInfo kDeviceCustomProperties[] = {
    {
        kDVPropertyDeviceNameOverride,
        kAudioServerPlugInCustomPropertyDataTypeCFString,
        kAudioServerPlugInCustomPropertyDataTypeNone
    },
    {
        kDVPropertyDeviceHidden,
        kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
        kAudioServerPlugInCustomPropertyDataTypeNone
    }
};
static const UInt32 kNumDeviceCustomProperties = (UInt32)(sizeof(kDeviceCustomProperties) / sizeof(kDeviceCustomProperties[0]));

/*==================================================================================================
  Plugin Global State
==================================================================================================*/

static pthread_mutex_t              gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static AudioServerPlugInHostRef     gPlugInHost = NULL;
static UInt32                       gPlugInRefCount = 0;

static Float64                      gSampleRate = 48000.0;
static Float64                      gHostTicksPerFrame = 0.0;
static UInt64                       gAnchorHostTime = 0;
static UInt64                       gClockSeed = 1;
static UInt32                       gIOClientCount = 0;
static UInt32                       gDeviceHidden = 0;
static CFStringRef                  gDeviceName = NULL;

static Float32                      gVolumeScalar = 0.5f;
static UInt32                       gMuteValue = 0;

static DisplayVolumeSHM*            gSHM = NULL;
static uint64_t                     gWriteFrameIndex = 0;

static os_log_t                     gLog = NULL;

/*==================================================================================================
  Helpers: Volume Mapping, Timing, SHM
==================================================================================================*/

static inline Float32 DV_ClampFloat(Float32 v, Float32 lo, Float32 hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

/* Smooth strictly-monotonic perceptual curve: [0, 1] <-> [-60 dB, 0 dB] */
static Float32 DV_ScalarToDecibels(Float32 scalar) {
    scalar = DV_ClampFloat(scalar, 0.0f, 1.0f);
    if (scalar <= 0.0f) return kVolumeMinDB;
    if (scalar >= 1.0f) return kVolumeMaxDB;
    return kVolumeMinDB * (1.0f - sqrtf(scalar));
}

static Float32 DV_DecibelsToScalar(Float32 dB) {
    dB = DV_ClampFloat(dB, kVolumeMinDB, kVolumeMaxDB);
    if (dB <= kVolumeMinDB) return 0.0f;
    if (dB >= kVolumeMaxDB) return 1.0f;
    Float32 t = 1.0f - (dB / kVolumeMinDB);
    return DV_ClampFloat(t * t, 0.0f, 1.0f);
}

static void DV_UpdateHostTicksPerFrame(void) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    Float64 ticksPerSec = ((Float64)tb.denom / (Float64)tb.numer) * 1000000000.0;
    gHostTicksPerFrame = ticksPerSec / gSampleRate;
}

static void DV_InitSHM(void) {
    shm_unlink(DV_SHM_NAME);
    int fd = shm_open(DV_SHM_NAME, O_CREAT | O_RDWR, 0644);
    if (fd < 0) {
        if (gLog) os_log_error(gLog, "shm_open failed for %s", DV_SHM_NAME);
        return;
    }

    if (ftruncate(fd, (off_t)sizeof(DisplayVolumeSHM)) != 0) {
        if (gLog) os_log_error(gLog, "ftruncate failed");
        close(fd);
        return;
    }

    /* Best-effort ensure world-readable for companion app under logged-in UID */
    (void)fchmod(fd, 0644);

    void* ptr = mmap(NULL, sizeof(DisplayVolumeSHM), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (ptr == MAP_FAILED) {
        if (gLog) os_log_error(gLog, "mmap failed");
        return;
    }

    memset(ptr, 0, sizeof(DisplayVolumeSHM));
    gSHM = (DisplayVolumeSHM*)ptr;
    gSHM->magic = DV_SHM_MAGIC;
    gSHM->version = DV_SHM_VERSION;
    gSHM->session_id = mach_absolute_time();
    gSHM->channels = DV_CHANNELS;
    dv_store_u32(&gSHM->sample_rate, (uint32_t)gSampleRate);
    dv_store_float(&gSHM->volume_bits, gVolumeScalar);
    dv_store_u32(&gSHM->muted, gMuteValue);
    dv_store_u32(&gSHM->io_running, 0);
    dv_store_u32(&gSHM->stream_epoch, 1);
    dv_store_u64(&gSHM->write_frame_index, 0);
    dv_store_u64(&gSHM->write_host_time, 0);
}

static AudioStreamBasicDescription DV_MakeStreamFormat(Float64 sampleRate) {
    AudioStreamBasicDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.mSampleRate       = sampleRate;
    desc.mFormatID         = kAudioFormatLinearPCM;
    desc.mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    desc.mBytesPerPacket   = sizeof(Float32) * DV_CHANNELS;
    desc.mFramesPerPacket  = 1;
    desc.mBytesPerFrame    = sizeof(Float32) * DV_CHANNELS;
    desc.mChannelsPerFrame = DV_CHANNELS;
    desc.mBitsPerChannel   = 32;
    return desc;
}

static Boolean DV_IsSupportedSampleRate(Float64 rate) {
    for (UInt32 i = 0; i < kNumSupportedSampleRates; ++i) {
        if (fabs(rate - kSupportedSampleRates[i]) < 1.0) return true;
    }
    return false;
}

/*==================================================================================================
  Forward Declarations of Driver Interface Methods
==================================================================================================*/

static HRESULT  DV_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG    DV_AddRef(void* inDriver);
static ULONG    DV_Release(void* inDriver);
static OSStatus DV_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus DV_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
static OSStatus DV_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus DV_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus DV_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus DV_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static OSStatus DV_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static Boolean  DV_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
static OSStatus DV_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus DV_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize);
static OSStatus DV_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData);
static OSStatus DV_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData);
static OSStatus DV_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus DV_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus DV_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus DV_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace);
static OSStatus DV_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
static OSStatus DV_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer);
static OSStatus DV_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);

static AudioServerPlugInDriverInterface gDriverInterface = {
    NULL,
    DV_QueryInterface,
    DV_AddRef,
    DV_Release,
    DV_Initialize,
    DV_CreateDevice,
    DV_DestroyDevice,
    DV_AddDeviceClient,
    DV_RemoveDeviceClient,
    DV_PerformDeviceConfigurationChange,
    DV_AbortDeviceConfigurationChange,
    DV_HasProperty,
    DV_IsPropertySettable,
    DV_GetPropertyDataSize,
    DV_GetPropertyData,
    DV_SetPropertyData,
    DV_StartIO,
    DV_StopIO,
    DV_GetZeroTimeStamp,
    DV_WillDoIOOperation,
    DV_BeginIOOperation,
    DV_DoIOOperation,
    DV_EndIOOperation
};

static AudioServerPlugInDriverInterface* gDriverInterfacePtr = &gDriverInterface;
static AudioServerPlugInDriverRef        gDriverRef = &gDriverInterfacePtr;

/*==================================================================================================
  CFPlugIn Factory Entry Point
==================================================================================================*/

void* DisplayVolume_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return gDriverRef;
    }
    return NULL;
}

/*==================================================================================================
  IUnknown / Lifecycle
==================================================================================================*/

static HRESULT DV_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    if (inDriver != gDriverRef || outInterface == NULL) {
        return E_POINTER;
    }

    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (!requested) return E_NOINTERFACE;

    Boolean match = CFEqual(requested, IUnknownUUID) ||
                    CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);

    if (match) {
        pthread_mutex_lock(&gStateMutex);
        gPlugInRefCount++;
        pthread_mutex_unlock(&gStateMutex);
        *outInterface = gDriverRef;
        return S_OK;
    }

    *outInterface = NULL;
    return E_NOINTERFACE;
}

static ULONG DV_AddRef(void* inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    ULONG count = ++gPlugInRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

static ULONG DV_Release(void* inDriver) {
    if (inDriver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    ULONG count = (gPlugInRefCount > 0) ? --gPlugInRefCount : 0;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

static OSStatus DV_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef || inHost == NULL) {
        return kAudioHardwareBadObjectError;
    }

    pthread_mutex_lock(&gStateMutex);
    gPlugInHost = inHost;
    if (!gLog) {
        gLog = os_log_create(kPlugIn_BundleID, "driver");
    }
    if (!gDeviceName) {
        gDeviceName = CFStringCreateWithCString(NULL, DV_DEFAULT_DEVICE_NAME, kCFStringEncodingUTF8);
    }
    DV_UpdateHostTicksPerFrame();
    DV_InitSHM();
    pthread_mutex_unlock(&gStateMutex);

    if (gLog) os_log_info(gLog, "DisplayVolume HAL driver initialized");
    return kAudioHardwareNoError;
}

static OSStatus DV_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus DV_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus DV_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inClientInfo;
    return (inDeviceObjectID == kObjectID_Device) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus DV_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inClientInfo;
    return (inDeviceObjectID == kObjectID_Device) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus DV_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inDriver; (void)inChangeInfo;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    Float64 newRate = (Float64)inChangeAction;
    if (!DV_IsSupportedSampleRate(newRate)) {
        return kAudioHardwareIllegalOperationError;
    }

    pthread_mutex_lock(&gStateMutex);
    gSampleRate = newRate;
    DV_UpdateHostTicksPerFrame();
    gAnchorHostTime = mach_absolute_time();
    gClockSeed++;
    if (gSHM) {
        dv_store_u32(&gSHM->sample_rate, (uint32_t)gSampleRate);
        uint32_t epoch = dv_load_u32(&gSHM->stream_epoch) + 1;
        gWriteFrameIndex = 0;
        dv_store_u64(&gSHM->write_frame_index, 0);
        dv_store_u32(&gSHM->stream_epoch, epoch);
    }
    pthread_mutex_unlock(&gStateMutex);

    return kAudioHardwareNoError;
}

static OSStatus DV_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return kAudioHardwareNoError;
}

/*==================================================================================================
  Property Dispatch Helpers
==================================================================================================*/

static Boolean DV_PlugIn_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyResourceBundle:
            return true;
        default:
            return false;
    }
}

static Boolean DV_Device_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyControlList:
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertyStreams:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
        case kDVPropertyDeviceNameOverride:
        case kDVPropertyDeviceHidden:
            return true;
        default:
            return false;
    }
}

static Boolean DV_Stream_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return true;
        default:
            return false;
    }
}

static Boolean DV_Volume_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyDecibelRange:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            return true;
        default:
            return false;
    }
}

static Boolean DV_Mute_HasProperty(const AudioObjectPropertyAddress* addr) {
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioBooleanControlPropertyValue:
            return true;
        default:
            return false;
    }
}

static Boolean DV_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || !inAddress) return false;
    switch (inObjectID) {
        case kObjectID_PlugIn:               return DV_PlugIn_HasProperty(inAddress);
        case kObjectID_Device:               return DV_Device_HasProperty(inAddress);
        case kObjectID_Stream_Output:        return DV_Stream_HasProperty(inAddress);
        case kObjectID_Volume_Output_Master: return DV_Volume_HasProperty(inAddress);
        case kObjectID_Mute_Output_Master:   return DV_Mute_HasProperty(inAddress);
        default:                             return false;
    }
}

static OSStatus DV_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || !inAddress || !outIsSettable) return kAudioHardwareBadObjectError;
    if (!DV_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;

    *outIsSettable = false;
    switch (inObjectID) {
        case kObjectID_Device:
            if (inAddress->mSelector == kAudioDevicePropertyNominalSampleRate ||
                inAddress->mSelector == kDVPropertyDeviceNameOverride ||
                inAddress->mSelector == kDVPropertyDeviceHidden) {
                *outIsSettable = true;
            }
            break;
        case kObjectID_Stream_Output:
            if (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
                inAddress->mSelector == kAudioStreamPropertyPhysicalFormat) {
                *outIsSettable = true;
            }
            break;
        case kObjectID_Volume_Output_Master:
            if (inAddress->mSelector == kAudioLevelControlPropertyScalarValue ||
                inAddress->mSelector == kAudioLevelControlPropertyDecibelValue) {
                *outIsSettable = true;
            }
            break;
        case kObjectID_Mute_Output_Master:
            if (inAddress->mSelector == kAudioBooleanControlPropertyValue) {
                *outIsSettable = true;
            }
            break;
        default:
            break;
    }
    return kAudioHardwareNoError;
}

/*==================================================================================================
  GetPropertyDataSize
==================================================================================================*/

static OSStatus DV_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef || !inAddress || !outDataSize) return kAudioHardwareBadObjectError;

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                    *outDataSize = sizeof(AudioClassID); return kAudioHardwareNoError;
                case kAudioObjectPropertyManufacturer:
                case kAudioPlugInPropertyResourceBundle:
                    *outDataSize = sizeof(CFStringRef); return kAudioHardwareNoError;
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                    *outDataSize = sizeof(AudioObjectID); return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                    *outDataSize = sizeof(UInt32); return kAudioHardwareNoError;

                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                case kDVPropertyDeviceNameOverride:
                    *outDataSize = sizeof(CFStringRef); return kAudioHardwareNoError;

                case kDVPropertyDeviceHidden:
                    *outDataSize = sizeof(CFPropertyListRef); return kAudioHardwareNoError;

                case kAudioObjectPropertyCustomPropertyInfoList:
                    *outDataSize = kNumDeviceCustomProperties * sizeof(AudioServerPlugInCustomPropertyInfo);
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyOwnedObjects:
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                    } else {
                        /* Stream + Volume + Mute */
                        *outDataSize = 3 * sizeof(AudioObjectID);
                    }
                    return kAudioHardwareNoError;

                case kAudioObjectPropertyControlList:
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                    } else {
                        *outDataSize = 2 * sizeof(AudioObjectID);
                    }
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyRelatedDevices:
                    *outDataSize = sizeof(AudioObjectID); return kAudioHardwareNoError;

                case kAudioDevicePropertyStreams:
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                    } else {
                        *outDataSize = sizeof(AudioObjectID);
                    }
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyNominalSampleRate:
                    *outDataSize = sizeof(Float64); return kAudioHardwareNoError;

                case kAudioDevicePropertyAvailableNominalSampleRates:
                    *outDataSize = kNumSupportedSampleRates * sizeof(AudioValueRange);
                    return kAudioHardwareNoError;

                case kAudioDevicePropertyPreferredChannelsForStereo:
                    *outDataSize = 2 * sizeof(UInt32); return kAudioHardwareNoError;

                case kAudioDevicePropertyPreferredChannelLayout:
                    *outDataSize = offsetof(AudioChannelLayout, mChannelDescriptions) +
                                   DV_CHANNELS * sizeof(AudioChannelDescription);
                    return kAudioHardwareNoError;

                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                    *outDataSize = sizeof(UInt32); return kAudioHardwareNoError;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    *outDataSize = sizeof(AudioStreamBasicDescription); return kAudioHardwareNoError;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    *outDataSize = kNumSupportedSampleRates * sizeof(AudioStreamRangedDescription);
                    return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Volume_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                    *outDataSize = sizeof(UInt32); return kAudioHardwareNoError;
                case kAudioLevelControlPropertyScalarValue:
                case kAudioLevelControlPropertyDecibelValue:
                case kAudioLevelControlPropertyConvertScalarToDecibels:
                case kAudioLevelControlPropertyConvertDecibelsToScalar:
                    *outDataSize = sizeof(Float32); return kAudioHardwareNoError;
                case kAudioLevelControlPropertyDecibelRange:
                    *outDataSize = sizeof(AudioValueRange); return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Mute_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioControlPropertyScope:
                case kAudioControlPropertyElement:
                case kAudioBooleanControlPropertyValue:
                    *outDataSize = sizeof(UInt32); return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        default:
            return kAudioHardwareBadObjectError;
    }
}

/*==================================================================================================
  GetPropertyData
==================================================================================================*/

static OSStatus DV_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || !inAddress || !outDataSize || !outData) return kAudioHardwareBadObjectError;

    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioPlugInClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kAudioObjectUnknown;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef*)outData = CFSTR(DV_MANUFACTURER);
                    CFRetain(*(CFStringRef*)outData);
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioPlugInPropertyResourceBundle:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef*)outData = CFSTR("");
                    CFRetain(*(CFStringRef*)outData);
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioPlugInPropertyTranslateUIDToDevice: {
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    if (inQualifierDataSize < sizeof(CFStringRef) || !inQualifierData) return kAudioHardwareBadPropertySizeError;
                    CFStringRef uid = *(const CFStringRef*)inQualifierData;
                    if (uid && CFEqual(uid, CFSTR(DV_DEVICE_UID))) {
                        *(AudioObjectID*)outData = kObjectID_Device;
                    } else {
                        *(AudioObjectID*)outData = kAudioObjectUnknown;
                    }
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                }
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioDeviceClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kObjectID_PlugIn;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyName:
                case kDVPropertyDeviceNameOverride:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *(CFStringRef*)outData = gDeviceName ? CFRetain(gDeviceName) : CFRetain(CFSTR(DV_DEFAULT_DEVICE_NAME));
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyManufacturer:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef*)outData = CFRetain(CFSTR(DV_MANUFACTURER));
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyDeviceUID:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef*)outData = CFRetain(CFSTR(DV_DEVICE_UID));
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyModelUID:
                    if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    *(CFStringRef*)outData = CFRetain(CFSTR(DV_MODEL_UID));
                    *outDataSize = sizeof(CFStringRef);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyTransportType:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32*)outData = kAudioDeviceTransportTypeVirtual;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyRelatedDevices:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyClockDomain:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32*)outData = 0;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyDeviceIsAlive:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32*)outData = 1;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyDeviceIsRunning:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *(UInt32*)outData = (gIOClientCount > 0) ? 1 : 0;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32*)outData = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 0 : 1;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32*)outData = 0;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyIsHidden:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *(UInt32*)outData = gDeviceHidden;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kDVPropertyDeviceHidden:
                    if (inDataSize < sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *(CFPropertyListRef*)outData = CFRetain(gDeviceHidden ? kCFBooleanTrue : kCFBooleanFalse);
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(CFPropertyListRef);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyZeroTimeStampPeriod:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32*)outData = kZeroTimeStampPeriodFrames;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyCustomPropertyInfoList: {
                    UInt32 maxItems = inDataSize / sizeof(AudioServerPlugInCustomPropertyInfo);
                    UInt32 count = (maxItems < kNumDeviceCustomProperties) ? maxItems : kNumDeviceCustomProperties;
                    memcpy(outData, kDeviceCustomProperties, count * sizeof(AudioServerPlugInCustomPropertyInfo));
                    *outDataSize = count * sizeof(AudioServerPlugInCustomPropertyInfo);
                    return kAudioHardwareNoError;
                }
                case kAudioObjectPropertyOwnedObjects: {
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                        return kAudioHardwareNoError;
                    }
                    AudioObjectID items[3] = {
                        kObjectID_Stream_Output,
                        kObjectID_Volume_Output_Master,
                        kObjectID_Mute_Output_Master
                    };
                    UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
                    UInt32 count = (maxItems < 3) ? maxItems : 3;
                    memcpy(outData, items, count * sizeof(AudioObjectID));
                    *outDataSize = count * sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                }
                case kAudioObjectPropertyControlList: {
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                        return kAudioHardwareNoError;
                    }
                    AudioObjectID items[2] = {
                        kObjectID_Volume_Output_Master,
                        kObjectID_Mute_Output_Master
                    };
                    UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
                    UInt32 count = (maxItems < 2) ? maxItems : 2;
                    memcpy(outData, items, count * sizeof(AudioObjectID));
                    *outDataSize = count * sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                }
                case kAudioDevicePropertyStreams:
                    if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        *outDataSize = 0;
                        return kAudioHardwareNoError;
                    }
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kObjectID_Stream_Output;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyNominalSampleRate:
                    if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *(Float64*)outData = gSampleRate;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(Float64);
                    return kAudioHardwareNoError;
                case kAudioDevicePropertyAvailableNominalSampleRates: {
                    UInt32 maxItems = inDataSize / sizeof(AudioValueRange);
                    UInt32 count = (maxItems < kNumSupportedSampleRates) ? maxItems : kNumSupportedSampleRates;
                    AudioValueRange* ranges = (AudioValueRange*)outData;
                    for (UInt32 i = 0; i < count; ++i) {
                        ranges[i].mMinimum = kSupportedSampleRates[i];
                        ranges[i].mMaximum = kSupportedSampleRates[i];
                    }
                    *outDataSize = count * sizeof(AudioValueRange);
                    return kAudioHardwareNoError;
                }
                case kAudioDevicePropertyPreferredChannelsForStereo: {
                    if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    UInt32* ch = (UInt32*)outData;
                    ch[0] = 1;
                    ch[1] = 2;
                    *outDataSize = 2 * sizeof(UInt32);
                    return kAudioHardwareNoError;
                }
                case kAudioDevicePropertyPreferredChannelLayout: {
                    UInt32 reqSize = offsetof(AudioChannelLayout, mChannelDescriptions) +
                                     DV_CHANNELS * sizeof(AudioChannelDescription);
                    if (inDataSize < reqSize) return kAudioHardwareBadPropertySizeError;
                    AudioChannelLayout* layout = (AudioChannelLayout*)outData;
                    memset(layout, 0, reqSize);
                    layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                    layout->mChannelBitmap = 0;
                    layout->mNumberChannelDescriptions = DV_CHANNELS;
                    layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
                    layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
                    *outDataSize = reqSize;
                    return kAudioHardwareNoError;
                }
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioObjectClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioStreamClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyIsActive:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32*)outData = 1;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyDirection:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32*)outData = 0; /* 0 = output */
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyTerminalType:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32*)outData = kAudioStreamTerminalTypeSpeaker;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyStartingChannel:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32*)outData = 1;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyLatency:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    *(UInt32*)outData = 0;
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *(AudioStreamBasicDescription*)outData = DV_MakeStreamFormat(gSampleRate);
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(AudioStreamBasicDescription);
                    return kAudioHardwareNoError;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats: {
                    UInt32 maxItems = inDataSize / sizeof(AudioStreamRangedDescription);
                    UInt32 count = (maxItems < kNumSupportedSampleRates) ? maxItems : kNumSupportedSampleRates;
                    AudioStreamRangedDescription* arr = (AudioStreamRangedDescription*)outData;
                    for (UInt32 i = 0; i < count; ++i) {
                        arr[i].mFormat = DV_MakeStreamFormat(kSupportedSampleRates[i]);
                        arr[i].mSampleRateRange.mMinimum = kSupportedSampleRates[i];
                        arr[i].mSampleRateRange.mMaximum = kSupportedSampleRates[i];
                    }
                    *outDataSize = count * sizeof(AudioStreamRangedDescription);
                    return kAudioHardwareNoError;
                }
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Volume_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioLevelControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioVolumeControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioControlPropertyScope:
                    if (inDataSize < sizeof(AudioObjectPropertyScope)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectPropertyScope*)outData = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(AudioObjectPropertyScope);
                    return kAudioHardwareNoError;
                case kAudioControlPropertyElement:
                    if (inDataSize < sizeof(AudioObjectPropertyElement)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectPropertyElement*)outData = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(AudioObjectPropertyElement);
                    return kAudioHardwareNoError;
                case kAudioLevelControlPropertyScalarValue:
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *(Float32*)outData = gVolumeScalar;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(Float32);
                    return kAudioHardwareNoError;
                case kAudioLevelControlPropertyDecibelValue:
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *(Float32*)outData = DV_ScalarToDecibels(gVolumeScalar);
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(Float32);
                    return kAudioHardwareNoError;
                case kAudioLevelControlPropertyDecibelRange: {
                    if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
                    AudioValueRange* r = (AudioValueRange*)outData;
                    r->mMinimum = kVolumeMinDB;
                    r->mMaximum = kVolumeMaxDB;
                    *outDataSize = sizeof(AudioValueRange);
                    return kAudioHardwareNoError;
                }
                case kAudioLevelControlPropertyConvertScalarToDecibels: {
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    Float32 s = *(Float32*)outData;
                    *(Float32*)outData = DV_ScalarToDecibels(s);
                    *outDataSize = sizeof(Float32);
                    return kAudioHardwareNoError;
                }
                case kAudioLevelControlPropertyConvertDecibelsToScalar: {
                    if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
                    Float32 db = *(Float32*)outData;
                    *(Float32*)outData = DV_DecibelsToScalar(db);
                    *outDataSize = sizeof(Float32);
                    return kAudioHardwareNoError;
                }
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        case kObjectID_Mute_Output_Master:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioBooleanControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyClass:
                    if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioClassID*)outData = kAudioMuteControlClassID;
                    *outDataSize = sizeof(AudioClassID);
                    return kAudioHardwareNoError;
                case kAudioObjectPropertyOwner:
                    if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectID*)outData = kObjectID_Device;
                    *outDataSize = sizeof(AudioObjectID);
                    return kAudioHardwareNoError;
                case kAudioControlPropertyScope:
                    if (inDataSize < sizeof(AudioObjectPropertyScope)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectPropertyScope*)outData = kAudioObjectPropertyScopeOutput;
                    *outDataSize = sizeof(AudioObjectPropertyScope);
                    return kAudioHardwareNoError;
                case kAudioControlPropertyElement:
                    if (inDataSize < sizeof(AudioObjectPropertyElement)) return kAudioHardwareBadPropertySizeError;
                    *(AudioObjectPropertyElement*)outData = kAudioObjectPropertyElementMain;
                    *outDataSize = sizeof(AudioObjectPropertyElement);
                    return kAudioHardwareNoError;
                case kAudioBooleanControlPropertyValue:
                    if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                    pthread_mutex_lock(&gStateMutex);
                    *(UInt32*)outData = gMuteValue;
                    pthread_mutex_unlock(&gStateMutex);
                    *outDataSize = sizeof(UInt32);
                    return kAudioHardwareNoError;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }

        default:
            return kAudioHardwareBadObjectError;
    }
}

/*==================================================================================================
  SetPropertyData
==================================================================================================*/

static OSStatus DV_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef || !inAddress || !inData) return kAudioHardwareBadObjectError;

    switch (inObjectID) {
        case kObjectID_Device:
            if (inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
                if (inDataSize != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
                Float64 newRate = *(const Float64*)inData;
                if (!DV_IsSupportedSampleRate(newRate)) return kAudioHardwareIllegalOperationError;
                pthread_mutex_lock(&gStateMutex);
                Float64 curRate = gSampleRate;
                pthread_mutex_unlock(&gStateMutex);
                if (fabs(newRate - curRate) >= 1.0 && gPlugInHost) {
                    return gPlugInHost->RequestDeviceConfigurationChange(gPlugInHost, kObjectID_Device, (UInt64)newRate, NULL);
                }
                return kAudioHardwareNoError;
            }
            if (inAddress->mSelector == kDVPropertyDeviceNameOverride) {
                if (inDataSize != sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                CFStringRef newName = *(const CFStringRef*)inData;
                if (!newName || CFGetTypeID(newName) != CFStringGetTypeID()) return kAudioHardwareIllegalOperationError;
                pthread_mutex_lock(&gStateMutex);
                if (gDeviceName) CFRelease(gDeviceName);
                gDeviceName = CFStringCreateCopy(NULL, newName);
                pthread_mutex_unlock(&gStateMutex);
                if (gPlugInHost) {
                    AudioObjectPropertyAddress changed = {
                        kAudioObjectPropertyName,
                        kAudioObjectPropertyScopeGlobal,
                        kAudioObjectPropertyElementMain
                    };
                    gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Device, 1, &changed);
                }
                return kAudioHardwareNoError;
            }
            if (inAddress->mSelector == kDVPropertyDeviceHidden) {
                if (inDataSize != sizeof(CFPropertyListRef)) return kAudioHardwareBadPropertySizeError;
                CFPropertyListRef plist = *(const CFPropertyListRef*)inData;
                UInt32 hidden = 0;
                if (plist && CFGetTypeID(plist) == CFBooleanGetTypeID()) {
                    hidden = CFBooleanGetValue((CFBooleanRef)plist) ? 1 : 0;
                } else if (plist && CFGetTypeID(plist) == CFNumberGetTypeID()) {
                    int v = 0;
                    CFNumberGetValue((CFNumberRef)plist, kCFNumberIntType, &v);
                    hidden = v ? 1 : 0;
                } else {
                    return kAudioHardwareIllegalOperationError;
                }
                pthread_mutex_lock(&gStateMutex);
                Boolean didChange = (gDeviceHidden != hidden);
                gDeviceHidden = hidden;
                pthread_mutex_unlock(&gStateMutex);
                if (didChange && gPlugInHost) {
                    AudioObjectPropertyAddress changed = {
                        kAudioDevicePropertyIsHidden,
                        kAudioObjectPropertyScopeGlobal,
                        kAudioObjectPropertyElementMain
                    };
                    gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Device, 1, &changed);
                }
                return kAudioHardwareNoError;
            }
            return kAudioHardwareUnsupportedOperationError;

        case kObjectID_Stream_Output:
            if (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
                inAddress->mSelector == kAudioStreamPropertyPhysicalFormat) {
                if (inDataSize != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
                const AudioStreamBasicDescription* desc = (const AudioStreamBasicDescription*)inData;
                if (desc->mFormatID != kAudioFormatLinearPCM ||
                    desc->mChannelsPerFrame != DV_CHANNELS ||
                    !DV_IsSupportedSampleRate(desc->mSampleRate)) {
                    return kAudioHardwareIllegalOperationError;
                }
                pthread_mutex_lock(&gStateMutex);
                Float64 curRate = gSampleRate;
                pthread_mutex_unlock(&gStateMutex);
                if (fabs(desc->mSampleRate - curRate) >= 1.0 && gPlugInHost) {
                    return gPlugInHost->RequestDeviceConfigurationChange(gPlugInHost, kObjectID_Device, (UInt64)desc->mSampleRate, NULL);
                }
                return kAudioHardwareNoError;
            }
            return kAudioHardwareUnsupportedOperationError;

        case kObjectID_Volume_Output_Master: {
            if (inDataSize != sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            Float32 newScalar = 0.0f;
            if (inAddress->mSelector == kAudioLevelControlPropertyScalarValue) {
                newScalar = DV_ClampFloat(*(const Float32*)inData, 0.0f, 1.0f);
            } else if (inAddress->mSelector == kAudioLevelControlPropertyDecibelValue) {
                newScalar = DV_DecibelsToScalar(*(const Float32*)inData);
            } else {
                return kAudioHardwareUnsupportedOperationError;
            }

            pthread_mutex_lock(&gStateMutex);
            Boolean didChange = (fabsf(gVolumeScalar - newScalar) > 1e-6f);
            gVolumeScalar = newScalar;
            if (gSHM) {
                dv_store_float(&gSHM->volume_bits, gVolumeScalar);
            }
            pthread_mutex_unlock(&gStateMutex);

            if (didChange && gPlugInHost) {
                AudioObjectPropertyAddress changed[2] = {
                    { kAudioLevelControlPropertyScalarValue,  kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
                    { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
                };
                gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Volume_Output_Master, 2, changed);
            }
            return kAudioHardwareNoError;
        }

        case kObjectID_Mute_Output_Master: {
            if (inAddress->mSelector != kAudioBooleanControlPropertyValue) return kAudioHardwareUnsupportedOperationError;
            if (inDataSize != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            UInt32 newMute = (*(const UInt32*)inData) ? 1 : 0;

            pthread_mutex_lock(&gStateMutex);
            Boolean didChange = (gMuteValue != newMute);
            gMuteValue = newMute;
            if (gSHM) {
                dv_store_u32(&gSHM->muted, gMuteValue);
            }
            pthread_mutex_unlock(&gStateMutex);

            if (didChange && gPlugInHost) {
                AudioObjectPropertyAddress changed = {
                    kAudioBooleanControlPropertyValue,
                    kAudioObjectPropertyScopeGlobal,
                    kAudioObjectPropertyElementMain
                };
                gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Mute_Output_Master, 1, &changed);
            }
            return kAudioHardwareNoError;
        }

        default:
            return kAudioHardwareBadObjectError;
    }
}

/*==================================================================================================
  Real-Time IO Operations
==================================================================================================*/

static OSStatus DV_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    Boolean didStart = false;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClientCount == 0) {
        didStart = true;
        gAnchorHostTime = mach_absolute_time();
        gWriteFrameIndex = 0;
        if (gSHM) {
            uint32_t epoch = dv_load_u32(&gSHM->stream_epoch) + 1;
            dv_store_u64(&gSHM->write_frame_index, 0);
            dv_store_u64(&gSHM->write_host_time, gAnchorHostTime);
            dv_store_u32(&gSHM->io_buffer_frames, 0);
            dv_store_u32(&gSHM->stream_epoch, epoch);
            dv_store_u32(&gSHM->io_running, 1);
        }
    }
    gIOClientCount++;
    pthread_mutex_unlock(&gStateMutex);

    if (didStart && gPlugInHost) {
        AudioObjectPropertyAddress changed = {
            kAudioDevicePropertyDeviceIsRunning,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Device, 1, &changed);
    }

    return kAudioHardwareNoError;
}

static OSStatus DV_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    Boolean didStop = false;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClientCount > 0) {
        gIOClientCount--;
        if (gIOClientCount == 0) {
            didStop = true;
            if (gSHM) {
                dv_store_u32(&gSHM->io_running, 0);
            }
        }
    }
    pthread_mutex_unlock(&gStateMutex);

    if (didStop && gPlugInHost) {
        AudioObjectPropertyAddress changed = {
            kAudioDevicePropertyDeviceIsRunning,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        gPlugInHost->PropertiesChanged(gPlugInHost, kObjectID_Device, 1, &changed);
    }

    return kAudioHardwareNoError;
}

static OSStatus DV_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    UInt64 now = mach_absolute_time();
    Float64 ticksPerRing = gHostTicksPerFrame * (Float64)kZeroTimeStampPeriodFrames;
    UInt64 elapsed = (now >= gAnchorHostTime) ? (now - gAnchorHostTime) : 0;
    UInt64 ringCount = (UInt64)((Float64)elapsed / ticksPerRing);

    *outSampleTime = (Float64)(ringCount * (UInt64)kZeroTimeStampPeriodFrames);
    *outHostTime   = gAnchorHostTime + (UInt64)((Float64)ringCount * ticksPerRing);
    *outSeed       = gClockSeed;
    return kAudioHardwareNoError;
}

static OSStatus DV_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        if (outWillDo)        *outWillDo = true;
        if (outWillDoInPlace) *outWillDoInPlace = true;
    } else {
        if (outWillDo)        *outWillDo = false;
        if (outWillDoInPlace) *outWillDoInPlace = true;
    }
    return kAudioHardwareNoError;
}

static OSStatus DV_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

static OSStatus DV_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer) {
    (void)inDriver; (void)inDeviceObjectID; (void)inStreamObjectID; (void)inClientID; (void)ioSecondaryBuffer;

    if (inOperationID != kAudioServerPlugInIOOperationWriteMix || !ioMainBuffer || !gSHM || inIOBufferFrameSize == 0) {
        return kAudioHardwareNoError;
    }

    const float* src = (const float*)ioMainBuffer;
    uint32_t frames = inIOBufferFrameSize;
    if (frames > DV_RING_FRAMES) {
        src += (frames - DV_RING_FRAMES) * DV_CHANNELS;
        frames = DV_RING_FRAMES;
    }

    uint64_t writeIdx = gWriteFrameIndex;
    uint32_t startPos = (uint32_t)(writeIdx & DV_RING_MASK);
    uint32_t firstPart = DV_RING_FRAMES - startPos;
    if (firstPart > frames) firstPart = frames;

    memcpy(&gSHM->samples[startPos * DV_CHANNELS], src, (size_t)firstPart * DV_CHANNELS * sizeof(float));

    uint32_t remain = frames - firstPart;
    if (remain > 0) {
        memcpy(&gSHM->samples[0], src + (size_t)firstPart * DV_CHANNELS, (size_t)remain * DV_CHANNELS * sizeof(float));
    }

    writeIdx += frames;
    gWriteFrameIndex = writeIdx;

    if (inIOCycleInfo) {
        dv_store_u64(&gSHM->write_host_time, inIOCycleInfo->mOutputTime.mHostTime);
    }
    dv_store_u32(&gSHM->io_buffer_frames, frames);
    /* Publish write_frame_index with release fence so all sample writes are visible first */
    dv_store_u64(&gSHM->write_frame_index, writeIdx);

    return kAudioHardwareNoError;
}

static OSStatus DV_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}
