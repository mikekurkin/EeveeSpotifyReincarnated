// the engine on Spotify's sound: put into the chain SpeedPitchEngine.m takes over, kept true to Spotify's seeks, skips
// and track changes, and taken off its clock (README.md).
//
// the lead is sound Spotify's decoder has handed over and the speaker has not played yet, and Spotify's clock counts
// what the decoder handed over when the player reports. -[SPTPlayerState position] runs that on by the time since, and
// the player reports on a change, not as it plays. so what is heard is the position less the lead held when that line
// of the clock began, less what was dropped since: a lead filling after a report does not move what is heard. a state
// stamped again on the same line is the same report, so the lead is looked up by the line and not by the state's stamp.
//
// a seek, a skip or a stop drops the lead, and so does a track changing well before the last one ended: something new
// was played. until a seek or a skip lands, nothing is read ahead, as the mixer still hands over what came before it.
// on the queue's last track the lead is let play out a second before the end, where Spotify may stop its output.
//
// from Vitrine's Sing.x (README.md).
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <os/proc.h>
#endif
#import "../Shared/LogSink.h"
#import "../SpeedPitch/SpeedPitchPrivate.h"
#import "EeveeKaraoke.h"
#import "KaraokeEngine.h"
#import "KaraokeStage.h"

// only what this file reads; the names are Spotify's.
@interface SPTPlayerTrack : NSObject
@property (nonatomic, readonly) id URI;
@end

@interface SPTPlayerOptions : NSObject
@property (nonatomic, readonly) BOOL repeatingContext, repeatingTrack;
@end

@interface SPTPlayerState : NSObject
@property (nonatomic, readonly) SPTPlayerTrack *track;
@property (nonatomic, readonly) SPTPlayerOptions *options;
@property (nonatomic, readonly) BOOL isPaused, isPlaying;
@property (nonatomic, readonly) double duration;
@property (nonatomic, readonly) NSDate *timestamp;
@property (nonatomic, readonly) NSArray *future;   // the tracks to come
@end

static const NSTimeInterval kWatchEvery = 0.5;
// a seek or a skip lands once Spotify reports within this of where it was asked to go, or is given up on.
static const double kLandedNear = 0.3, kLandWithin = 5;
// a track changing more than this before the last one's end is something new played, not the next track; the next one of
// the queue, up to Spotify's longest crossfade more.
static const double kEndSlack = 2, kCrossfadeMost = 12;
static const double kEndMargin = 1;
// Spotify playing with nothing through the engine this long: another device plays it.
static const double kSilentFor = 3;

static _Atomic(KaraokeEngine *) sg_engine;   // made the first time karaoke is on, never freed
static atomic_bool sg_inside, sg_refused;
static _Atomic(const void *) sg_output;      // the music's output, last
static _Atomic CFAbsoluteTime sg_renderedAt;
static _Atomic CFAbsoluteTime sg_flushedAt;  // our own flushes, each of which comes with a report of Spotify's
static BOOL sg_on;                           // main thread

static void KLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void KLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    EeveeLogSinkWrite(EeveeLogKaraoke, format, args);
    va_end(args);
}

static KaraokeEngine *engineNow(void) {
    return atomic_load_explicit(&sg_engine, memory_order_acquire);
}

#pragma mark - the render thread

typedef struct {
    KaraokeSourcePull pull;
    void *context;
} Source;

static OSStatus pullSource(void *context, UInt32 frames, float *left, float *right, UInt32 *sounding) {
    Source *source = context;
    struct { AudioBufferList list; AudioBuffer second; } buffers = {{2, {{1, frames * 4, left}}}, {1, frames * 4, right}};
    return source->pull(source->context, frames, &buffers.list, sounding);
}

OSStatus KaraokeStageRender(const void *output, double rate, UInt32 frames, AudioBufferList *data, KaraokeSourcePull pull, void *context) {
    KaraokeEngine *engine = engineNow();
    // one render thread at a time: as the music moves to another output, the old one's last render may still run.
    if (!engine || atomic_exchange(&sg_inside, true)) return pull(context, frames, data, NULL);
    atomic_store_explicit(&sg_renderedAt, CFAbsoluteTimeGetCurrent(), memory_order_relaxed);
    BOOL takes = KaraokeEngineTakesRate(rate) && data->mNumberBuffers == 2;
    for (UInt32 b = 0; takes && b < 2; b++) {
        takes = data->mBuffers[b].mData && data->mBuffers[b].mNumberChannels == 1 && data->mBuffers[b].mDataByteSize >= frames * sizeof(float);
    }
    atomic_store_explicit(&sg_refused, !takes, memory_order_relaxed);
    // what is held ahead was the other output's, or in the other format.
    if (atomic_exchange_explicit(&sg_output, output, memory_order_relaxed) != output || !takes) KaraokeEngineFlush(engine);
    Source source = {pull, context};
    OSStatus status = takes ? KaraokeEngineRender(engine, rate, frames, data->mBuffers[0].mData, data->mBuffers[1].mData, pullSource, &source)
                            : pull(context, frames, data, NULL);
    atomic_store(&sg_inside, false);
    return status;
}

#pragma mark - the clock

// Spotify's clock runs on lines: a position at a moment, run on at the playback speed (paused, it holds). two states are
// one line when they put the clock within kSameLine of each other at the same speed.
typedef struct {
    double origin;            // the position at the reference date, running; the held position, paused
    double speed;
    BOOL paused;
    CFAbsoluteTime firstAt;   // when the line began, by the first state of it seen
} ClockLine;
enum { kLines = 8 };
static const double kSameLine = 0.25;
static ClockLine sg_lines[kLines];
static unsigned sg_lineCount;
static os_unfair_lock sg_linesLock = OS_UNFAIR_LOCK_INIT;

BOOL KaraokeInUse(void) {
    return engineNow() != NULL;
}

double KaraokeHeldLead(void) {
    return KaraokeEngineLead(engineNow());
}

double KaraokeLeadFor(CFAbsoluteTime stamp, double asOf, double speed, BOOL paused) {
    KaraokeEngine *engine = engineNow();
    if (!engine) return 0;
    if (paused) speed = 0;
    double origin = asOf - stamp * speed;
    CFAbsoluteTime first = stamp, flushed = atomic_load_explicit(&sg_flushedAt, memory_order_relaxed);
    os_unfair_lock_lock(&sg_linesLock);
    BOOL found = NO;
    for (unsigned k = 0; k < MIN(sg_lineCount, (unsigned)kLines) && !found; k++) {
        ClockLine *line = &sg_lines[(sg_lineCount - 1 - k) % kLines];
        // a state stamped after a seek or a skip is that report, a new line even where it runs on from the last.
        BOOL reported = line->firstAt < flushed && flushed <= stamp;
        if (!reported && line->paused == paused && fabs(line->speed - speed) < 1e-3 && fabs(line->origin - origin) < kSameLine * fmax(1, speed)) {
            first = line->firstAt;
            found = YES;
        }
    }
    if (!found) sg_lines[sg_lineCount++ % kLines] = (ClockLine){origin, speed, paused, stamp};
    os_unfair_lock_unlock(&sg_linesLock);
    return KaraokeEngineLeadAt(engine, first);
}

#pragma mark - seeks, skips and tracks

// one record: Spotify may ask for a seek on any thread, and the main one looks for where it lands.
static os_unfair_lock sg_commandLock = OS_UNFAIR_LOCK_INIT;
static _Atomic CFAbsoluteTime sg_commandAt;   // 0 with none on its way
static double sg_commandTarget;

static SPTPlayerState *sg_state;              // the last one reported, main thread like all below
static NSString *sg_track, *sg_before;        // the URI reported last, and the one it followed when that played to its end
static double sg_beforeDuration, sg_lastRaw = -1, sg_lastHanded = -1, sg_lastDuration;
static NSString *sg_expected;                 // the next in the queue
static NSTimer *sg_watch;

static NSString *textOf(id uri) {
    if ([uri isKindOfClass:NSURL.class]) return [uri absoluteString];
    return [uri isKindOfClass:NSString.class] ? uri : [uri description];
}

static void flush(NSString *why) {
    KaraokeEngine *engine = engineNow();
    double lead = KaraokeEngineLead(engine);
    if (!engine || lead <= 0) return;
    atomic_store(&sg_flushedAt, CFAbsoluteTimeGetCurrent());
    KaraokeEngineFlush(engine);
    KLog(@"%@: the %.1f s held ahead are dropped", why, lead);
}

void KaraokeCommanded(double target) {
    KaraokeEngine *engine = engineNow();
    if (!engine) return;
    os_unfair_lock_lock(&sg_commandLock);
    sg_commandTarget = target;
    atomic_store(&sg_commandAt, CFAbsoluteTimeGetCurrent());
    os_unfair_lock_unlock(&sg_commandLock);
    KaraokeEngineSetLeadCap(engine, 0);
    // last: flushed before the cap, the engine could read ahead again what comes before the jump.
    flush(@"Spotify seeks or skips");
}

void KaraokeStopped(void) {
    flush(@"Spotify stops");
}

// the track after this one, the same one on repeat; nil at the end of the queue.
static NSString *nextTrack(SPTPlayerState *state) {
    if ([state respondsToSelector:@selector(options)] && [state.options respondsToSelector:@selector(repeatingTrack)] && state.options.repeatingTrack) return textOf(state.track.URI);
    id future = [state respondsToSelector:@selector(future)] ? state.future : nil;
    id next = [future isKindOfClass:NSArray.class] ? [future firstObject] : nil;
    return [next respondsToSelector:@selector(URI)] ? textOf([next URI]) : nil;
}

static BOOL repeatsAll(SPTPlayerState *state) {
    return [state respondsToSelector:@selector(options)] && [state.options respondsToSelector:@selector(repeatingContext)] && state.options.repeatingContext;
}

static double durationOf(SPTPlayerState *state) {
    return [state respondsToSelector:@selector(duration)] ? state.duration : 0;
}

// the clock as it is now, and how far into the track the decoder is: Spotify's clock leaves out the lead that filled since
// its last report.
static void readClock(void) {
    sg_lastRaw = SpeedPitchClockRawPosition(sg_state, NULL);
    // looked up soon after it is reported, a report's lead is kept for as long as it stands (KaraokeEngineLeadAt).
    double heard = SpeedPitchClockHeardPosition(sg_state);
    sg_lastHanded = sg_lastRaw < 0 ? -1 : heard + KaraokeEngineLead(engineNow());
    sg_lastDuration = durationOf(sg_state);
}

static void updateCap(void) {
    KaraokeEngine *engine = engineNow();
    if (!engine) return;
    double cap = INFINITY, duration = durationOf(sg_state);
    // off, what is held plays out, every frame of it, and Spotify's sound is its own again.
    if (!sg_on || atomic_load(&sg_commandAt)) cap = 0;
    else if (duration > 0 && !nextTrack(sg_state) && !repeatsAll(sg_state)) cap = fmax(0, duration - SpeedPitchClockRawPosition(sg_state, NULL) - kEndMargin);
    KaraokeEngineSetLeadCap(engine, cap);
}

// the seek or skip on its way landed, or is given up on: the lead is read ahead again.
static void checkLanding(BOOL newTrack) {
    if (!atomic_load(&sg_commandAt)) return;
    os_unfair_lock_lock(&sg_commandLock);
    CFAbsoluteTime asked = atomic_load(&sg_commandAt);
    double target = sg_commandTarget;
    os_unfair_lock_unlock(&sg_commandLock);
    double at = -1;
    if (sg_state) SpeedPitchClockRawPosition(sg_state, &at);
    // a report from before the command can be near the target too.
    BOOL after = sg_state.timestamp.timeIntervalSinceReferenceDate >= asked;
    BOOL landed = after && (target < 0 || newTrack || fabs(at - target) < kLandedNear);
    double waited = CFAbsoluteTimeGetCurrent() - asked;
    if (!landed && waited < kLandWithin) return;
    // another asked for meanwhile is still on its way.
    if (!atomic_compare_exchange_strong(&sg_commandAt, &asked, 0)) return;
    KLog(@"%@ %.2f s after it was asked, at %.2f s: reads ahead again", landed ? @"landed" : @"no landing reported", waited, at);
}

// Spotify says it plays, but nothing has come through here for a while: another device plays it.
static BOOL silentHere(void) {
    static CFAbsoluteTime playsSince;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL plays = engineNow() && sg_state.isPlaying && !sg_state.isPaused;
    if (!plays) playsSince = 0;
    else if (playsSince <= 0) playsSince = now;
    return plays && now - fmax(playsSince, atomic_load(&sg_renderedAt)) > kSilentFor;
}

// every kWatchEvery while karaoke is on or something is still held.
static void tick(void) {
    KaraokeEngine *engine = engineNow();
    if (sg_state) readClock();
    checkLanding(NO);
    updateCap();
    // that device's clock is the right one, with nothing held here to take off it.
    if (silentHere()) flush(@"another device plays");
    static CFAbsoluteTime told;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - told >= 30) {
        told = now;
        KaraokeEngineStats stats = KaraokeEngineReadStats(engine);
        KLog(@"%llu windows, %.0f ms each of 1750, %llu failed; lead %.2f s of %.2f, %.2f s separated ahead, %llu frames dry, %.1f s dropped, "
             @"%llu stops for the decoder; Spotify at %.2f s, heard at %.2f s", stats.windows, stats.averageMS, stats.failures, stats.lead, stats.targetLead,
             fmax(0, stats.ready), stats.dryFrames, stats.dropped, stats.aheadStops, sg_lastRaw, sg_state ? SpeedPitchClockHeardPosition(sg_state) : -1);
    }
    if (sg_on || KaraokeEngineLead(engine) > 0 || atomic_load(&sg_commandAt)) return;
    [sg_watch invalidate];
    sg_watch = nil;
}

static void watch(void) {
    if (sg_watch) return;
    sg_watch = [NSTimer timerWithTimeInterval:kWatchEvery repeats:YES block:^(NSTimer *timer) { tick(); }];
    sg_watch.tolerance = kWatchEvery / 10;
    // while a list scrolls too.
    [NSRunLoop.mainRunLoop addTimer:sg_watch forMode:NSRunLoopCommonModes];
    tick();
}

void KaraokeNoteState(id reported) {
    SPTPlayerState *state = reported;
    NSString *track = textOf(state.track.URI);
    BOOL another = track && sg_track && ![track isEqualToString:sg_track];
    if (another) {
        // a new track well before the last one's end was played, not reached: what is held ahead is the old one's.
        double slack = kEndSlack + kWatchEvery + ([track isEqualToString:sg_expected] ? kCrossfadeMost : 0);
        BOOL jumped = sg_lastHanded >= 0 && sg_lastDuration > 0 && sg_lastDuration - sg_lastHanded > slack;
        if (jumped && CFAbsoluteTimeGetCurrent() - atomic_load(&sg_flushedAt) > 1) flush(@"another track was played");
        sg_before = jumped || sg_lastDuration <= 0 ? nil : sg_track;
        sg_beforeDuration = sg_lastDuration;
    }
    sg_state = state;
    if (track) sg_track = track;
    if (!engineNow()) {
        sg_lastDuration = durationOf(state);
        return;
    }
    sg_expected = nextTrack(state);
    readClock();
    checkLanding(another);
    updateCap();
}

#pragma mark - EeveeKaraoke.h

void EeveeKaraokeSetLog(void (^log)(NSString *message)) {
    EeveeLogSinkSet(EeveeLogKaraoke, log);
}

BOOL EeveeKaraokeAvailable(void) {
    return SpeedPitchClockHooked() && SpeedPitchEngineTapped();
}

// the engine takes 11 MB, so it is made when it is first asked for.
static KaraokeEngine *engineMade(void) {
    KaraokeEngine *engine = engineNow();
    if (engine) return engine;
    engine = KaraokeEngineCreate();
    if (!engine) KLog(@"no memory for the engine");
    atomic_store(&sg_engine, engine);
    return engine;
}

void EeveeKaraokeSetOn(BOOL on) {
    KaraokeEngine *engine = on ? engineMade() : engineNow();
    if (!engine || on == sg_on) return;
    sg_on = on;
    KaraokeEngineSetOn(engine, on);
    KLog(@"%@", on ? @"on" : @"off");
    updateCap();
    watch();
}

void EeveeKaraokeSetHeld(BOOL held) {
    KaraokeEngine *engine = engineMade();
    if (engine) KaraokeEngineSetHeld(engine, held);
}

void EeveeKaraokeSetSeparator(id<EeveeKaraokeSeparator> separator) {
    KaraokeEngine *engine = separator ? engineMade() : engineNow();
    if (engine) KaraokeEngineSetSeparator(engine, separator);
}

void EeveeKaraokeSetLevel(float level) {
    KaraokeEngine *engine = engineMade();
    if (engine) KaraokeEngineSetLevel(engine, level);
}

void EeveeKaraokeHoldBudget(BOOL held) {
    KaraokeEngine *engine = engineNow();
    if (engine) KaraokeEngineHoldBudget(engine, held);
}

EeveeKaraokeFacts EeveeKaraokeReadFacts(void) {
    KaraokeEngine *engine = engineNow();
    KaraokeEngineStats stats = KaraokeEngineReadStats(engine);
    return (EeveeKaraokeFacts){
        .mixing = stats.mixing,
        .gaveUp = engine && KaraokeEngineGaveUp(engine),
        .formatRefused = atomic_load(&sg_refused),
        .silentHere = silentHere(),
        .lead = stats.lead,
        .averageMS = stats.averageMS,
        .modelSeconds = stats.modelSeconds,
        .windows = stats.windows,
        .failures = stats.failures,
    };
}

NSString *EeveeKaraokeError(void) {
    return KaraokeEngineError(engineNow());
}

NSString *EeveeKaraokeHeardTrack(double *position) {
    if (!sg_state) return nil;
    double heard = SpeedPitchClockHeardPosition(sg_state);
    BOOL before = heard < 0 && sg_before && sg_beforeDuration + heard > 0;
    if (position) *position = before ? sg_beforeDuration + heard : fmax(0, heard);
    return before ? sg_before : sg_track;
}

unsigned long long EeveeKaraokeMemoryLeft(void) {
#if TARGET_OS_IPHONE && !TARGET_OS_MACCATALYST
    return os_proc_available_memory();
#else
    return 0;
#endif
}
