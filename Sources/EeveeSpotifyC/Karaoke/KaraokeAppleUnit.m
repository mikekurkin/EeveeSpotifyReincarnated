// Apple's own voice isolation (AUSoundIsolation) as a separator: nothing to download and light on the iPhone, but made
// for speech, so it leaves more of the singing in than the voice models do. iOS 16 on; the better quality iOS 18 on.
//
// the unit is a stream with a memory and a delay, and the engine asks for windows. so each window is run through it from
// a clean start, with half a second of the song before it to settle on and its delay's worth of silence after it.
#import <AudioToolbox/AudioToolbox.h>
#import "EeveeKaraoke.h"

enum { kSlice = 1024, kSettle = kKaraokeRate / 2 };
// the unit's parameters and values, by number: the SDK this builds with may be older than their names.
enum { kUnitType = 'vois', kMix = 0, kSoundToIsolate = 1, kHighQualityVoice = 0, kVoice = 1 };

@implementation EeveeKaraokeAppleUnit {
    AudioUnit _unit;
    long _delay;
    // the window being run, from its context on; past `_end` it is silence.
    const float *_sound[2];
    long _end;
    float _scratch[2][kSlice];
}

static OSStatus supply(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus, UInt32 frames, AudioBufferList *data) {
    EeveeKaraokeAppleUnit *self = (__bridge EeveeKaraokeAppleUnit *)refCon;
    long at = (long)time->mSampleTime, real = MAX(0, MIN((long)frames, self->_end - at));
    for (UInt32 c = 0; c < data->mNumberBuffers && c < 2; c++) {
        float *into = data->mBuffers[c].mData;
        if (real > 0) memcpy(into, self->_sound[c] + at, real * sizeof(float));
        memset(into + real, 0, (frames - real) * sizeof(float));
    }
    return noErr;
}

- (instancetype)initWithHighQuality:(BOOL)high {
    if (!(self = [super init])) return nil;
    if (@available(iOS 16.0, macOS 13.0, *)) {} else return nil;
    if (high) {
        if (@available(iOS 18.0, macOS 15.0, *)) {} else return nil;
    }
    AudioComponentDescription description = {kAudioUnitType_Effect, kUnitType, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    if (!component || AudioComponentInstanceNew(component, &_unit) != noErr) return nil;
    AudioStreamBasicDescription format = {kKaraokeRate, kAudioFormatLinearPCM,
        kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved, 4, 1, 4, 2, 32, 0};
    UInt32 slice = kSlice;
    AURenderCallbackStruct callback = {supply, (__bridge void *)self};
    OSStatus status = AudioUnitSetProperty(_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, sizeof format);
    if (!status) status = AudioUnitSetProperty(_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &format, sizeof format);
    if (!status) status = AudioUnitSetProperty(_unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &slice, sizeof slice);
    if (!status) status = AudioUnitSetProperty(_unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, sizeof callback);
    if (!status) status = AudioUnitSetParameter(_unit, kSoundToIsolate, kAudioUnitScope_Global, 0, high ? kHighQualityVoice : kVoice, 0);
    // all wet: the voice alone.
    if (!status) status = AudioUnitSetParameter(_unit, kMix, kAudioUnitScope_Global, 0, 100, 0);
    if (!status) status = AudioUnitInitialize(_unit);
    if (status) return nil;
    Float64 delay = 0;
    UInt32 size = sizeof delay;
    AudioUnitGetProperty(_unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &delay, &size);
    _delay = lround(delay * kKaraokeRate);
    return self;
}

- (void)dealloc {
    if (!_unit) return;
    AudioUnitUninitialize(_unit);
    AudioComponentInstanceDispose(_unit);
}

- (int)contextFrames {
    return kSettle;
}

- (BOOL)separateLeft:(const float *)left right:(const float *)right vocalsLeft:(float *)vocalsLeft
         vocalsRight:(float *)vocalsRight error:(NSError **)error {
    _sound[0] = left - kSettle;
    _sound[1] = right - kSettle;
    _end = kSettle + kKaraokeWindowFrames;
    float *const vocals[2] = {vocalsLeft, vocalsRight};
    long skip = kSettle + _delay, total = skip + kKaraokeWindowFrames;
    AudioUnitReset(_unit, kAudioUnitScope_Global, 0);
    for (long at = 0; at < total; at += kSlice) {
        struct { AudioBufferList list; AudioBuffer second; } buffers = {{2, {{1, sizeof _scratch[0], _scratch[0]}}}, {1, sizeof _scratch[1], _scratch[1]}};
        AudioTimeStamp time = {.mSampleTime = at, .mFlags = kAudioTimeStampSampleTimeValid};
        AudioUnitRenderActionFlags flags = 0;
        OSStatus status = AudioUnitRender(_unit, &flags, &time, 0, kSlice, &buffers.list);
        if (status != noErr) {
            if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
            return NO;
        }
        // the part of this slice that is the window's, past the context and the unit's delay.
        long from = MAX(at, skip), to = MIN(at + kSlice, total);
        for (int c = 0; c < 2 && to > from; c++) memcpy(vocals[c] + (from - skip), (float *)buffers.list.mBuffers[c].mData + (from - at), (to - from) * sizeof(float));
    }
    return YES;
}

@end
