// the karaoke engine against a mixer and a separator that are known exactly, so every frame it plays can be checked:
// nothing of the song skipped or repeated, the right part of it heard, and the clock's correction true.
// built and run by Scripts/run-tests.sh.
#import <Foundation/Foundation.h>
#import "KaraokeEngine.h"

static int sg_checks, sg_failed;
#define CHECK(condition, ...) do { sg_checks++; if (!(condition)) { sg_failed++; printf("FAIL %s:%d: ", __func__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

// the song: music the same in both channels, vocals opposite in them, so half their difference is the vocals exactly.
static float musicAt(uint64_t frame, double rate) { return 0.3f * (float)sin(2 * M_PI * fmod(220.0 * frame / rate, 1)); }
static float vocalsAt(uint64_t frame, double rate) { return 0.2f * (float)sin(2 * M_PI * fmod(1000.0 * frame / rate, 1)); }

@interface Halves : NSObject <EeveeKaraokeSeparator>
@property (nonatomic) int contextFrames;
@property (nonatomic) useconds_t takes;
@property (nonatomic) BOOL fails;
@property (atomic) int contextErrors, windows;
@end

@implementation Halves
- (BOOL)separateLeft:(const float *)left right:(const float *)right vocalsLeft:(float *)vocalsLeft vocalsRight:(float *)vocalsRight error:(NSError **)error {
    if (self.takes) usleep(self.takes);
    if (self.fails) {
        *error = [NSError errorWithDomain:@"Test" code:1 userInfo:nil];
        return NO;
    }
    for (int i = 0; i < kKaraokeWindowFrames; i++) {
        vocalsLeft[i] = (left[i] - right[i]) / 2;
        vocalsRight[i] = -vocalsLeft[i];
    }
    // the context runs on into the window: no step larger than the song itself makes.
    for (int i = -self.contextFrames + 1; i <= 0; i++) {
        BOOL starts = left[i - 1] == 0 && right[i - 1] == 0;
        if (!starts && fabsf(left[i] - left[i - 1]) > 0.06f) self.contextErrors++;
    }
    self.windows++;
    return YES;
}
@end

typedef struct {
    uint64_t next;          // the frame the mixer hands over next
    double rate;
    uint64_t decodedTo;     // past here it marks its sound silent, 0 for no end
} Mixer;

static OSStatus pull(void *context, UInt32 frames, float *left, float *right, UInt32 *sounding) {
    Mixer *mixer = context;
    UInt32 real = mixer->decodedTo ? (UInt32)MIN((uint64_t)frames, mixer->decodedTo > mixer->next ? mixer->decodedTo - mixer->next : 0) : frames;
    for (UInt32 i = 0; i < frames; i++) {
        float m = i < real ? musicAt(mixer->next + i, mixer->rate) : 0, v = i < real ? vocalsAt(mixer->next + i, mixer->rate) : 0;
        left[i] = m + v;
        right[i] = m - v;
    }
    mixer->next += sounding ? real : frames;
    if (sounding) *sounding = real;
    return noErr;
}

enum { kSlice = 512 };
static const float kExact = 1e-6f;   // what taking the two parts of a frame apart rounds
typedef enum { kSong, kMusic, kVocals } Part;
static const double kKeepingUp = 0;

// a window's sound is in and the worker has yet to write its vocals.
static BOOL owesAWindow(KaraokeEngine *engine, double rate) {
    KaraokeEngineStats stats = KaraokeEngineReadStats(engine);
    return stats.windows + stats.failures == 0 ? stats.written >= 2 * rate : (double)(stats.written - stats.played) / rate - stats.ready >= 2;
}

// renders `seconds`, `speed` times as fast as it plays, or for a speed of kKeepingUp no faster than the worker keeps up with,
// so a busy computer does not change what is heard. checks each frame against the song from `*heard` on: as `part`, as
// the whole song, or on the way between the two. the seconds of it that were `part`.
static double play(KaraokeEngine *engine, Mixer *mixer, uint64_t *heard, double seconds, double speed, Part part, float tolerance) {
    float left[kSlice], right[kSlice];
    uint64_t frames = (uint64_t)(seconds * mixer->rate), as = 0, of = 0, wrong = 0;
    CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
    for (uint64_t done = 0; done < frames; done += kSlice) {
        KaraokeEngineRender(engine, mixer->rate, kSlice, left, right, pull, mixer);
        for (int i = 0; i < kSlice; i++) {
            float m = musicAt(*heard + i, mixer->rate), v = vocalsAt(*heard + i, mixer->rate);
            // what was heard, taken apart again.
            float gotMusic = (left[i] + right[i]) / 2, gotVocals = (left[i] - right[i]) / 2;
            BOOL musicWhole = fabsf(gotMusic - m) <= tolerance, vocalsWhole = fabsf(gotVocals - v) <= tolerance;
            BOOL musicGone = fabsf(gotMusic) <= tolerance, vocalsGone = fabsf(gotVocals) <= tolerance;
            // faded, a part is the song's own at a gain from 0 to 1.
            BOOL musicFaded = fabsf(gotMusic) <= fabsf(m) + tolerance && gotMusic * m >= -tolerance;
            BOOL vocalsFaded = fabsf(gotVocals) <= fabsf(v) + tolerance && gotVocals * v >= -tolerance;
            BOOL right_ = part == kSong ? musicWhole && vocalsWhole : part == kMusic ? musicWhole && vocalsFaded : musicFaded && vocalsWhole;
            wrong += !right_;
            // told only where the part that should be gone is loud.
            BOOL tells = part == kMusic ? fabsf(v) > 0.1f : part == kVocals ? fabsf(m) > 0.1f : YES;
            of += tells;
            as += tells && (part == kMusic ? vocalsGone : part == kVocals ? musicGone : YES);
        }
        *heard += kSlice;
        for (int i = 0; speed == kKeepingUp && i < 20000 && owesAWindow(engine, mixer->rate); i++) usleep(250);
        if (speed == kKeepingUp) continue;
        double ahead = (done + kSlice) / mixer->rate / speed - (CFAbsoluteTimeGetCurrent() - began);
        if (ahead > 0) usleep((useconds_t)(ahead * 1e6));
    }
    CHECK(wrong == 0, "%llu of %llu frames are not the song's", wrong, frames);
    return of ? seconds * as / of : 0;
}

static void offPassesThrough(void) {
    KaraokeEngine *engine = KaraokeEngineCreate();
    Mixer mixer = {.rate = 44100};
    uint64_t heard = 0;
    play(engine, &mixer, &heard, 2, 1000, kSong, kExact);
    CHECK(mixer.next == heard && KaraokeEngineLead(engine) == 0, "off, something was read ahead");
    KaraokeEngineDestroy(engine);
}

static void separates(double rate, int context) {
    KaraokeEngine *engine = KaraokeEngineCreate();
    Halves *halves = [Halves new];
    halves.contextFrames = context;
    float tolerance = rate == 44100 ? 1e-4f : 4e-3f;   // 48 kHz goes through two conversions
    Mixer mixer = {.rate = rate};
    uint64_t heard = 0;
    KaraokeEngineSetSeparator(engine, halves);
    KaraokeEngineSetLevel(engine, 0);
    KaraokeEngineSetOn(engine, true);
    play(engine, &mixer, &heard, 5, kKeepingUp, kMusic, tolerance);
    double gone = play(engine, &mixer, &heard, 6, kKeepingUp, kMusic, tolerance);
    CHECK(gone > 5.8, "at %.0f Hz the vocals were gone for %.2f s of 6", rate, gone);
    double lead = KaraokeEngineLead(engine);
    CHECK(lead > 2.4 && lead < 3.2, "the lead settled at %.2f s", lead);
    KaraokeEngineSetLevel(engine, 2);
    play(engine, &mixer, &heard, 0.1, kKeepingUp, kVocals, 1);
    double alone = play(engine, &mixer, &heard, 4, kKeepingUp, kVocals, tolerance);
    CHECK(alone > 3.8, "at %.0f Hz the vocals were alone for %.2f s of 4", rate, alone);
    CHECK(halves.contextErrors == 0, "%d steps in the context", halves.contextErrors);
    // held: the song as it is, the lead kept, and the vocals back out within a second once let go.
    KaraokeEngineSetLevel(engine, 0);
    KaraokeEngineSetHeld(engine, true);
    play(engine, &mixer, &heard, 0.5, 1000, kSong, 1);
    play(engine, &mixer, &heard, 3, 1000, kSong, kExact);
    CHECK(fabs(KaraokeEngineLead(engine) - lead) < 0.3, "held, the lead went from %.2f to %.2f s", lead, KaraokeEngineLead(engine));
    KaraokeEngineSetHeld(engine, false);
    play(engine, &mixer, &heard, 1, kKeepingUp, kMusic, tolerance);
    gone = play(engine, &mixer, &heard, 2, kKeepingUp, kMusic, tolerance);
    CHECK(gone > 1.9, "let go, the vocals were gone for %.2f s of 2", gone);
    // switched off with a cap of 0: the lead drains with every frame of it played, and the mixer is straight on again.
    KaraokeEngineSetOn(engine, false);
    KaraokeEngineSetLeadCap(engine, 0);
    play(engine, &mixer, &heard, 0.3, 1000, kMusic, tolerance);
    play(engine, &mixer, &heard, 2 * lead + 1, 1000, kSong, kExact);
    CHECK(KaraokeEngineLead(engine) == 0 && mixer.next == heard, "off, %.3f s are still held", KaraokeEngineLead(engine));
    CHECK(KaraokeEngineReadStats(engine).dropped == 0, "sound was dropped with no flush");
    KaraokeEngineDestroy(engine);
}

// a seek: the lead goes, and the seconds to take off Spotify's clock are true before and after, whenever its report was made.
static void flushes(void) {
    KaraokeEngine *engine = KaraokeEngineCreate();
    Halves *halves = [Halves new];
    Mixer mixer = {.rate = 44100};
    uint64_t heard = 0;
    KaraokeEngineSetSeparator(engine, halves);
    KaraokeEngineSetLevel(engine, 0);
    KaraokeEngineSetOn(engine, true);
    CFAbsoluteTime first = CFAbsoluteTimeGetCurrent();   // a report before anything was read ahead
    usleep(2000);
    play(engine, &mixer, &heard, 6, kKeepingUp, kMusic, 1e-4f);
    CHECK(fabs(KaraokeEngineLeadAt(engine, first)) < 1e-9, "a report from before the lead is off by %.3f s", KaraokeEngineLeadAt(engine, first));
    double lead = KaraokeEngineLead(engine);
    CFAbsoluteTime second = CFAbsoluteTimeGetCurrent();
    CHECK(fabs(KaraokeEngineLeadAt(engine, second) - lead) < 1e-6, "a report now is off by %.3f s, %.3f s are held", KaraokeEngineLeadAt(engine, second), lead);
    KaraokeEngineFlush(engine);
    CHECK(KaraokeEngineLead(engine) == 0, "the lead does not read as dropped");
    CHECK(fabs(KaraokeEngineLeadAt(engine, second)) < 1e-6 && fabs(KaraokeEngineLeadAt(engine, first) + lead) < 1e-6, "a flush asked for is not in the clock's correction");
    heard = mixer.next;   // what was held is skipped
    play(engine, &mixer, &heard, 0.05, kKeepingUp, kSong, 1e-4f);
    CHECK(fabs(KaraokeEngineReadStats(engine).dropped - lead) < 1e-6, "%.3f s dropped of %.3f", KaraokeEngineReadStats(engine).dropped, lead);
    CHECK(fabs(KaraokeEngineLeadAt(engine, second)) < 1e-6, "after the flush the report is off by %.3f s", KaraokeEngineLeadAt(engine, second));
    play(engine, &mixer, &heard, 4, kKeepingUp, kMusic, 1e-4f);
    double gone = play(engine, &mixer, &heard, 2, kKeepingUp, kMusic, 1e-4f);
    CHECK(gone > 1.9, "after a seek the vocals were gone for %.2f s of 2", gone);
    KaraokeEngineDestroy(engine);
}

// sound Spotify has not decoded yet is waited for, not taken for silence.
static void waitsForTheDecoder(void) {
    KaraokeEngine *engine = KaraokeEngineCreate();
    Mixer mixer = {.rate = 44100, .decodedTo = 44100};
    uint64_t heard = 0;
    KaraokeEngineSetSeparator(engine, [Halves new]);
    KaraokeEngineSetLevel(engine, 0);
    KaraokeEngineSetOn(engine, true);
    for (int i = 1; i < 60; i++) {
        mixer.decodedTo = 44100 + 44100 * 13 / 10 * (uint64_t)i / 10;   // 1.3 times as fast as it plays
        play(engine, &mixer, &heard, 0.1, kKeepingUp, kMusic, 1e-4f);
    }
    CHECK(KaraokeEngineReadStats(engine).aheadStops > 0, "the decoder was never waited for");
    CHECK(KaraokeEngineLead(engine) > 1, "only %.2f s are held", KaraokeEngineLead(engine));
    KaraokeEngineDestroy(engine);
}

// a separator that cannot keep up: the song goes back to what it was and stays so, until another is tried.
static void givesUp(void) {
    KaraokeEngine *engine = KaraokeEngineCreate();
    Halves *slow = [Halves new];
    Mixer mixer = {.rate = 44100};
    uint64_t heard = 0;
    KaraokeEngineSetSeparator(engine, slow);
    KaraokeEngineSetLevel(engine, 0);
    KaraokeEngineSetOn(engine, true);
    play(engine, &mixer, &heard, 6, kKeepingUp, kMusic, 1e-4f);
    KaraokeEngineStats before = KaraokeEngineReadStats(engine);
    slow.takes = 400000;   // 4.8 s of the song at this pace, for 1.75 s of it
    KaraokeEngineHoldBudget(engine, true);
    play(engine, &mixer, &heard, 14, 12, kMusic, 1e-4f);
    CHECK(!KaraokeEngineGaveUp(engine), "it gave up while a faster copy was on its way");
    KaraokeEngineHoldBudget(engine, false);
    play(engine, &mixer, &heard, 14, 12, kMusic, 1e-4f);
    CHECK(KaraokeEngineGaveUp(engine), "it never gave up");
    // a window under way at either end counts for a part.
    KaraokeEngineStats after = KaraokeEngineReadStats(engine);
    double windows = after.windows - before.windows, spent = after.modelSeconds - before.modelSeconds;
    CHECK(windows > 2 && spent >= 0.4 * (windows - 1), "%.2f s counted for %.0f windows of 0.4 s", spent, windows);
    play(engine, &mixer, &heard, 1, 1000, kSong, 1e-4f);
    KaraokeEngineSetSeparator(engine, [Halves new]);
    CHECK(!KaraokeEngineGaveUp(engine), "another separator is not tried");
    play(engine, &mixer, &heard, 4, kKeepingUp, kMusic, 1e-4f);
    double gone = play(engine, &mixer, &heard, 2, kKeepingUp, kMusic, 1e-4f);
    CHECK(gone > 1.9, "with another separator the vocals were gone for %.2f s of 2", gone);
    KaraokeEngineDestroy(engine);
}

static void failsQuietly(void) {
    KaraokeEngine *engine = KaraokeEngineCreate();
    Halves *broken = [Halves new];
    broken.fails = YES;
    Mixer mixer = {.rate = 44100};
    uint64_t heard = 0;
    KaraokeEngineSetSeparator(engine, broken);
    KaraokeEngineSetLevel(engine, 0);
    KaraokeEngineSetOn(engine, true);
    play(engine, &mixer, &heard, 5, 12, kSong, 1e-4f);
    KaraokeEngineStats stats = KaraokeEngineReadStats(engine);
    // the first try is at two seconds of sound, another at each second more.
    CHECK(stats.failures > 0 && stats.failures * mixer.rate < stats.written && KaraokeEngineError(engine), "%llu failures in %.1f s", stats.failures, stats.written / mixer.rate);
    KaraokeEngineDestroy(engine);
}

int main(void) {
    @autoreleasepool {
        dispatch_group_t group = dispatch_group_create();
        // the ones that wait out their pace run beside each other.
        void (^tests[])(void) = {
            ^{ offPassesThrough(); }, ^{ separates(44100, 0); }, ^{ separates(48000, 0); }, ^{ separates(44100, 22050); }, ^{ separates(48000, kKaraokeMostContext); },
            ^{ flushes(); }, ^{ waitsForTheDecoder(); }, ^{ givesUp(); }, ^{ failsQuietly(); },
        };
        for (size_t i = 0; i < sizeof tests / sizeof *tests; i++) dispatch_group_async(group, dispatch_queue_create(NULL, NULL), tests[i]);
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
        printf("KaraokeEngine: %d checks, %d failed\n", sg_checks, sg_failed);
        return sg_failed != 0;
    }
}
