// Minimal CoreAudio AudioServerPlugIn virtual microphone for E2E testing.
// Streams 48 kHz mono Float32 PCM from /tmp/casper_test_mic.shm into CoreAudio
// so dictation tests inject deterministic speech with zero external drivers.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

enum {
  kObj_PlugIn = kAudioObjectPlugInObject,
  kObj_Device = 2,
  kObj_Stream_Input = 3,
};

#define SAMPLE_RATE 48000.0
#define CHANNELS 1
#define RING_FRAMES 16384
#define SHM_PATH "/tmp/casper_test_mic.shm"
#define SHM_MAX_BYTES (16 * 1024 * 1024)

typedef struct {
  _Atomic uint64_t seq;
  _Atomic uint64_t total_frames;
  _Atomic uint64_t read_pos;
  uint64_t reserved;
  float samples[];
} MicShm;

static MicShm *gShm = NULL;
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static UInt32 gIOClients = 0;
static UInt64 gAnchorHostTime = 0;
static Float64 gHostTicksPerFrame = 0.0;

static void ensure_shm(void) {
  if (gShm) return;
  int fd = open(SHM_PATH, O_RDWR | O_CREAT, 0666);
  if (fd < 0) return;
  fchmod(fd, 0666);
  struct stat st;
  if (fstat(fd, &st) == 0 && st.st_size < SHM_MAX_BYTES) {
    (void)ftruncate(fd, SHM_MAX_BYTES);
  }
  void *p = mmap(NULL, SHM_MAX_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  close(fd);
  if (p != MAP_FAILED) gShm = (MicShm *)p;
}

static AudioStreamBasicDescription make_asbd(void) {
  AudioStreamBasicDescription d = {0};
  d.mSampleRate = SAMPLE_RATE;
  d.mFormatID = kAudioFormatLinearPCM;
  d.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
  d.mBytesPerPacket = sizeof(float) * CHANNELS;
  d.mFramesPerPacket = 1;
  d.mBytesPerFrame = sizeof(float) * CHANNELS;
  d.mChannelsPerFrame = CHANNELS;
  d.mBitsPerChannel = 32;
  return d;
}

static HRESULT myQueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
  CFUUIDRef req = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
  Boolean ok = CFEqual(req, IUnknownUUID) || CFEqual(req, kAudioServerPlugInDriverInterfaceUUID);
  CFRelease(req);
  if (ok) {
    *outInterface = inDriver;
    return S_OK;
  }
  *outInterface = NULL;
  return E_NOINTERFACE;
}

static ULONG myAddRef(void *inDriver) { (void)inDriver; return 1; }
static ULONG myRelease(void *inDriver) { (void)inDriver; return 1; }

static OSStatus myInitialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
  (void)inDriver;
  (void)inHost;
  struct mach_timebase_info tb;
  mach_timebase_info(&tb);
  gHostTicksPerFrame = ((Float64)tb.denom / (Float64)tb.numer) * 1e9 / SAMPLE_RATE;
  ensure_shm();
  return 0;
}

static OSStatus myCreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *c, AudioObjectID *out) {
  (void)d; (void)desc; (void)c; (void)out;
  return kAudioHardwareUnsupportedOperationError;
}
static OSStatus myDestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID id) {
  (void)d; (void)id;
  return kAudioHardwareUnsupportedOperationError;
}
static OSStatus myAddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) {
  (void)d; (void)id; (void)c;
  return 0;
}
static OSStatus myRemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) {
  (void)d; (void)id; (void)c;
  return 0;
}
static OSStatus myPerformDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) {
  (void)d; (void)id; (void)a; (void)i;
  return 0;
}
static OSStatus myAbortDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) {
  (void)d; (void)id; (void)a; (void)i;
  return 0;
}

static Boolean myHasProperty(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *addr) {
  (void)d; (void)pid;
  switch (obj) {
    case kObj_PlugIn:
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
      }
      return false;
    case kObj_Device:
      switch (addr->mSelector) {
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
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
          return true;
      }
      return false;
    case kObj_Stream_Input:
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
      }
      return false;
  }
  return false;
}

static OSStatus myIsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *addr, Boolean *outSettable) {
  (void)d; (void)obj; (void)pid; (void)addr;
  *outSettable = false;
  return 0;
}

static OSStatus myGetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *addr, UInt32 qSize, const void *qData, UInt32 *outSize) {
  (void)d; (void)pid; (void)qSize; (void)qData;
  if (obj == kObj_PlugIn) {
    switch (addr->mSelector) {
      case kAudioObjectPropertyBaseClass:
      case kAudioObjectPropertyClass: *outSize = sizeof(AudioClassID); return 0;
      case kAudioObjectPropertyOwner:
      case kAudioPlugInPropertyTranslateUIDToDevice: *outSize = sizeof(AudioObjectID); return 0;
      case kAudioObjectPropertyManufacturer:
      case kAudioPlugInPropertyResourceBundle: *outSize = sizeof(CFStringRef); return 0;
      case kAudioObjectPropertyOwnedObjects:
      case kAudioPlugInPropertyDeviceList: *outSize = sizeof(AudioObjectID); return 0;
    }
  } else if (obj == kObj_Device) {
    switch (addr->mSelector) {
      case kAudioObjectPropertyBaseClass:
      case kAudioObjectPropertyClass: *outSize = sizeof(AudioClassID); return 0;
      case kAudioObjectPropertyOwner:
      case kAudioDevicePropertyRelatedDevices: *outSize = sizeof(AudioObjectID); return 0;
      case kAudioObjectPropertyName:
      case kAudioObjectPropertyManufacturer:
      case kAudioDevicePropertyDeviceUID:
      case kAudioDevicePropertyModelUID: *outSize = sizeof(CFStringRef); return 0;
      case kAudioObjectPropertyOwnedObjects:
      case kAudioDevicePropertyStreams:
        *outSize = (addr->mScope == kAudioObjectPropertyScopeOutput) ? 0 : sizeof(AudioObjectID);
        return 0;
      case kAudioObjectPropertyControlList: *outSize = 0; return 0;
      case kAudioDevicePropertyNominalSampleRate: *outSize = sizeof(Float64); return 0;
      case kAudioDevicePropertyAvailableNominalSampleRates: *outSize = sizeof(AudioValueRange); return 0;
      case kAudioDevicePropertyPreferredChannelsForStereo: *outSize = 2 * sizeof(UInt32); return 0;
      case kAudioDevicePropertyPreferredChannelLayout:
        *outSize = offsetof(AudioChannelLayout, mChannelDescriptions) + sizeof(AudioChannelDescription);
        return 0;
      default: *outSize = sizeof(UInt32); return 0;
    }
  } else if (obj == kObj_Stream_Input) {
    switch (addr->mSelector) {
      case kAudioObjectPropertyBaseClass:
      case kAudioObjectPropertyClass: *outSize = sizeof(AudioClassID); return 0;
      case kAudioObjectPropertyOwner: *outSize = sizeof(AudioObjectID); return 0;
      case kAudioStreamPropertyVirtualFormat:
      case kAudioStreamPropertyPhysicalFormat: *outSize = sizeof(AudioStreamBasicDescription); return 0;
      case kAudioStreamPropertyAvailableVirtualFormats:
      case kAudioStreamPropertyAvailablePhysicalFormats: *outSize = sizeof(AudioStreamRangedDescription); return 0;
      default: *outSize = sizeof(UInt32); return 0;
    }
  }
  return kAudioHardwareUnknownPropertyError;
}

static OSStatus myGetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *addr, UInt32 qSize, const void *qData, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
  (void)d; (void)pid; (void)qSize; (void)inDataSize;
  if (obj == kObj_PlugIn) {
    switch (addr->mSelector) {
      case kAudioObjectPropertyBaseClass: *(AudioClassID *)outData = kAudioObjectClassID; *outDataSize = sizeof(AudioClassID); return 0;
      case kAudioObjectPropertyClass: *(AudioClassID *)outData = kAudioPlugInClassID; *outDataSize = sizeof(AudioClassID); return 0;
      case kAudioObjectPropertyOwner: *(AudioObjectID *)outData = kAudioObjectUnknown; *outDataSize = sizeof(AudioObjectID); return 0;
      case kAudioObjectPropertyManufacturer: *(CFStringRef *)outData = CFSTR("CasperE2E"); *outDataSize = sizeof(CFStringRef); return 0;
      case kAudioPlugInPropertyResourceBundle: *(CFStringRef *)outData = CFSTR(""); *outDataSize = sizeof(CFStringRef); return 0;
      case kAudioObjectPropertyOwnedObjects:
      case kAudioPlugInPropertyDeviceList: *(AudioObjectID *)outData = kObj_Device; *outDataSize = sizeof(AudioObjectID); return 0;
      case kAudioPlugInPropertyTranslateUIDToDevice: {
        CFStringRef uid = qData ? *(CFStringRef *)qData : NULL;
        *(AudioObjectID *)outData = (uid && CFEqual(uid, CFSTR("io.jeph.CasperTestMic.Device"))) ? kObj_Device : kAudioObjectUnknown;
        *outDataSize = sizeof(AudioObjectID);
        return 0;
      }
    }
  } else if (obj == kObj_Device) {
    switch (addr->mSelector) {
      case kAudioObjectPropertyBaseClass: *(AudioClassID *)outData = kAudioObjectClassID; *outDataSize = sizeof(AudioClassID); return 0;
      case kAudioObjectPropertyClass: *(AudioClassID *)outData = kAudioDeviceClassID; *outDataSize = sizeof(AudioClassID); return 0;
      case kAudioObjectPropertyOwner: *(AudioObjectID *)outData = kObj_PlugIn; *outDataSize = sizeof(AudioObjectID); return 0;
      case kAudioObjectPropertyName: *(CFStringRef *)outData = CFSTR("Casper Test Mic"); *outDataSize = sizeof(CFStringRef); return 0;
      case kAudioObjectPropertyManufacturer: *(CFStringRef *)outData = CFSTR("CasperE2E"); *outDataSize = sizeof(CFStringRef); return 0;
      case kAudioDevicePropertyDeviceUID: *(CFStringRef *)outData = CFSTR("io.jeph.CasperTestMic.Device"); *outDataSize = sizeof(CFStringRef); return 0;
      case kAudioDevicePropertyModelUID: *(CFStringRef *)outData = CFSTR("io.jeph.CasperTestMic.Model"); *outDataSize = sizeof(CFStringRef); return 0;
      case kAudioDevicePropertyTransportType: *(UInt32 *)outData = kAudioDeviceTransportTypeVirtual; *outDataSize = sizeof(UInt32); return 0;
      case kAudioDevicePropertyRelatedDevices: *(AudioObjectID *)outData = kObj_Device; *outDataSize = sizeof(AudioObjectID); return 0;
      case kAudioDevicePropertyClockDomain: *(UInt32 *)outData = 0; *outDataSize = sizeof(UInt32); return 0;
      case kAudioDevicePropertyDeviceIsAlive: *(UInt32 *)outData = 1; *outDataSize = sizeof(UInt32); return 0;
      case kAudioDevicePropertyDeviceIsRunning: *(UInt32 *)outData = (gIOClients > 0) ? 1 : 0; *outDataSize = sizeof(UInt32); return 0;
      case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        *(UInt32 *)outData = (addr->mScope == kAudioObjectPropertyScopeOutput) ? 0 : 1;
        *outDataSize = sizeof(UInt32);
        return 0;
      case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        *(UInt32 *)outData = 0;
        *outDataSize = sizeof(UInt32);
        return 0;
      case kAudioDevicePropertyLatency:
      case kAudioDevicePropertySafetyOffset:
      case kAudioDevicePropertyIsHidden: *(UInt32 *)outData = 0; *outDataSize = sizeof(UInt32); return 0;
      case kAudioObjectPropertyOwnedObjects:
      case kAudioDevicePropertyStreams:
        if (addr->mScope == kAudioObjectPropertyScopeOutput) {
          *outDataSize = 0;
          return 0;
        }
        *(AudioObjectID *)outData = kObj_Stream_Input;
        *outDataSize = sizeof(AudioObjectID);
        return 0;
      case kAudioObjectPropertyControlList: *outDataSize = 0; return 0;
      case kAudioDevicePropertyNominalSampleRate: *(Float64 *)outData = SAMPLE_RATE; *outDataSize = sizeof(Float64); return 0;
      case kAudioDevicePropertyAvailableNominalSampleRates: {
        AudioValueRange r = { SAMPLE_RATE, SAMPLE_RATE };
        *(AudioValueRange *)outData = r;
        *outDataSize = sizeof(AudioValueRange);
        return 0;
      }
      case kAudioDevicePropertyPreferredChannelsForStereo: {
        UInt32 *ch = (UInt32 *)outData;
        ch[0] = 1;
        ch[1] = 1;
        *outDataSize = 2 * sizeof(UInt32);
        return 0;
      }
      case kAudioDevicePropertyPreferredChannelLayout: {
        AudioChannelLayout *l = (AudioChannelLayout *)outData;
        size_t sz = offsetof(AudioChannelLayout, mChannelDescriptions) + sizeof(AudioChannelDescription);
        memset(l, 0, sz);
        l->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
        l->mNumberChannelDescriptions = 1;
        l->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Mono;
        *outDataSize = (UInt32)sz;
        return 0;
      }
      case kAudioDevicePropertyZeroTimeStampPeriod: *(UInt32 *)outData = RING_FRAMES; *outDataSize = sizeof(UInt32); return 0;
      case kAudioDevicePropertyClockAlgorithm: *(UInt32 *)outData = kAudioDeviceClockAlgorithmRaw; *outDataSize = sizeof(UInt32); return 0;
      case kAudioDevicePropertyClockIsStable: *(UInt32 *)outData = 1; *outDataSize = sizeof(UInt32); return 0;
    }
  } else if (obj == kObj_Stream_Input) {
    switch (addr->mSelector) {
      case kAudioObjectPropertyBaseClass: *(AudioClassID *)outData = kAudioObjectClassID; *outDataSize = sizeof(AudioClassID); return 0;
      case kAudioObjectPropertyClass: *(AudioClassID *)outData = kAudioStreamClassID; *outDataSize = sizeof(AudioClassID); return 0;
      case kAudioObjectPropertyOwner: *(AudioObjectID *)outData = kObj_Device; *outDataSize = sizeof(AudioObjectID); return 0;
      case kAudioStreamPropertyIsActive: *(UInt32 *)outData = 1; *outDataSize = sizeof(UInt32); return 0;
      case kAudioStreamPropertyDirection: *(UInt32 *)outData = 1; *outDataSize = sizeof(UInt32); return 0;
      case kAudioStreamPropertyTerminalType: *(UInt32 *)outData = kAudioStreamTerminalTypeMicrophone; *outDataSize = sizeof(UInt32); return 0;
      case kAudioStreamPropertyStartingChannel: *(UInt32 *)outData = 1; *outDataSize = sizeof(UInt32); return 0;
      case kAudioStreamPropertyLatency: *(UInt32 *)outData = 0; *outDataSize = sizeof(UInt32); return 0;
      case kAudioStreamPropertyVirtualFormat:
      case kAudioStreamPropertyPhysicalFormat:
        *(AudioStreamBasicDescription *)outData = make_asbd();
        *outDataSize = sizeof(AudioStreamBasicDescription);
        return 0;
      case kAudioStreamPropertyAvailableVirtualFormats:
      case kAudioStreamPropertyAvailablePhysicalFormats: {
        AudioStreamRangedDescription rd;
        rd.mFormat = make_asbd();
        rd.mSampleRateRange.mMinimum = SAMPLE_RATE;
        rd.mSampleRateRange.mMaximum = SAMPLE_RATE;
        *(AudioStreamRangedDescription *)outData = rd;
        *outDataSize = sizeof(AudioStreamRangedDescription);
        return 0;
      }
    }
  }
  return kAudioHardwareUnknownPropertyError;
}

static OSStatus mySetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *addr, UInt32 qSize, const void *qData, UInt32 inDataSize, const void *inData) {
  (void)d; (void)obj; (void)pid; (void)addr; (void)qSize; (void)qData; (void)inDataSize; (void)inData;
  return kAudioHardwareUnsupportedOperationError;
}

static OSStatus myStartIO(AudioServerPlugInDriverRef d, AudioObjectID obj, UInt32 cid) {
  (void)d; (void)obj; (void)cid;
  pthread_mutex_lock(&gLock);
  if (gIOClients == 0) {
    gAnchorHostTime = mach_absolute_time();
    ensure_shm();
  }
  gIOClients++;
  pthread_mutex_unlock(&gLock);
  return 0;
}

static OSStatus myStopIO(AudioServerPlugInDriverRef d, AudioObjectID obj, UInt32 cid) {
  (void)d; (void)obj; (void)cid;
  pthread_mutex_lock(&gLock);
  if (gIOClients > 0) gIOClients--;
  pthread_mutex_unlock(&gLock);
  return 0;
}

static OSStatus myGetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID obj, UInt32 cid, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
  (void)d; (void)obj; (void)cid;
  UInt64 now = mach_absolute_time();
  Float64 ticksPerCycle = gHostTicksPerFrame * (Float64)RING_FRAMES;
  UInt64 cycles = (now > gAnchorHostTime) ? (UInt64)((Float64)(now - gAnchorHostTime) / ticksPerCycle) : 0;
  *outSampleTime = (Float64)(cycles * RING_FRAMES);
  *outHostTime = gAnchorHostTime + (UInt64)((Float64)cycles * ticksPerCycle);
  *outSeed = 1;
  return 0;
}

static OSStatus myWillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID obj, UInt32 cid, UInt32 op, Boolean *outWillDo, Boolean *outWillDoInPlace) {
  (void)d; (void)obj; (void)cid;
  *outWillDo = (op == kAudioServerPlugInIOOperationReadInput);
  *outWillDoInPlace = true;
  return 0;
}

static OSStatus myBeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID obj, UInt32 cid, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *ci) {
  (void)d; (void)obj; (void)cid; (void)op; (void)n; (void)ci;
  return 0;
}

static OSStatus myDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID obj, AudioObjectID stream, UInt32 cid, UInt32 op, UInt32 nFrames, const AudioServerPlugInIOCycleInfo *ci, void *ioMain, void *ioSec) {
  (void)d; (void)obj; (void)stream; (void)cid; (void)ci; (void)ioSec;
  if (op == kAudioServerPlugInIOOperationReadInput && ioMain) {
    float *out = (float *)ioMain;
    memset(out, 0, nFrames * sizeof(float));
    if (gShm) {
      uint64_t total = atomic_load_explicit(&gShm->total_frames, memory_order_acquire);
      uint64_t pos = atomic_load_explicit(&gShm->read_pos, memory_order_relaxed);
      if (pos < total) {
        uint64_t avail = total - pos;
        uint64_t take = avail < nFrames ? avail : nFrames;
        memcpy(out, &gShm->samples[pos], take * sizeof(float));
        atomic_store_explicit(&gShm->read_pos, pos + take, memory_order_release);
      }
    }
  }
  return 0;
}

static OSStatus myEndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID obj, UInt32 cid, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *ci) {
  (void)d; (void)obj; (void)cid; (void)op; (void)n; (void)ci;
  return 0;
}

static AudioServerPlugInDriverInterface gIface = {
  NULL, myQueryInterface, myAddRef, myRelease,
  myInitialize, myCreateDevice, myDestroyDevice,
  myAddDeviceClient, myRemoveDeviceClient,
  myPerformDeviceConfigurationChange, myAbortDeviceConfigurationChange,
  myHasProperty, myIsPropertySettable, myGetPropertyDataSize, myGetPropertyData, mySetPropertyData,
  myStartIO, myStopIO, myGetZeroTimeStamp,
  myWillDoIOOperation, myBeginIOOperation, myDoIOOperation, myEndIOOperation
};
static AudioServerPlugInDriverInterface *gIfacePtr = &gIface;

void *CasperTestMic_Create(CFAllocatorRef alloc, CFUUIDRef typeUUID) {
  (void)alloc;
  if (CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) return &gIfacePtr;
  return NULL;
}
