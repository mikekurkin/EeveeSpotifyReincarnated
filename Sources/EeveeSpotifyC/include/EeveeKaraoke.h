// karaoke: the vocals of what Spotify plays turned down, or heard alone (Karaoke/README.md). this is the sound's side;
// which model runs, when, and what the screen says is Swift's (Sources/EeveeSpotify/Karaoke/Session).
// main thread only, unless a line says otherwise.
#import <CoreML/CoreML.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

enum {
    kKaraokeRate = 44100,
    kKaraokeWindowFrames = 88200,   // two seconds
    kKaraokeHopFrames = 77175,      // 1.75 s between windows, so neighbours share a quarter of a second
    kKaraokeMostContext = 255780,   // 5.8 s
};

// anything that can take the vocals out of a song: two seconds of 44.1 kHz stereo in, its vocals out. one separator is
// used by one thread at a time, the engine's worker.
@protocol EeveeKaraokeSeparator <NSObject>
// the frames right before the window it wants to hear too, at most kKaraokeMostContext: `left` and `right` can be read
// from -contextFrames on. silent where there is no song before.
@property (nonatomic, readonly) int contextFrames;
- (BOOL)separateLeft:(const float *)left right:(const float *)right vocalsLeft:(float *)vocalsLeft
         vocalsRight:(float *)vocalsRight error:(NSError **)error;
@end

// a downloaded voice model (KaraokeVoiceModel.m).
API_AVAILABLE(ios(16.0), macos(13.0))
@interface EeveeKaraokeVoiceModel : NSObject <EeveeKaraokeSeparator>
- (nullable instancetype)initWithModel:(MLModel *)model NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
// a copy of it on the Neural Engine, already warm, which then takes every window; nil takes it away. any thread.
- (void)setFastModel:(nullable MLModel *)model NS_SWIFT_NAME(setFastModel(_:));
// that copy failed a window and is not used any more. any thread.
@property (nonatomic, readonly) BOOL fastFailed;
// one prediction of silence, which Core ML spends allocating and specializing, so the first real window does not. any thread.
+ (BOOL)warmUp:(MLModel *)model error:(NSError **)error;
@end

// HTDemucs (KaraokeHTDemucs.m), for a copy on the processor.
API_AVAILABLE(ios(16.0), macos(13.0))
@interface EeveeKaraokeHTDemucs : NSObject <EeveeKaraokeSeparator>
- (nullable instancetype)initWithModel:(MLModel *)model NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
+ (BOOL)warmUp:(MLModel *)model error:(NSError **)error;
@end

// Apple's own voice isolation (KaraokeAppleUnit.m).
@interface EeveeKaraokeAppleUnit : NSObject <EeveeKaraokeSeparator>
// nil when this iOS does not have the unit (16 on), or not at this quality (18 on).
- (nullable instancetype)initWithHighQuality:(BOOL)high NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

// where karaoke's log lines go, on any thread but a render thread.
void EeveeKaraokeSetLog(void (^log)(NSString *message));
// whether Spotify's sound comes through the engine and its clock can be corrected; NO until Spotify first plays.
BOOL EeveeKaraokeAvailable(void);

// reads ahead and separates; off, what is held ahead plays out and Spotify's sound is untouched again.
void EeveeKaraokeSetOn(BOOL on);
// the song plays as it is with what is held ahead kept, so letting go is quick.
void EeveeKaraokeSetHeld(BOOL held);
void EeveeKaraokeSetSeparator(_Nullable id<EeveeKaraokeSeparator> separator);
// 0 the vocals gone, 1 as the song has them, 2 the vocals alone.
void EeveeKaraokeSetLevel(float level);
// a faster copy of the model is on its way: falling behind meanwhile is no reason to give up.
void EeveeKaraokeHoldBudget(BOOL held);

typedef struct {
    bool mixing;            // the level is heard now
    bool gaveUp;            // the separator fell short for 8 s: the song plays as it is until another is set or it is switched on again
    bool formatRefused;     // Spotify's sound is in a format karaoke does not take
    bool silentHere;        // Spotify says it plays, but nothing has come through here for 3 s: another device plays it
    double lead;            // seconds held ahead of what plays
    double averageMS;       // a two second window's separation; one is due every 1750 ms
    double modelSeconds;    // spent separating since launch
    unsigned long long windows, failures;
} EeveeKaraokeFacts;
EeveeKaraokeFacts EeveeKaraokeReadFacts(void);
// why the last window failed, nil when it did not.
NSString *_Nullable EeveeKaraokeError(void);
// the URI of the song that is heard now and the seconds into it: the one before while its end is still held ahead of a
// new one Spotify already reports. nil before Spotify's player reported any.
NSString *_Nullable EeveeKaraokeHeardTrack(double *_Nullable position);
// the memory left to the process before iOS closes it, 0 for unknown. any thread.
unsigned long long EeveeKaraokeMemoryLeft(void);

typedef struct {
    double processorSeconds, processorJoules;   // this process's since launch; the joules are -1 when iOS does not tell
    int pressure;                               // iOS's own heat level, finer than NSProcessInfoThermalState; -1 for unknown
} EeveeKaraokeHeatFacts;
EeveeKaraokeHeatFacts EeveeKaraokeReadHeat(void);

NS_ASSUME_NONNULL_END
