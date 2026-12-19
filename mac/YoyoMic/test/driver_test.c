// Loads the driver's code outside coreaudiod and drives its interface directly: every property answers with the size
// it announces, a fed chunk is read back at the device times it was placed at, by any number of readers, and what
// was not fed reads as silence. Run by test.sh.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static int failures = 0;
#define CHECK(ok, ...) do { if (!(ok)) { failures++; printf("FAIL: " __VA_ARGS__); printf("\n"); } } while (0)

static const AudioObjectPropertySelector kSelectors[] = {
    kAudioObjectPropertyBaseClass, kAudioObjectPropertyClass, kAudioObjectPropertyOwner, kAudioObjectPropertyName, kAudioObjectPropertyManufacturer,
    kAudioObjectPropertyOwnedObjects, kAudioPlugInPropertyDeviceList, kAudioPlugInPropertyResourceBundle, kAudioDevicePropertyDeviceUID,
    kAudioDevicePropertyModelUID, kAudioDevicePropertyTransportType, kAudioDevicePropertyRelatedDevices, kAudioDevicePropertyClockDomain,
    kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyDeviceIsRunning, kAudioDevicePropertyDeviceCanBeDefaultDevice,
    kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioDevicePropertyLatency, kAudioDevicePropertyStreams, kAudioObjectPropertyControlList,
    kAudioDevicePropertySafetyOffset, kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyAvailableNominalSampleRates, kAudioDevicePropertyIsHidden,
    kAudioDevicePropertyZeroTimeStampPeriod, kAudioDevicePropertyPreferredChannelsForStereo, kAudioDevicePropertyPreferredChannelLayout,
    kAudioObjectPropertyCustomPropertyInfoList, kAudioStreamPropertyIsActive, kAudioStreamPropertyDirection, kAudioStreamPropertyTerminalType,
    kAudioStreamPropertyStartingChannel, kAudioStreamPropertyLatency, kAudioStreamPropertyVirtualFormat, kAudioStreamPropertyPhysicalFormat,
    kAudioStreamPropertyAvailableVirtualFormats, kAudioStreamPropertyAvailablePhysicalFormats, 'nvfl',
};

int main(int argc, char** argv) {
    void* lib = dlopen(argv[1], RTLD_NOW);
    if (!lib) { printf("cannot load %s: %s\n", argv[1], dlerror()); return 2; }
    void* (*create)(CFAllocatorRef, CFUUIDRef) = dlsym(lib, "YoyoMic_Create");
    if (!create) { printf("no factory\n"); return 2; }
    CHECK(create(NULL, kAudioServerPlugInDriverInterfaceUUID) == NULL, "the factory answers a type that is not a driver");
    AudioServerPlugInDriverRef d = create(NULL, kAudioServerPlugInTypeUUID);
    CHECK(d != NULL, "no driver");
    void* asked = NULL;
    CHECK((*d)->QueryInterface(d, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &asked) == 0 && asked == d, "QueryInterface");
    (*d)->Release(d);
    // (the driver only keeps the host: it is never called in this test)
    static AudioServerPlugInHostInterface host;
    CHECK((*d)->Initialize(d, &host) == 0, "Initialize");

    // every property of every object: the size announced is the size given, in both scopes
    int answered = 0;
    for (AudioObjectID object = 1; object <= 3; object++) {
        for (size_t i = 0; i < sizeof(kSelectors) / sizeof(kSelectors[0]); i++) {
            for (int side = 0; side < 3; side++) {
                AudioObjectPropertyAddress a = { kSelectors[i], side == 0 ? kAudioObjectPropertyScopeGlobal : side == 1 ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput, 0 };
                if (!(*d)->HasProperty(d, object, 0, &a)) continue;
                UInt32 size = 12345;
                OSStatus st = (*d)->GetPropertyDataSize(d, object, 0, &a, 0, NULL, &size);
                CHECK(st == 0 && size != 12345, "object %u '%.4s': no size (%d)", object, (char*)&a.mSelector, (int)st);
                char buffer[4096];
                UInt32 got = 0;
                st = (*d)->GetPropertyData(d, object, 0, &a, 0, NULL, size, &got, buffer);
                CHECK(st == 0 && got == size, "object %u '%.4s' scope %d: announced %u, gave %u (%d)", object, (char*)&a.mSelector, side, size, got, (int)st);
                Boolean settable = true;
                CHECK((*d)->IsPropertySettable(d, object, 0, &a, &settable) == 0, "object %u '%.4s': settable?", object, (char*)&a.mSelector);
                answered++;
            }
        }
    }
    CHECK(answered > 80, "only %d properties answered", answered);
    AudioObjectPropertyAddress unknown = { 'zzzz', kAudioObjectPropertyScopeGlobal, 0 };
    CHECK(!(*d)->HasProperty(d, 2, 0, &unknown), "an unknown property is claimed");
    // an input-only device: a stream on the input side, none on the output side
    AudioObjectPropertyAddress streams = { kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, 0 };
    UInt32 size = 99;
    (*d)->GetPropertyDataSize(d, 2, 0, &streams, 0, NULL, &size);
    CHECK(size == 0, "an output stream");
    streams.mScope = kAudioObjectPropertyScopeInput;
    (*d)->GetPropertyDataSize(d, 2, 0, &streams, 0, NULL, &size);
    CHECK(size == sizeof(AudioObjectID), "no input stream");

    // the feed
    AudioObjectPropertyAddress feed = { 'nvpc', kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectPropertyAddress fill = { 'nvfl', kAudioObjectPropertyScopeGlobal, 0 };
    AudioObjectPropertyAddress flush = { 'nvcl', kAudioObjectPropertyScopeGlobal, 0 };
    static Float32 chunk[4800];
    for (int i = 0; i < 4800; i++) chunk[i] = 0.5f;
    CFDataRef data = CFDataCreate(NULL, (const UInt8*)chunk, sizeof(chunk));
    // (nothing records the device: what is fed is not kept)
    CHECK((*d)->SetPropertyData(d, 2, 0, &feed, 0, NULL, sizeof(CFPropertyListRef), &data) == 0, "feed while closed");
    CHECK((*d)->StartIO(d, 2, 1) == 0, "StartIO");
    CHECK((*d)->StartIO(d, 2, 2) == 0, "StartIO of a second client");
    Float64 sampleTime = -1; UInt64 hostTime = 0, seed = 0;
    CHECK((*d)->GetZeroTimeStamp(d, 2, 1, &sampleTime, &hostTime, &seed) == 0 && sampleTime == 0 && hostTime != 0, "the first zero time stamp");
    usleep(50 * 1000);  // 2400 frames in
    CHECK((*d)->SetPropertyData(d, 2, 0, &feed, 0, NULL, sizeof(CFPropertyListRef), &data) == 0, "feed");
    CFPropertyListRef n = NULL; UInt32 got = 0;
    (*d)->GetPropertyData(d, 2, 0, &fill, 0, NULL, sizeof(n), &got, &n);
    SInt32 waiting = 0;
    CFNumberGetValue((CFNumberRef)n, kCFNumberSInt32Type, &waiting);
    CFRelease(n);
    // 0.1 s was fed, 20 ms ahead of the clock
    CHECK(waiting > 4800 && waiting <= 4800 + 960, "fill %d", (int)waiting);
    static Float32 a[24000], b[24000];
    AudioServerPlugInIOCycleInfo cycle = { 0 };
    cycle.mInputTime.mSampleTime = 0;
    for (int i = 0; i < 24000; i++) a[i] = b[i] = 9;
    CHECK((*d)->DoIOOperation(d, 2, 3, 1, kAudioServerPlugInIOOperationReadInput, 24000, &cycle, a, NULL) == 0, "read");
    CHECK((*d)->DoIOOperation(d, 2, 3, 2, kAudioServerPlugInIOOperationReadInput, 24000, &cycle, b, NULL) == 0, "the second client's read");
    int first = -1, count = 0, same = 1;
    for (int i = 0; i < 24000; i++) {
        if (a[i] != b[i]) same = 0;
        if (a[i] == 0.5f) { if (first < 0) first = i; count++; } else CHECK(a[i] == 0, "sample %d is %f", i, a[i]);
    }
    CHECK(same, "two clients read different samples");
    CHECK(count == 4800, "%d of the 4800 fed samples read", count);
    // placed 20 ms after the moment it was fed (50 ms in, give or take the scheduler)
    CHECK(first >= 2400 + 960 && first < 2400 + 960 + 1500, "fed samples start at %d", first);
    // more, right behind: continuous
    CHECK((*d)->SetPropertyData(d, 2, 0, &feed, 0, NULL, sizeof(CFPropertyListRef), &data) == 0, "feed again");
    (*d)->DoIOOperation(d, 2, 3, 1, kAudioServerPlugInIOOperationReadInput, 24000, &cycle, a, NULL);
    count = 0;
    for (int i = first; i < first + 9600; i++) if (a[i] == 0.5f) count++;
    CHECK(count == 9600, "%d of 9600 continuous", count);
    // a sender that runs ahead loses the excess: never more than 0.3 s waits
    for (int i = 0; i < 10; i++) (*d)->SetPropertyData(d, 2, 0, &feed, 0, NULL, sizeof(CFPropertyListRef), &data);
    (*d)->GetPropertyData(d, 2, 0, &fill, 0, NULL, sizeof(n), &got, &n);
    CFNumberGetValue((CFNumberRef)n, kCFNumberSInt32Type, &waiting);
    CFRelease(n);
    CHECK(waiting <= 14400, "fill %d after running ahead", (int)waiting);
    // a flush: nothing waits, and what was fed for the future is not read
    CHECK((*d)->SetPropertyData(d, 2, 0, &flush, 0, NULL, sizeof(CFPropertyListRef), &data) == 0, "flush");
    (*d)->GetPropertyData(d, 2, 0, &fill, 0, NULL, sizeof(n), &got, &n);
    CFNumberGetValue((CFNumberRef)n, kCFNumberSInt32Type, &waiting);
    CFRelease(n);
    CHECK(waiting == 0, "fill %d after the flush", (int)waiting);
    cycle.mInputTime.mSampleTime = 9600;  // 0.2 s in: after now
    (*d)->DoIOOperation(d, 2, 3, 1, kAudioServerPlugInIOOperationReadInput, 4800, &cycle, a, NULL);
    count = 0;
    for (int i = 0; i < 4800; i++) if (a[i] != 0) count++;
    CHECK(count == 0, "%d samples read past a flush", count);
    // what is not ours is refused
    CFStringRef wrong = CFSTR("not data");
    CHECK((*d)->SetPropertyData(d, 2, 0, &feed, 0, NULL, sizeof(CFPropertyListRef), &wrong) != 0, "a string was taken as samples");
    CHECK((*d)->StopIO(d, 2, 1) == 0 && (*d)->StopIO(d, 2, 2) == 0, "StopIO");
    CFRelease(data);
    printf(failures ? "%d failure(s)\n" : "ok: %d properties answered, the feed reads back in place\n", failures ? failures : answered);
    return failures ? 1 : 0;
}
