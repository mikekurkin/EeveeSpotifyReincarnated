#import <Accelerate/Accelerate.h>
#import <AVFoundation/AVFoundation.h>
#import <os/lock.h>
#import <pthread.h>
#import <stdatomic.h>
#import "KaraokeEngine.h"

// frames below are counted at 44.1 kHz; at 48 kHz each lasts 8% less, which none of them needs to be exact for. the
// worker's window, hop and context are the same seconds at either rate, and whole frames at both.
enum {
    kRate48 = 48000,
    kMostWindow = kKaraokeWindowFrames / 147 * 160,
    kMostContext = kKaraokeMostContext / 147 * 160,
    kRing = kKaraokeRate * 16,       // the longest lead, a window and the context before it, with room to spare
    kReserve = kKaraokeRate * 12 / 100,
    kBudget = kKaraokeRate * 8,
};
_Static_assert(kKaraokeWindowFrames % 147 == 0 && kKaraokeHopFrames % 147 == 0 && kKaraokeMostContext % 147 == 0, "whole frames at 48 kHz");
// the lead asked for over a window: this many times the separator's average time, and this much more. just before each
// window lands, the vocals ahead of what plays are down to half the separator's time and the spare.
static const double kLeadPerModelTime = 1.5, kLeadSpare = 0.75, kShortestLead = 2.5, kLongestLead = 6;
_Static_assert(kRing > 6 * kRate48 + kMostWindow + kMostContext, "the ring holds it all");
static const double kWindowSeconds = (double)kKaraokeWindowFrames / kKaraokeRate;
// the vocals come in and go out over this long, so neither clicks.
static const float kFadeSeconds = 0.1f;
// below this a window is silence, and needs no model.
static const float kSilence = 1e-5f;
// changes in what Spotify's clock runs ahead of what plays, and the moments last asked about.
enum { kHistory = 1024, kAsked = 8 };

struct KaraokeEngine {
    float *song[2], *vocals[2];     // rings, a frame at position p at p % kRing

    // positions in frames of Spotify's sound since the engine was made: pulled, played, and up to where the vocals are in.
    _Atomic uint64_t written, played, ready;
    _Atomic uint64_t base;          // where the worker starts over, at the latest flush
    atomic_uint generation;         // counts the flushes
    atomic_uint rate;
    atomic_bool flushAsked, on, held, hasSeparator, mixing, gaveUp, freshBudget, budgetHeld;
    _Atomic uint64_t dropped, aheadStops;
    atomic_uint levelBits;
    atomic_uint targetMS, capMS;    // the lead's target and cap, UINT_MAX for no cap
    // what Spotify's clock had counted past what plays (written less played, plus dropped: a flush leaves it as it was)
    // at each render that changed it, with when.
    struct { _Atomic double at; _Atomic uint64_t ahead; } history[kHistory];
    _Atomic uint64_t historyCount;
    struct { double when; uint64_t ahead; } asked[kAsked];
    unsigned askedNext;

    // the render thread's own.
    bool running;                   // the rings are in use: on, or the lead is not given back yet
    float amount, vocalsGain, otherGain;
    bool established, wasWorking;   // the vocals have been in since the rings started over or work resumed
    uint64_t recovering, steady;    // frames short of vocals since they were in, and frames in with them since
    uint64_t ahead;                 // the last entry made in `history`

    // the worker's.
    pthread_t worker;
    atomic_bool alive, sleeping;    // asleep on `wake` until `written` is at `due`
    dispatch_semaphore_t wake;
    _Atomic uint64_t due;
    os_unfair_lock lock;            // the separator, the error and `asked`
    void *separator;                // retained
    NSString *error;
    AVAudioConverter *toModel, *fromModel;
    // the window with the context before it, at the song's rate and at the model's, and its vocals at both.
    AVAudioPCMBuffer *window48, *window, *stem, *stem48;

    _Atomic uint64_t windows, failures, dryFrames, averageMicroseconds, modelMicroseconds;
};

static float loadFloat(atomic_uint *slot) {
    uint32_t bits = atomic_load_explicit(slot, memory_order_relaxed);
    float value;
    memcpy(&value, &bits, sizeof value);
    return value;
}

static void storeFloat(atomic_uint *slot, float value) {
    uint32_t bits;
    memcpy(&bits, &value, sizeof bits);
    atomic_store(slot, bits);
}

#pragma mark - the render thread

static void wakeWorker(KaraokeEngine *engine) {
    if (atomic_exchange(&engine->sleeping, false)) dispatch_semaphore_signal(engine->wake);
}

// starts the rings over where the mixer is now.
static void startOver(KaraokeEngine *engine, unsigned rate) {
    uint64_t written = atomic_load_explicit(&engine->written, memory_order_relaxed);
    atomic_fetch_add(&engine->dropped, written - atomic_load_explicit(&engine->played, memory_order_relaxed));
    atomic_store(&engine->rate, rate);
    atomic_store(&engine->played, written);
    atomic_store(&engine->base, written);
    atomic_fetch_add(&engine->generation, 1);
    // what the worker sleeps for was the old sound.
    wakeWorker(engine);
    engine->amount = 0;
    engine->established = false;
    atomic_store(&engine->mixing, false);
}

// `count` frames from the mixer into the rings at `at`, in up to two runs where the ring wraps. with `kept` it stops at
// the first part the mixer marks silent and sets the frames before it.
static OSStatus pullInto(KaraokeEngine *engine, uint64_t at, uint64_t count, KaraokePull pull, void *context, uint64_t *kept) {
    if (kept) *kept = 0;
    while (count) {
        uint64_t index = at % kRing, run = MIN(count, kRing - index);
        UInt32 sounding = (UInt32)run;
        OSStatus status = pull(context, (UInt32)run, engine->song[0] + index, engine->song[1] + index, kept ? &sounding : NULL);
        if (status != noErr) return status;
        if (kept) *kept += sounding;
        if (sounding < run) return noErr;
        at += run;
        count -= run;
    }
    return noErr;
}

// the frames of vocals ahead a start needs: what plays until the next window lands, and twice the reserve, never more
// than a hop. the window lands once its sound is in, at the pace the mixer has given it since the rings started over,
// and the separator has run.
static int64_t startsAt(KaraokeEngine *engine, double rate, uint64_t written, uint64_t played, uint64_t ready, UInt32 frames) {
    uint64_t base = atomic_load_explicit(&engine->base, memory_order_relaxed);
    if (!atomic_load_explicit(&engine->windows, memory_order_relaxed) || written <= base) return kKaraokeHopFrames;
    double pace = (double)(written - base) / (double)MAX(played - base, 1);
    double missing = fmax(0, (double)ready + kWindowSeconds * rate - (double)written) / fmax(pace, 1);
    double model = atomic_load_explicit(&engine->averageMicroseconds, memory_order_relaxed) / 1e6 * rate;
    return MIN((int64_t)kKaraokeHopFrames, (int64_t)(missing + model) + kReserve * 2 + frames);
}

OSStatus KaraokeEngineRender(KaraokeEngine *engine, double rate, UInt32 frames, float *left, float *right, KaraokePull pull, void *context) {
    // larger than any slice an output asks for: passed as it is.
    if (frames > kKaraokeRate / 4 || !frames) return pull(context, frames, left, right, NULL);
    bool on = atomic_load_explicit(&engine->on, memory_order_relaxed);
    if (!engine->running) {
        if (!on) return pull(context, frames, left, right, NULL);
        engine->running = true;
        atomic_store_explicit(&engine->flushAsked, false, memory_order_relaxed);
        startOver(engine, (unsigned)rate);
    } else if ((unsigned)rate != atomic_load_explicit(&engine->rate, memory_order_relaxed)) {
        startOver(engine, (unsigned)rate);
    }
    if (atomic_exchange_explicit(&engine->flushAsked, false, memory_order_acquire)) startOver(engine, (unsigned)rate);
    if (atomic_exchange_explicit(&engine->freshBudget, false, memory_order_relaxed)) engine->recovering = engine->steady = 0;

    uint64_t written = atomic_load_explicit(&engine->written, memory_order_relaxed);
    uint64_t played = atomic_load_explicit(&engine->played, memory_order_relaxed);
    int64_t held = (int64_t)(written - played);
    bool hasSeparator = atomic_load_explicit(&engine->hasSeparator, memory_order_relaxed);
    bool working = on && hasSeparator && !atomic_load_explicit(&engine->held, memory_order_relaxed)
                   && !atomic_load_explicit(&engine->gaveUp, memory_order_relaxed);
    // separating: up to twice what plays while the lead fills. not separating, what plays: the lead held plays on as it
    // is and none is built. either way never more than the cap, which it drains down to at half speed.
    unsigned capMS = atomic_load_explicit(&engine->capMS, memory_order_relaxed);
    int64_t cap = capMS == UINT_MAX ? INT64_MAX : (int64_t)(capMS / 1000.0 * rate);
    int64_t target = (int64_t)(atomic_load_explicit(&engine->targetMS, memory_order_relaxed) / 1000.0 * rate);
    bool capped = cap < target;
    int64_t want = MIN(working ? target : held, cap) - held;
    int64_t count = (int64_t)frames + MAX(-(int64_t)frames / 2, MIN(want, (int64_t)frames));
    count = MAX(count, (int64_t)frames - held);
    count = MIN(count, (int64_t)(kRing - kMostWindow - kMostContext) - held);
    if (count > 0) {
        // what this render plays and the lead does not hold is pulled whatever it is. the rest reads ahead, and stops at
        // sound Spotify has not decoded yet until the next render.
        uint64_t need = (uint64_t)MIN(count, MAX(0, (int64_t)frames - held)), ahead = 0;
        OSStatus status = pullInto(engine, written, need, pull, context, NULL);
        if (status == noErr && (uint64_t)count > need) {
            // an error for the lead alone does not cost the sound that plays now.
            pullInto(engine, written + need, (uint64_t)count - need, pull, context, &ahead);
            if (ahead < (uint64_t)count - need) atomic_fetch_add_explicit(&engine->aheadStops, 1, memory_order_relaxed);
        }
        if (status != noErr) {
            memset(left, 0, frames * sizeof(float));
            memset(right, 0, frames * sizeof(float));
            return status;
        }
        written += need + ahead;
        atomic_store(&engine->written, written);
    }

    uint64_t ready = atomic_load_explicit(&engine->ready, memory_order_acquire);
    int64_t ahead = (int64_t)ready - (int64_t)played;
    // work that resumes has no vocals ahead yet: that is a start, not falling behind.
    if (working && !engine->wasWorking) {
        engine->established = false;
        engine->recovering = engine->steady = 0;
    }
    engine->wasWorking = working;
    // hysteresis, so a separator about as fast as the song fades the vocals out once rather than at every window: back
    // to the song as it is under the reserve, and in again only with a full hop ahead (sooner at a start).
    bool mixing = atomic_load_explicit(&engine->mixing, memory_order_relaxed);
    if (mixing && (!working || ahead < (int64_t)(kReserve + frames))) {
        mixing = false;
        engine->steady = 0;
    } else if (!mixing && working && ahead >= (engine->established ? (int64_t)kKaraokeHopFrames : startsAt(engine, rate, written, played, ready, frames))) {
        mixing = engine->established = true;
    }
    if (mixing) {
        engine->steady += frames;
        if (engine->steady >= kBudget) engine->recovering = 0;
    } else if (capped || !hasSeparator || atomic_load_explicit(&engine->budgetHeld, memory_order_relaxed)) {
        // short of vocals for the cap or for want of a model, not for a slow one.
        engine->recovering = 0;
    } else if (working && engine->established) {
        engine->recovering += frames;
        if (engine->recovering >= kBudget) atomic_store_explicit(&engine->gaveUp, true, memory_order_relaxed);
    }
    atomic_store_explicit(&engine->mixing, mixing, memory_order_relaxed);

    float level = fmaxf(0, fminf(loadFloat(&engine->levelBits), 2));
    float vocalsTo = fminf(level, 1), otherTo = level <= 1 ? 1 : 2 - level;
    float vocalsStep = (vocalsTo - engine->vocalsGain) / frames, otherStep = (otherTo - engine->otherGain) / frames;
    float fade = 1.0f / (kFadeSeconds * (float)rate), amountTo = on && mixing ? 1 : 0;
    uint64_t dry = 0, index = played % kRing;
    for (UInt32 i = 0; i < frames; i++, index = index + 1 == kRing ? 0 : index + 1) {
        float x = engine->song[0][index], y = engine->song[1][index];
        engine->vocalsGain += vocalsStep;
        engine->otherGain += otherStep;
        // past `ready` the vocals' ring is the worker's.
        if (played + i >= ready) {
            engine->amount = 0;
            dry += working;
            left[i] = x;
            right[i] = y;
            continue;
        }
        engine->amount += fmaxf(-fade, fminf(amountTo - engine->amount, fade));
        float a = engine->amount, v = engine->vocals[0][index], w = engine->vocals[1][index];
        if (a <= 0) {
            left[i] = x;
            right[i] = y;
            continue;
        }
        float vocalsBy = a * (engine->vocalsGain - 1), otherBy = a * (engine->otherGain - 1);
        left[i] = fmaxf(-1, fminf(x + vocalsBy * v + otherBy * (x - v), 1));
        right[i] = fmaxf(-1, fminf(y + vocalsBy * w + otherBy * (y - w), 1));
    }
    engine->vocalsGain = vocalsTo;
    engine->otherGain = otherTo;
    played += frames;
    // sequentially consistent with the worker's store of `sleeping` and its look at `written` after: one of the two
    // threads sees the other's write, so a worker going to sleep as its sound comes in is never left asleep.
    atomic_store(&engine->played, played);
    if (atomic_load(&engine->sleeping) && written >= atomic_load(&engine->due)) wakeWorker(engine);
    if (dry) atomic_fetch_add_explicit(&engine->dryFrames, dry, memory_order_relaxed);
    uint64_t counted = written - played + atomic_load_explicit(&engine->dropped, memory_order_relaxed);
    if (counted != engine->ahead) {
        engine->ahead = counted;
        uint64_t n = atomic_load_explicit(&engine->historyCount, memory_order_relaxed);
        atomic_store_explicit(&engine->history[n % kHistory].at, CFAbsoluteTimeGetCurrent(), memory_order_relaxed);
        atomic_store_explicit(&engine->history[n % kHistory].ahead, counted, memory_order_relaxed);
        atomic_store_explicit(&engine->historyCount, n + 1, memory_order_release);
    }
    // the lead given back: a straight pull from the next render on.
    if (!on && played == written) engine->running = false;
    return noErr;
}

#pragma mark - the worker

static void setError(KaraokeEngine *engine, NSString *error) {
    os_unfair_lock_lock(&engine->lock);
    engine->error = error;
    os_unfair_lock_unlock(&engine->lock);
}

static id<EeveeKaraokeSeparator> currentSeparator(KaraokeEngine *engine) {
    os_unfair_lock_lock(&engine->lock);
    id<EeveeKaraokeSeparator> separator = (__bridge id<EeveeKaraokeSeparator>)engine->separator;
    os_unfair_lock_unlock(&engine->lock);
    return separator;
}

static void updateTarget(KaraokeEngine *engine, double modelSeconds) {
    double lead = kWindowSeconds + modelSeconds * kLeadPerModelTime + kLeadSpare;
    atomic_store(&engine->targetMS, (unsigned)(1000 * fmax(kShortestLead, fmin(lead, kLongestLead))));
}

// `from` through `converter` as a stream of its own, into all of `to`: what the converter has not given yet is silent.
static BOOL convertBuffer(AVAudioConverter *converter, AVAudioPCMBuffer *from, AVAudioPCMBuffer *to, AVAudioFrameCount frames, NSError **error) {
    [converter reset];
    to.frameLength = 0;
    __block BOOL given = NO;
    AVAudioConverterOutputStatus status = [converter convertToBuffer:to error:error withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount count, AVAudioConverterInputStatus *input) {
        *input = given ? AVAudioConverterInputStatus_EndOfStream : AVAudioConverterInputStatus_HaveData;
        AVAudioBuffer *buffer = given ? nil : from;
        given = YES;
        return buffer;
    }];
    if (status == AVAudioConverterOutputStatus_Error) return NO;
    for (int c = 0; c < 2; c++) {
        if (to.frameLength < frames) memset(to.floatChannelData[c] + to.frameLength, 0, (frames - to.frameLength) * sizeof(float));
    }
    return YES;
}

// `count` frames of the ring from `at` on.
static void readRing(const float *ring, uint64_t at, uint64_t count, float *into) {
    uint64_t index = at % kRing, run = MIN(count, kRing - index);
    memcpy(into, ring + index, run * sizeof(float));
    memcpy(into + run, ring, (count - run) * sizeof(float));
}

// the vocals of the window at `start`, `span` frames, into their ring, crossfaded with the last window's up to
// `previousEnd`. the ring past `ready` is the worker's: the render thread reads only below it.
static void writeRing(float *ring, const float *stem, uint64_t start, uint64_t span, uint64_t previousEnd) {
    uint64_t shared = MIN(span, previousEnd > start ? previousEnd - start : 0), index = start % kRing;
    for (uint64_t i = 0; i < shared; i++) {
        float a = (float)i / (float)shared;
        ring[index] = ring[index] * (1 - a) + stem[i] * a;
        if (++index == kRing) index = 0;
    }
    for (uint64_t i = shared; i < span;) {
        uint64_t run = MIN(span - i, kRing - index);
        memcpy(ring + index, stem + i, run * sizeof(float));
        i += run;
        index = 0;
    }
}

// asleep until a render brings the sound. a flush and the setters wake it too.
static void sleepUntil(KaraokeEngine *engine, unsigned generation, uint64_t due) {
    atomic_store(&engine->due, due);
    atomic_store(&engine->sleeping, true);
    if (atomic_load(&engine->generation) == generation && atomic_load(&engine->written) < due) dispatch_semaphore_wait(engine->wake, DISPATCH_TIME_FOREVER);
    atomic_store(&engine->sleeping, false);
}

static BOOL isSilent(float *const *channels, uint64_t frames) {
    for (int c = 0; c < 2; c++) {
        float most;
        vDSP_maxmgv(channels[c], 1, &most, frames);
        if (!(most < kSilence)) return NO;
    }
    return YES;
}

// the vocals of the window at `start` into the worker's `stem` buffer of the song's rate, which it returns; nil when it failed.
static AVAudioPCMBuffer *separate(KaraokeEngine *engine, id<EeveeKaraokeSeparator> separator, uint64_t start, uint64_t base, unsigned rate, BOOL *ranModel, NSError **error) {
    bool convert = rate != kKaraokeRate;
    int context = MAX(0, MIN(separator.contextFrames, (int)kKaraokeMostContext)) / 147 * 147;
    uint64_t span = convert ? kMostWindow : kKaraokeWindowFrames, before = convert ? (uint64_t)context / 147 * 160 : (uint64_t)context;
    AVAudioPCMBuffer *heard = convert ? engine->window48 : engine->window;
    // from before the last flush is another place of the song: silence there.
    uint64_t known = MIN(before, start - base);
    for (int c = 0; c < 2; c++) {
        memset(heard.floatChannelData[c], 0, (before - known) * sizeof(float));
        readRing(engine->song[c], start - known, known + span, heard.floatChannelData[c] + before - known);
    }
    heard.frameLength = (AVAudioFrameCount)(before + span);
    AVAudioPCMBuffer *stem = engine->stem, *result = convert ? engine->stem48 : stem;
    float *const window[2] = {heard.floatChannelData[0] + before, heard.floatChannelData[1] + before};
    if (isSilent(window, span)) {
        for (int c = 0; c < 2; c++) memset(result.floatChannelData[c], 0, span * sizeof(float));
        return result;
    }
    *ranModel = YES;
    if (convert && !convertBuffer(engine->toModel, heard, engine->window, (AVAudioFrameCount)(context + kKaraokeWindowFrames), error)) return nil;
    float *const *sound = engine->window.floatChannelData;
    if (![separator separateLeft:sound[0] + context right:sound[1] + context vocalsLeft:stem.floatChannelData[0] vocalsRight:stem.floatChannelData[1] error:error]) return nil;
    for (int c = 0; c < 2; c++) {
        // a value the model got wrong is silence, not a click or a channel gone quiet.
        float *samples = stem.floatChannelData[c], power;
        vDSP_svesq(samples, 1, &power, kKaraokeWindowFrames);
        for (int i = 0; !isfinite(power) && i < kKaraokeWindowFrames; i++) if (!isfinite(samples[i])) samples[i] = 0;
    }
    if (convert && !convertBuffer(engine->fromModel, stem, result, kMostWindow, error)) return nil;
    return result;
}

static void *work(void *argument) {
    KaraokeEngine *engine = argument;
    pthread_setname_np("EeveeSpotify.karaoke");
    unsigned generation = UINT_MAX, rate = kKaraokeRate;
    uint64_t base = 0, start = 0, previousEnd = 0, span = kKaraokeWindowFrames, hop = kKaraokeHopFrames;
    while (atomic_load(&engine->alive)) {
        unsigned now = atomic_load(&engine->generation);
        if (now != generation) {
            generation = now;
            rate = atomic_load(&engine->rate);
            span = (uint64_t)kKaraokeWindowFrames * rate / kKaraokeRate;
            hop = (uint64_t)kKaraokeHopFrames * rate / kKaraokeRate;
            base = start = previousEnd = atomic_load(&engine->base);
            atomic_store_explicit(&engine->ready, start, memory_order_release);
        }
        id<EeveeKaraokeSeparator> separator = currentSeparator(engine);
        if (!separator || !atomic_load(&engine->on) || atomic_load(&engine->held)) {
            separator = nil;
            dispatch_semaphore_wait(engine->wake, DISPATCH_TIME_FOREVER);
            continue;
        }
        // `written` before `played`: the other way round a render in between could put what is played past it.
        uint64_t written = atomic_load(&engine->written), played = atomic_load(&engine->played);
        // fallen behind what plays, past the part this window would still be in time for: it starts where the sound is,
        // with nothing to crossfade with. at a start the first window is behind by the time its two seconds are in, and in time.
        uint64_t model = atomic_load(&engine->averageMicroseconds) * rate / 1000000;
        if (start < played && start + hop <= played + model) start = previousEnd = played;
        if (written < start + span) {
            separator = nil;
            sleepUntil(engine, generation, start + span);
            continue;
        }
        CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
        BOOL ranModel = NO;
        AVAudioPCMBuffer *stem;
        NSString *failure = nil;
        @autoreleasepool {
            NSError *error;
            stem = separate(engine, separator, start, base, rate, &ranModel, &error);
            if (!stem) failure = error.localizedDescription ?: @"The model failed";
        }
        double took = CFAbsoluteTimeGetCurrent() - began;
        if (ranModel || !stem) atomic_fetch_add(&engine->modelMicroseconds, (uint64_t)(fmax(0, took) * 1e6));
        setError(engine, failure);
        if (!stem) {
            atomic_fetch_add(&engine->failures, 1);
            // tried again once a second more is in: not while Spotify is paused, when nothing would end the tries.
            separator = nil;
            sleepUntil(engine, generation, atomic_load(&engine->written) + rate);
            continue;
        }
        if (ranModel) {
            uint64_t average = atomic_load(&engine->averageMicroseconds);
            average = atomic_load(&engine->windows) ? (uint64_t)(average * 0.8 + took * 1e6 * 0.2) : (uint64_t)(took * 1e6);
            // the time before the count: the render reads the time once a window is counted.
            atomic_store(&engine->averageMicroseconds, average);
            atomic_fetch_add(&engine->windows, 1);
            updateTarget(engine, average / 1e6);
        }
        if (atomic_load(&engine->generation) != generation) continue;   // flushed meanwhile: the window is gone
        for (int c = 0; c < 2; c++) writeRing(engine->vocals[c], stem.floatChannelData[c], start, span, previousEnd);
        previousEnd = start + span;
        start += hop;
        if (atomic_load(&engine->generation) == generation) atomic_store_explicit(&engine->ready, start, memory_order_release);
    }
    return NULL;
}

#pragma mark - any thread

static AVAudioPCMBuffer *bufferOf(AVAudioFormat *format, AVAudioFrameCount frames) {
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
    buffer.frameLength = frames;
    return buffer.floatChannelData ? buffer : nil;
}

static AVAudioConverter *converterFor(AVAudioFormat *from, AVAudioFormat *to) {
    AVAudioConverter *converter = [[AVAudioConverter alloc] initFromFormat:from toFormat:to];
    converter.sampleRateConverterQuality = AVAudioQualityMax;
    converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal;
    // Normal lines the output up with the input.
    converter.primeMethod = AVAudioConverterPrimeMethod_Normal;
    return converter;
}

KaraokeEngine *KaraokeEngineCreate(void) {
    KaraokeEngine *engine = calloc(1, sizeof *engine);
    if (!engine) return NULL;
    engine->lock = OS_UNFAIR_LOCK_INIT;
    engine->wake = dispatch_semaphore_create(0);
    bool made = true;
    for (int c = 0; c < 2; c++) {
        made &= (engine->song[c] = calloc(kRing, sizeof(float))) != NULL;
        made &= (engine->vocals[c] = calloc(kRing, sizeof(float))) != NULL;
    }
    AVAudioFormat *song = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:kRate48 channels:2 interleaved:NO];
    AVAudioFormat *model = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:kKaraokeRate channels:2 interleaved:NO];
    engine->toModel = converterFor(song, model);
    engine->fromModel = converterFor(model, song);
    engine->window48 = bufferOf(song, kMostContext + kMostWindow);
    engine->window = bufferOf(model, kKaraokeMostContext + kKaraokeWindowFrames);
    engine->stem = bufferOf(model, kKaraokeWindowFrames);
    engine->stem48 = bufferOf(song, kMostWindow);
    engine->vocalsGain = engine->otherGain = 1;
    storeFloat(&engine->levelBits, 1);
    atomic_store(&engine->rate, kKaraokeRate);
    atomic_store(&engine->capMS, UINT_MAX);
    updateTarget(engine, 1);
    atomic_store(&engine->alive, true);
    if (!made || !engine->toModel || !engine->fromModel || !engine->window48 || !engine->window || !engine->stem || !engine->stem48
        || pthread_create(&engine->worker, NULL, work, engine) != 0) {
        atomic_store(&engine->alive, false);
        engine->worker = NULL;
        KaraokeEngineDestroy(engine);
        return NULL;
    }
    return engine;
}

void KaraokeEngineDestroy(KaraokeEngine *engine) {
    if (!engine) return;
    atomic_store(&engine->alive, false);
    if (engine->worker) {
        dispatch_semaphore_signal(engine->wake);
        pthread_join(engine->worker, NULL);
    }
    engine->wake = nil;
    if (engine->separator) CFRelease(engine->separator);
    engine->error = nil;
    engine->toModel = engine->fromModel = nil;
    engine->window48 = engine->window = engine->stem = engine->stem48 = nil;
    for (int c = 0; c < 2; c++) free(engine->song[c]), free(engine->vocals[c]);
    free(engine);
}

void KaraokeEngineSetSeparator(KaraokeEngine *engine, id<EeveeKaraokeSeparator> separator) {
    void *retained = separator ? (void *)CFBridgingRetain(separator) : NULL;
    os_unfair_lock_lock(&engine->lock);
    void *old = engine->separator;
    engine->separator = retained;
    os_unfair_lock_unlock(&engine->lock);
    if (old != retained) {
        // another one's time is not known yet: the next window's is taken as it is.
        atomic_store(&engine->windows, 0);
        atomic_store(&engine->freshBudget, true);
        atomic_store(&engine->gaveUp, false);
    }
    atomic_store(&engine->hasSeparator, retained != NULL);
    if (old != retained) dispatch_semaphore_signal(engine->wake);
    // released outside the lock; the worker holds its own reference while it runs one.
    if (old) CFRelease(old);
}

void KaraokeEngineSetOn(KaraokeEngine *engine, bool on) {
    bool was = atomic_exchange(&engine->on, on);
    if (on && !was) {
        atomic_store(&engine->freshBudget, true);
        atomic_store(&engine->gaveUp, false);
    }
    if (was != on) dispatch_semaphore_signal(engine->wake);
}

void KaraokeEngineSetHeld(KaraokeEngine *engine, bool held) {
    if (atomic_exchange(&engine->held, held) != held) dispatch_semaphore_signal(engine->wake);
}

void KaraokeEngineSetLevel(KaraokeEngine *engine, float level) {
    storeFloat(&engine->levelBits, level);
}

void KaraokeEngineSetLeadCap(KaraokeEngine *engine, double seconds) {
    atomic_store(&engine->capMS, seconds < 60 ? (unsigned)(1000 * fmax(0, seconds)) : UINT_MAX);
}

void KaraokeEngineFlush(KaraokeEngine *engine) {
    atomic_store(&engine->flushAsked, true);
}

void KaraokeEngineHoldBudget(KaraokeEngine *engine, bool held) {
    atomic_store(&engine->budgetHeld, held);
}

bool KaraokeEngineGaveUp(KaraokeEngine *engine) {
    return atomic_load(&engine->gaveUp);
}

bool KaraokeEngineTakesRate(double rate) {
    return rate == kKaraokeRate || rate == kRate48;
}

// the frames held; 0 once a flush is asked for.
static uint64_t heldFrames(KaraokeEngine *engine) {
    uint64_t played = atomic_load_explicit(&engine->played, memory_order_acquire);
    uint64_t written = atomic_load_explicit(&engine->written, memory_order_acquire);
    return written > played ? written - played : 0;
}

double KaraokeEngineLead(KaraokeEngine *engine) {
    if (!engine || atomic_load_explicit(&engine->flushAsked, memory_order_acquire)) return 0;
    return (double)heldFrames(engine) / atomic_load(&engine->rate);
}

double KaraokeEngineLeadAt(KaraokeEngine *engine, CFAbsoluteTime when) {
    if (!engine) return 0;
    os_unfair_lock_lock(&engine->lock);
    uint64_t ahead = 0;
    bool known = false;
    for (unsigned i = 0; i < kAsked && !known; i++) {
        if (engine->asked[i].when == when) ahead = engine->asked[i].ahead, known = true;
    }
    if (!known) {
        // the last entry made by `when`, none before the first; kept for the next time the same report is read.
        uint64_t n = atomic_load_explicit(&engine->historyCount, memory_order_acquire);
        for (uint64_t k = n; k > 0 && n - k < kHistory; k--) {
            __typeof__(engine->history[0]) *entry = &engine->history[(k - 1) % kHistory];
            ahead = atomic_load_explicit(&entry->ahead, memory_order_relaxed);
            if (atomic_load_explicit(&entry->at, memory_order_relaxed) <= when) break;
            if (k == 1) ahead = 0;
        }
        engine->asked[engine->askedNext++ % kAsked] = (__typeof__(engine->asked[0])){when, ahead};
    }
    os_unfair_lock_unlock(&engine->lock);
    // less what was dropped since, which what plays skipped, with a flush asked for and not done yet.
    double dropped = atomic_load_explicit(&engine->dropped, memory_order_relaxed);
    if (atomic_load_explicit(&engine->flushAsked, memory_order_acquire)) dropped += heldFrames(engine);
    return ((double)ahead - dropped) / atomic_load(&engine->rate);
}

KaraokeEngineStats KaraokeEngineReadStats(KaraokeEngine *engine) {
    if (!engine) return (KaraokeEngineStats){0};
    uint64_t played = atomic_load(&engine->played), ready = atomic_load(&engine->ready);
    double rate = atomic_load(&engine->rate);
    return (KaraokeEngineStats){
        .lead = KaraokeEngineLead(engine),
        .targetLead = atomic_load(&engine->targetMS) / 1000.0,
        .ready = ((double)ready - (double)played) / rate,
        .averageMS = atomic_load(&engine->averageMicroseconds) / 1000.0,
        .modelSeconds = atomic_load(&engine->modelMicroseconds) / 1e6,
        .windows = atomic_load(&engine->windows),
        .failures = atomic_load(&engine->failures),
        .dryFrames = atomic_load(&engine->dryFrames),
        .aheadStops = atomic_load(&engine->aheadStops),
        .written = atomic_load(&engine->written),
        .played = played,
        .dropped = atomic_load(&engine->dropped) / rate,
        .mixing = atomic_load(&engine->mixing),
    };
}

NSString *KaraokeEngineError(KaraokeEngine *engine) {
    if (!engine) return nil;
    os_unfair_lock_lock(&engine->lock);
    NSString *error = engine->error;
    os_unfair_lock_unlock(&engine->lock);
    return error;
}
