// Yoyo Mic: a virtual microphone (a Core Audio AudioServerPlugIn, loaded by coreaudiod from
// /Library/Audio/Plug-Ins/HAL). One input-only device, one stream: mono Float32 at 48 kHz. Its samples are not looped
// back from an output: the service (YoyoServer's voice line, docs/LOCAL-API.md「voice line」) hands them to the driver
// directly, as the data of a custom property of the device (`kYoyoMicPropertyFeed`), a few milliseconds at a time, in
// real time.
//
// Why not a loopback device (BlackHole): an app on a call that uses Apple's voice processing (VoiceProcessingIO: most
// chat apps' calls, FaceTime, ...) cancels as echo everything this Mac is playing, on any device — so a voice that
// reaches a microphone by being *played* into a loopback never reaches the other side (measured 2026-11-12: speech at
// peak 0.6–0.8 read plainly, 0.0001 through voice processing). What is fed here was never played, so the echo
// canceller has no reference for it (through voice processing it read 0.45–0.74, and the other side of a real call
// heard it).
//
// The feed is written by device time: what arrives is placed 20 ms ahead of the device's clock (the same host clock
// the service paces its sending by, so it neither runs ahead nor falls behind while a line is spoken), and every app
// that records the device reads the same samples at the same sample times — each client has its own IO cycle, so
// reading must not consume. A time nothing was written for reads as silence. Nothing is kept while no app records the
// device.
//
// Custom properties of the device (global scope, main element), all CFPropertyList. The four-character codes are the
// feed's contract (the service feeds any device that has 'nvpc'), so they stay as they are:
//   'nvpc'  set: CFData of Float32 mono 48 kHz samples, appended to the feed (at most 1 s at once)
//   'nvfl'  get: CFNumber, the frames waiting in the feed
//   'nvcl'  set (any value): the feed is emptied
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

enum {
    kObjectID_PlugIn = kAudioObjectPlugInObject,
    kObjectID_Device = 2,
    kObjectID_Stream = 3,
};

enum {
    kYoyoMicPropertyFeed = 'nvpc',
    kYoyoMicPropertyFill = 'nvfl',
    kYoyoMicPropertyFlush = 'nvcl',
};

#define kDeviceName "Yoyo Mic"
#define kDeviceUID "ca.sarria.yoyocontrol.mic.device"
#define kDeviceModelUID "ca.sarria.yoyocontrol.mic.model"
#define kManufacturer "Yoyo Control"
#define kSampleRate 48000.0
#define kZeroTimeStampPeriod 16384u
// the feed's ring, by device sample time (a power of two: 1.37 s); what arrives goes 20 ms ahead of now, and never
// more than 0.3 s ahead (a sender that runs ahead loses the excess)
#define kRingFrames 65536u
#define kLeadFrames 960u
#define kAheadMax 14400u

static AudioServerPlugInHostRef gHost = NULL;
static atomic_uint gRefCount = 1;
static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static UInt32 gIOClients = 0;
static Float64 gHostTicksPerFrame = 0;
static UInt64 gAnchorHostTime = 0;
static UInt64 gTimeStampCounter = 0;

static os_unfair_lock gFeedLock = OS_UNFAIR_LOCK_INIT;
static Float32 gRing[kRingFrames];
/// The device sample time of the next sample to be written: everything before it (within the ring) is what was fed
/// or silence, everything from it on is not there yet.
static UInt64 gWriteTime = 0;
static UInt64 gFeedAnchor = 0;
static Boolean gFeedOpen = false;

// ─── the feed ───

/// The device's clock now, in frames since IO started (the caller holds the lock).
static UInt64 Feed_Now(void) {
    UInt64 now = mach_absolute_time();
    return now > gFeedAnchor ? (UInt64)((Float64)(now - gFeedAnchor) / gHostTicksPerFrame) : 0;
}

/// Silence from the write time up to `until` (the caller holds the lock).
static void Feed_SilenceUntil(UInt64 until) {
    UInt64 gap = until > gWriteTime ? until - gWriteTime : 0;
    if (gap > kRingFrames) {
        memset(gRing, 0, sizeof(gRing));
    } else {
        for (UInt64 i = 0; i < gap; i++) gRing[(gWriteTime + i) & (kRingFrames - 1)] = 0;
    }
    if (until > gWriteTime) gWriteTime = until;
}

static void Feed_Flush(void) {
    os_unfair_lock_lock(&gFeedLock);
    // what was written for the future is not there any more: reading stops at the write time
    UInt64 now = Feed_Now();
    if (gWriteTime > now) gWriteTime = now;
    os_unfair_lock_unlock(&gFeedLock);
}

static void Feed_Write(const Float32* samples, UInt32 frames) {
    os_unfair_lock_lock(&gFeedLock);
    if (gFeedOpen) {
        UInt64 now = Feed_Now();
        // nothing waits (the sender was quiet, or late): start again a little ahead of the clock
        if (gWriteTime < now) Feed_SilenceUntil(now + kLeadFrames);
        UInt64 room = now + kAheadMax > gWriteTime ? now + kAheadMax - gWriteTime : 0;
        if (frames > room) frames = (UInt32)room;
        for (UInt32 i = 0; i < frames; i++) gRing[(gWriteTime + i) & (kRingFrames - 1)] = samples[i];
        gWriteTime += frames;
    }
    os_unfair_lock_unlock(&gFeedLock);
}

/// `frames` samples from device sample time `from`: the same for every client that asks.
static void Feed_Read(Float32* out, UInt32 frames, Float64 from) {
    os_unfair_lock_lock(&gFeedLock);
    if (!gFeedOpen || from < 0) {
        memset(out, 0, frames * sizeof(Float32));
    } else {
        UInt64 t0 = (UInt64)from;
        for (UInt32 i = 0; i < frames; i++) {
            UInt64 t = t0 + i;
            out[i] = (t < gWriteTime && gWriteTime - t <= kRingFrames) ? gRing[t & (kRingFrames - 1)] : 0;
        }
    }
    os_unfair_lock_unlock(&gFeedLock);
}

/// The frames written ahead of the clock.
static UInt32 Feed_Fill(void) {
    os_unfair_lock_lock(&gFeedLock);
    UInt64 now = Feed_Now();
    UInt32 n = gFeedOpen && gWriteTime > now ? (UInt32)(gWriteTime - now) : 0;
    os_unfair_lock_unlock(&gFeedLock);
    return n;
}

/// IO starts (`anchor`: the host time of sample 0) or stops.
static void Feed_SetOpen(Boolean open, UInt64 anchor) {
    os_unfair_lock_lock(&gFeedLock);
    gFeedOpen = open;
    gFeedAnchor = anchor;
    gWriteTime = 0;
    memset(gRing, 0, sizeof(gRing));
    os_unfair_lock_unlock(&gFeedLock);
}

// ─── the stream's one format ───

static AudioStreamBasicDescription Stream_Format(void) {
    AudioStreamBasicDescription f;
    memset(&f, 0, sizeof(f));
    f.mSampleRate = kSampleRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = sizeof(Float32);
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = sizeof(Float32);
    f.mChannelsPerFrame = 1;
    f.mBitsPerChannel = 32;
    return f;
}

static Boolean Format_IsOurs(const AudioStreamBasicDescription* f) {
    return f->mFormatID == kAudioFormatLinearPCM && f->mSampleRate == kSampleRate && f->mChannelsPerFrame == 1 && f->mBitsPerChannel == 32 &&
           (f->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
}

// ─── the interface ───

static HRESULT YoyoMic_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG YoyoMic_AddRef(void* inDriver);
static ULONG YoyoMic_Release(void* inDriver);
static OSStatus YoyoMic_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus YoyoMic_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
static OSStatus YoyoMic_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus YoyoMic_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus YoyoMic_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus YoyoMic_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static OSStatus YoyoMic_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static Boolean YoyoMic_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
static OSStatus YoyoMic_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus YoyoMic_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize);
static OSStatus YoyoMic_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData);
static OSStatus YoyoMic_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData);
static OSStatus YoyoMic_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus YoyoMic_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus YoyoMic_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus YoyoMic_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace);
static OSStatus YoyoMic_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
static OSStatus YoyoMic_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer);
static OSStatus YoyoMic_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);

static AudioServerPlugInDriverInterface gInterface = {
    NULL,
    YoyoMic_QueryInterface,
    YoyoMic_AddRef,
    YoyoMic_Release,
    YoyoMic_Initialize,
    YoyoMic_CreateDevice,
    YoyoMic_DestroyDevice,
    YoyoMic_AddDeviceClient,
    YoyoMic_RemoveDeviceClient,
    YoyoMic_PerformDeviceConfigurationChange,
    YoyoMic_AbortDeviceConfigurationChange,
    YoyoMic_HasProperty,
    YoyoMic_IsPropertySettable,
    YoyoMic_GetPropertyDataSize,
    YoyoMic_GetPropertyData,
    YoyoMic_SetPropertyData,
    YoyoMic_StartIO,
    YoyoMic_StopIO,
    YoyoMic_GetZeroTimeStamp,
    YoyoMic_WillDoIOOperation,
    YoyoMic_BeginIOOperation,
    YoyoMic_DoIOOperation,
    YoyoMic_EndIOOperation,
};
static AudioServerPlugInDriverInterface* gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

/// The factory named in Info.plist (CFPlugInFactories).
void* YoyoMic_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    return CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID) ? gDriverRef : NULL;
}

static HRESULT YoyoMic_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    if (inDriver != gDriverRef || outInterface == NULL) return kAudioHardwareBadObjectError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requested == NULL) return kAudioHardwareIllegalOperationError;
    HRESULT answer = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        atomic_fetch_add(&gRefCount, 1);
        *outInterface = gDriverRef;
        answer = S_OK;
    }
    CFRelease(requested);
    return answer;
}

static ULONG YoyoMic_AddRef(void* inDriver) {
    if (inDriver != gDriverRef) return 0;
    return atomic_fetch_add(&gRefCount, 1) + 1;
}

static ULONG YoyoMic_Release(void* inDriver) {
    if (inDriver != gDriverRef) return 0;
    UInt32 now = atomic_load(&gRefCount);
    if (now > 0) now = atomic_fetch_sub(&gRefCount, 1) - 1;
    return now;
}

static OSStatus YoyoMic_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    gHost = inHost;
    struct mach_timebase_info timebase;
    mach_timebase_info(&timebase);
    Float64 hostTicksPerSecond = 1000000000.0 * (Float64)timebase.denom / (Float64)timebase.numer;
    gHostTicksPerFrame = hostTicksPerSecond / kSampleRate;
    return kAudioHardwareNoError;
}

static OSStatus YoyoMic_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus YoyoMic_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus YoyoMic_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inClientInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return inDeviceObjectID == kObjectID_Device ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus YoyoMic_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inClientInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return inDeviceObjectID == kObjectID_Device ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus YoyoMic_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return inDeviceObjectID == kObjectID_Device ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus YoyoMic_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return inDeviceObjectID == kObjectID_Device ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

// ─── properties ───

static Boolean YoyoMic_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress) {
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL) return false;
    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyDeviceList:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                case kAudioPlugInPropertyResourceBundle:
                    return true;
            }
            return false;
        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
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
                case kAudioObjectPropertyControlList:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyNominalSampleRate:
                case kAudioDevicePropertyAvailableNominalSampleRates:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kAudioObjectPropertyCustomPropertyInfoList:
                case kYoyoMicPropertyFeed:
                case kYoyoMicPropertyFill:
                case kYoyoMicPropertyFlush:
                    return true;
                case kAudioDevicePropertyPreferredChannelsForStereo:
                case kAudioDevicePropertyPreferredChannelLayout:
                    return inAddress->mScope == kAudioObjectPropertyScopeInput;
            }
            return false;
        case kObjectID_Stream:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioObjectPropertyName:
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
            }
            return false;
    }
    return false;
}

static OSStatus YoyoMic_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outIsSettable == NULL) return kAudioHardwareIllegalOperationError;
    if (!YoyoMic_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;
    *outIsSettable = false;
    if (inObjectID == kObjectID_Device) {
        *outIsSettable = inAddress->mSelector == kYoyoMicPropertyFeed || inAddress->mSelector == kYoyoMicPropertyFlush;
    } else if (inObjectID == kObjectID_Stream) {
        *outIsSettable = inAddress->mSelector == kAudioStreamPropertyIsActive || inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
                         inAddress->mSelector == kAudioStreamPropertyPhysicalFormat;
    }
    return kAudioHardwareNoError;
}

static UInt32 ChannelLayoutSize(void) {
    return (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + sizeof(AudioChannelDescription));
}

static OSStatus YoyoMic_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize) {
    (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outDataSize == NULL) return kAudioHardwareIllegalOperationError;
    if (!YoyoMic_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;
    AudioObjectPropertySelector s = inAddress->mSelector;
    Boolean inputSide = inAddress->mScope != kAudioObjectPropertyScopeOutput;
    switch (s) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyName:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioPlugInPropertyResourceBundle:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
    }
    if (inObjectID == kObjectID_PlugIn) {
        switch (s) {
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:
            case kAudioPlugInPropertyTranslateUIDToDevice:
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
        }
    } else if (inObjectID == kObjectID_Device) {
        switch (s) {
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
                *outDataSize = inputSide ? sizeof(AudioObjectID) : 0;
                return kAudioHardwareNoError;
            case kAudioObjectPropertyControlList:
                *outDataSize = 0;
                return kAudioHardwareNoError;
            case kAudioDevicePropertyRelatedDevices:
                *outDataSize = sizeof(AudioObjectID);
                return kAudioHardwareNoError;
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
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyNominalSampleRate:
                *outDataSize = sizeof(Float64);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyAvailableNominalSampleRates:
                *outDataSize = sizeof(AudioValueRange);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyPreferredChannelsForStereo:
                *outDataSize = 2 * sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyPreferredChannelLayout:
                *outDataSize = ChannelLayoutSize();
                return kAudioHardwareNoError;
            case kAudioObjectPropertyCustomPropertyInfoList:
                *outDataSize = 3 * sizeof(AudioServerPlugInCustomPropertyInfo);
                return kAudioHardwareNoError;
            case kYoyoMicPropertyFeed:
            case kYoyoMicPropertyFill:
            case kYoyoMicPropertyFlush:
                *outDataSize = sizeof(CFPropertyListRef);
                return kAudioHardwareNoError;
        }
    } else if (inObjectID == kObjectID_Stream) {
        switch (s) {
            case kAudioObjectPropertyOwnedObjects:
                *outDataSize = 0;
                return kAudioHardwareNoError;
            case kAudioStreamPropertyIsActive:
            case kAudioStreamPropertyDirection:
            case kAudioStreamPropertyTerminalType:
            case kAudioStreamPropertyStartingChannel:
            case kAudioStreamPropertyLatency:
                *outDataSize = sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                *outDataSize = sizeof(AudioStreamBasicDescription);
                return kAudioHardwareNoError;
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats:
                *outDataSize = sizeof(AudioStreamRangedDescription);
                return kAudioHardwareNoError;
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

#define PUT(type, value)                                                    \
    do {                                                                    \
        if (inDataSize < sizeof(type)) return kAudioHardwareBadPropertySizeError; \
        *((type*)outData) = (value);                                        \
        *outDataSize = sizeof(type);                                        \
        return kAudioHardwareNoError;                                       \
    } while (0)

static OSStatus YoyoMic_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outDataSize == NULL || outData == NULL) return kAudioHardwareIllegalOperationError;
    if (!YoyoMic_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) return kAudioHardwareUnknownPropertyError;
    AudioObjectPropertySelector s = inAddress->mSelector;
    Boolean inputSide = inAddress->mScope != kAudioObjectPropertyScopeOutput;

    if (inObjectID == kObjectID_PlugIn) {
        switch (s) {
            case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
            case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioPlugInClassID);
            case kAudioObjectPropertyOwner: PUT(AudioObjectID, kAudioObjectUnknown);
            case kAudioObjectPropertyManufacturer: PUT(CFStringRef, CFSTR(kManufacturer));
            case kAudioPlugInPropertyResourceBundle: PUT(CFStringRef, CFSTR(""));
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:
                if (inDataSize < sizeof(AudioObjectID)) {
                    *outDataSize = 0;
                    return kAudioHardwareNoError;
                }
                PUT(AudioObjectID, kObjectID_Device);
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                if (inQualifierDataSize != sizeof(CFStringRef) || inQualifierData == NULL) return kAudioHardwareBadPropertySizeError;
                CFStringRef uid = *((const CFStringRef*)inQualifierData);
                Boolean ours = uid != NULL && CFStringCompare(uid, CFSTR(kDeviceUID), 0) == kCFCompareEqualTo;
                PUT(AudioObjectID, ours ? kObjectID_Device : kAudioObjectUnknown);
            }
        }
    } else if (inObjectID == kObjectID_Device) {
        switch (s) {
            case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
            case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioDeviceClassID);
            case kAudioObjectPropertyOwner: PUT(AudioObjectID, kObjectID_PlugIn);
            case kAudioObjectPropertyName: PUT(CFStringRef, CFSTR(kDeviceName));
            case kAudioObjectPropertyManufacturer: PUT(CFStringRef, CFSTR(kManufacturer));
            case kAudioDevicePropertyDeviceUID: PUT(CFStringRef, CFSTR(kDeviceUID));
            case kAudioDevicePropertyModelUID: PUT(CFStringRef, CFSTR(kDeviceModelUID));
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
                if (!inputSide || inDataSize < sizeof(AudioObjectID)) {
                    *outDataSize = 0;
                    return kAudioHardwareNoError;
                }
                PUT(AudioObjectID, kObjectID_Stream);
            case kAudioObjectPropertyControlList:
                *outDataSize = 0;
                return kAudioHardwareNoError;
            case kAudioDevicePropertyRelatedDevices:
                if (inDataSize < sizeof(AudioObjectID)) {
                    *outDataSize = 0;
                    return kAudioHardwareNoError;
                }
                PUT(AudioObjectID, kObjectID_Device);
            case kAudioDevicePropertyTransportType: PUT(UInt32, kAudioDeviceTransportTypeVirtual);
            case kAudioDevicePropertyClockDomain: PUT(UInt32, 0);
            case kAudioDevicePropertyDeviceIsAlive: PUT(UInt32, 1);
            case kAudioDevicePropertyDeviceIsRunning: {
                pthread_mutex_lock(&gStateMutex);
                UInt32 running = gIOClients > 0 ? 1 : 0;
                pthread_mutex_unlock(&gStateMutex);
                PUT(UInt32, running);
            }
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: PUT(UInt32, inputSide ? 1 : 0);
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: PUT(UInt32, 0);
            case kAudioDevicePropertyLatency: PUT(UInt32, 0);
            case kAudioDevicePropertySafetyOffset: PUT(UInt32, 0);
            case kAudioDevicePropertyIsHidden: PUT(UInt32, 0);
            case kAudioDevicePropertyZeroTimeStampPeriod: PUT(UInt32, kZeroTimeStampPeriod);
            case kAudioDevicePropertyNominalSampleRate: PUT(Float64, kSampleRate);
            case kAudioDevicePropertyAvailableNominalSampleRates: {
                if (inDataSize < sizeof(AudioValueRange)) {
                    *outDataSize = 0;
                    return kAudioHardwareNoError;
                }
                AudioValueRange range = { kSampleRate, kSampleRate };
                PUT(AudioValueRange, range);
            }
            case kAudioDevicePropertyPreferredChannelsForStereo: {
                if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                ((UInt32*)outData)[0] = 1;
                ((UInt32*)outData)[1] = 1;
                *outDataSize = 2 * sizeof(UInt32);
                return kAudioHardwareNoError;
            }
            case kAudioDevicePropertyPreferredChannelLayout: {
                if (inDataSize < ChannelLayoutSize()) return kAudioHardwareBadPropertySizeError;
                AudioChannelLayout* layout = (AudioChannelLayout*)outData;
                layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                layout->mChannelBitmap = 0;
                layout->mNumberChannelDescriptions = 1;
                memset(&layout->mChannelDescriptions[0], 0, sizeof(AudioChannelDescription));
                layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Mono;
                *outDataSize = ChannelLayoutSize();
                return kAudioHardwareNoError;
            }
            case kAudioObjectPropertyCustomPropertyInfoList: {
                UInt32 n = inDataSize / sizeof(AudioServerPlugInCustomPropertyInfo);
                if (n > 3) n = 3;
                const AudioObjectPropertySelector selectors[3] = { kYoyoMicPropertyFeed, kYoyoMicPropertyFill, kYoyoMicPropertyFlush };
                AudioServerPlugInCustomPropertyInfo* info = (AudioServerPlugInCustomPropertyInfo*)outData;
                for (UInt32 i = 0; i < n; i++) {
                    info[i].mSelector = selectors[i];
                    info[i].mPropertyDataType = kAudioServerPlugInCustomPropertyDataTypeCFPropertyList;
                    info[i].mQualifierDataType = kAudioServerPlugInCustomPropertyDataTypeNone;
                }
                *outDataSize = n * sizeof(AudioServerPlugInCustomPropertyInfo);
                return kAudioHardwareNoError;
            }
            case kYoyoMicPropertyFill: {
                SInt32 fill = (SInt32)Feed_Fill();
                PUT(CFPropertyListRef, CFNumberCreate(NULL, kCFNumberSInt32Type, &fill));
            }
            case kYoyoMicPropertyFeed:
            case kYoyoMicPropertyFlush:
                // (write-only in spirit: what is read back is nothing)
                PUT(CFPropertyListRef, CFDataCreate(NULL, NULL, 0));
        }
    } else if (inObjectID == kObjectID_Stream) {
        switch (s) {
            case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
            case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioStreamClassID);
            case kAudioObjectPropertyOwner: PUT(AudioObjectID, kObjectID_Device);
            case kAudioObjectPropertyName: PUT(CFStringRef, CFSTR(kDeviceName));
            case kAudioObjectPropertyOwnedObjects:
                *outDataSize = 0;
                return kAudioHardwareNoError;
            case kAudioStreamPropertyIsActive: PUT(UInt32, 1);
            case kAudioStreamPropertyDirection: PUT(UInt32, 1);
            case kAudioStreamPropertyTerminalType: PUT(UInt32, kAudioStreamTerminalTypeMicrophone);
            case kAudioStreamPropertyStartingChannel: PUT(UInt32, 1);
            case kAudioStreamPropertyLatency: PUT(UInt32, 0);
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat: PUT(AudioStreamBasicDescription, Stream_Format());
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats: {
                if (inDataSize < sizeof(AudioStreamRangedDescription)) {
                    *outDataSize = 0;
                    return kAudioHardwareNoError;
                }
                AudioStreamRangedDescription d;
                d.mFormat = Stream_Format();
                d.mSampleRateRange.mMinimum = kSampleRate;
                d.mSampleRateRange.mMaximum = kSampleRate;
                PUT(AudioStreamRangedDescription, d);
            }
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus YoyoMic_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inAddress == NULL) return kAudioHardwareIllegalOperationError;
    if (inObjectID == kObjectID_Device) {
        switch (inAddress->mSelector) {
            case kYoyoMicPropertyFeed: {
                if (inDataSize != sizeof(CFPropertyListRef) || inData == NULL) return kAudioHardwareBadPropertySizeError;
                CFPropertyListRef value = *((const CFPropertyListRef*)inData);
                if (value == NULL || CFGetTypeID(value) != CFDataGetTypeID()) return kAudioHardwareIllegalOperationError;
                CFIndex bytes = CFDataGetLength((CFDataRef)value);
                // (at most a second at once; samples are copied out before use: the data's alignment is not ours)
                if (bytes < 0 || bytes > (CFIndex)(48000 * sizeof(Float32))) return kAudioHardwareIllegalOperationError;
                UInt32 frames = (UInt32)(bytes / (CFIndex)sizeof(Float32));
                Float32 chunk[512];
                const UInt8* raw = CFDataGetBytePtr((CFDataRef)value);
                for (UInt32 at = 0; at < frames; at += 512) {
                    UInt32 n = frames - at < 512 ? frames - at : 512;
                    memcpy(chunk, raw + at * sizeof(Float32), n * sizeof(Float32));
                    Feed_Write(chunk, n);
                }
                return kAudioHardwareNoError;
            }
            case kYoyoMicPropertyFlush:
                Feed_Flush();
                return kAudioHardwareNoError;
        }
        return kAudioHardwareUnknownPropertyError;
    }
    if (inObjectID == kObjectID_Stream) {
        switch (inAddress->mSelector) {
            case kAudioStreamPropertyIsActive:
                return kAudioHardwareNoError;
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                if (inDataSize != sizeof(AudioStreamBasicDescription) || inData == NULL) return kAudioHardwareBadPropertySizeError;
                return Format_IsOurs((const AudioStreamBasicDescription*)inData) ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

// ─── IO ───

static OSStatus YoyoMic_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClients == 0) {
        gTimeStampCounter = 0;
        gAnchorHostTime = mach_absolute_time();
        Feed_SetOpen(true, gAnchorHostTime);
    }
    gIOClients++;
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus YoyoMic_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    if (gIOClients > 0 && --gIOClients == 0) Feed_SetOpen(false, 0);
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus YoyoMic_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    UInt64 now = mach_absolute_time();
    Float64 ticksPerPeriod = gHostTicksPerFrame * (Float64)kZeroTimeStampPeriod;
    UInt64 next = gAnchorHostTime + (UInt64)((Float64)(gTimeStampCounter + 1) * ticksPerPeriod);
    if (next <= now) gTimeStampCounter++;
    *outSampleTime = (Float64)(gTimeStampCounter * kZeroTimeStampPeriod);
    *outHostTime = gAnchorHostTime + (UInt64)((Float64)gTimeStampCounter * ticksPerPeriod);
    *outSeed = 1;
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus YoyoMic_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (outWillDo != NULL) *outWillDo = inOperationID == kAudioServerPlugInIOOperationReadInput;
    if (outWillDoInPlace != NULL) *outWillDoInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus YoyoMic_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

static OSStatus YoyoMic_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer) {
    (void)inClientID; (void)ioSecondaryBuffer;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (inStreamObjectID != kObjectID_Stream) return kAudioHardwareBadObjectError;
    if (inOperationID == kAudioServerPlugInIOOperationReadInput && ioMainBuffer != NULL && inIOCycleInfo != NULL) {
        Feed_Read((Float32*)ioMainBuffer, inIOBufferFrameSize, inIOCycleInfo->mInputTime.mSampleTime);
    }
    return kAudioHardwareNoError;
}

static OSStatus YoyoMic_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef || inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}
