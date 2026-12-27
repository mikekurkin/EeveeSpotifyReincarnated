// karaoke between Spotify's mixer and the speed & pitch engine: what SpeedPitchEngine.m and SpeedPitchClock.x call.
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>

// Spotify's mixer's next frames. with `sounding` it stops at the first part the mixer marks silent, leaves the rest
// silent unrendered and sets the frames before it; without, every part is rendered.
typedef OSStatus (*KaraokeSourcePull)(void *context, UInt32 frames, AudioBufferList *data, UInt32 *sounding);

// the render thread: fills `data` with what is heard of the music on `output`, whose side of the mixer runs at `rate`.
OSStatus KaraokeStageRender(const void *output, double rate, UInt32 frames, AudioBufferList *data, KaraokeSourcePull pull, void *context);

// the clock, any thread. whether karaoke has been on, so that Spotify's clock may need the corrections below.
BOOL KaraokeInUse(void);
// seconds held ahead of what plays now.
double KaraokeHeldLead(void);
// the seconds to take off the position of a state of Spotify's player: `asOf` at `stamp`, running at `speed` since.
double KaraokeLeadFor(CFAbsoluteTime stamp, double asOf, double speed, BOOL paused);
// Spotify was asked to seek to `target` seconds or to skip (0), below 0 when not known: what is held ahead is dropped,
// and nothing is read ahead until Spotify is there.
void KaraokeCommanded(double target);
void KaraokeStopped(void);
// a report of Spotify's player (SPTPlayerState). main thread.
void KaraokeNoteState(id state);

// SpeedPitchClock.x's: where Spotify's player says `state` is now, and where it was when it reported, both without any
// of our corrections, and where it is heard, below 0 while the song before is.
double SpeedPitchClockRawPosition(id state, double *asOf);
double SpeedPitchClockHeardPosition(id state);
