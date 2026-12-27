// karaoke's engine: the vocals of what Spotify plays are separated ahead of it and turned down as it plays.
//
// a separator takes two seconds at a time and is far too slow for the render thread, so the engine stands between
// Spotify's mixer and its output and pulls the mixer ahead of what plays: up to twice what a render asks for, until
// the sound it holds (the lead) is a window plus the separator's time, and never past sound Spotify has not decoded
// yet. a worker thread takes the held sound a window at a time, every 1.75 s, and writes its vocals into a second ring
// beside it, the quarter second two windows share crossfaded. a render plays the held sound from the oldest frame on,
// with the level applied where the vocals are in, and as it came where they are not (yet). not separating, it plays
// the lead it holds on as it is, and lets it go only with a flush or a cap, so nothing of the song is skipped.
//
// what plays is the lead behind what Spotify's decoder has handed over, which is what Spotify's clock counts when the
// player reports: KaraokeEngineLeadAt is what to take off.
//
// from Vitrine's SGSingEngine (README.md), without its 3D stage, its instruments apart and its cache of songs.
//
// threading: KaraokeEngineRender on one render thread at a time, allocation and lock free; the worker is the engine's
// own; everything else from any thread.
#import <Foundation/Foundation.h>
#import "EeveeKaraoke.h"

typedef struct KaraokeEngine KaraokeEngine;

// fills `frames` frames of each channel with the next of Spotify's sound. with `sounding` set it stops at the first part
// Spotify's mixer marks silent (not decoded yet), leaves the rest silent and sets the frames before it.
typedef OSStatus (*KaraokePull)(void *context, UInt32 frames, float *left, float *right, UInt32 *sounding);

KaraokeEngine *KaraokeEngineCreate(void);
// stops the worker and frees the engine; nothing may be rendering through it.
void KaraokeEngineDestroy(KaraokeEngine *engine);

// nil for none: what plays is then as it came.
void KaraokeEngineSetSeparator(KaraokeEngine *engine, id<EeveeKaraokeSeparator> separator);
void KaraokeEngineSetOn(KaraokeEngine *engine, bool on);
// holds the worker: what plays is as it came, the lead kept, so letting go brings the vocals back within a second.
void KaraokeEngineSetHeld(KaraokeEngine *engine, bool held);
// 0 the vocals gone, 1 as the song has them, 2 the vocals alone.
void KaraokeEngineSetLevel(KaraokeEngine *engine, float level);
// the most the lead may hold, in seconds (INFINITY for no limit). one held past it drains down to it at half speed,
// every frame played.
void KaraokeEngineSetLeadCap(KaraokeEngine *engine, double seconds);
// drops the sound held ahead at the next render; the lead reads as dropped from now.
void KaraokeEngineFlush(KaraokeEngine *engine);
// a faster copy of the model is loading: falling behind meanwhile is not yet a reason to give up.
void KaraokeEngineHoldBudget(KaraokeEngine *engine, bool held);
// short of vocals for 8 s: it plays the song as it is until switched off and on again.
bool KaraokeEngineGaveUp(KaraokeEngine *engine);

// 44100 or 48000. at 48 kHz each window is converted for the separator and its vocals back.
bool KaraokeEngineTakesRate(double rate);
// `rate` is KaraokeEngineTakesRate's; a new one starts over.
OSStatus KaraokeEngineRender(KaraokeEngine *engine, double rate, UInt32 frames, float *left, float *right, KaraokePull pull, void *context);

// seconds of Spotify's sound held ahead of what plays.
double KaraokeEngineLead(KaraokeEngine *engine);
// the seconds to take off a position Spotify's player counted at `when` and has run on by the time since: the lead held
// then, less what was dropped since.
double KaraokeEngineLeadAt(KaraokeEngine *engine, CFAbsoluteTime when);

typedef struct {
    double lead, targetLead;     // seconds
    double ready;                // seconds separated ahead of what plays, negative when behind
    double averageMS;            // a window's separation, a running average
    double modelSeconds;         // all of them since the engine was made, the failed ones too
    unsigned long long windows, failures, dryFrames, aheadStops;
    unsigned long long written, played;   // frames pulled from Spotify's mixer and played, since the engine was made
    double dropped;              // seconds of held sound never played (flushes)
    bool mixing;                 // the level is applied now
} KaraokeEngineStats;
KaraokeEngineStats KaraokeEngineReadStats(KaraokeEngine *engine);
// the last error, nil when the last window went through.
NSString *KaraokeEngineError(KaraokeEngine *engine);
