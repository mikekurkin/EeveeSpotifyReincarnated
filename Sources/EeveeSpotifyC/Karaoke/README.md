# Karaoke

Takes the vocals out of what Spotify plays, as it plays, or leaves them alone. Works on Spotify's own audio, so on
every song, local files included.

Based on the karaoke feature of [Vitrine](https://github.com/My-Name-Is-Jeff/vitrine) (GPL-3.0, as is this project) as
of commit `452cc1d`: the engine, the STFT around the models, the lead's part in Spotify's clock, and the models'
Core ML versions. Thanks to its authors. Vitrine's 3D stage, separate instruments, duets and cache of songs were not
brought over. It is maintained here on its own from that point.

## Files

| File | What it does |
|---|---|
| `../include/EeveeKaraoke.h` | The API the Swift side calls, and the protocol every separator follows |
| `KaraokeEngine.h/.m` | Reads Spotify's sound ahead, has it separated on a worker thread, and plays it with the vocals turned down |
| `KaraokeHeatMeter.m` | The processor's energy and iOS's finer heat level, for the heat log |
| `KaraokeStage.h/.m` | The engine on Spotify's sound: seeks, skips, track changes, the end of the queue, and the clock's correction |
| `KaraokeVoiceModel.m` | The downloaded voice models (RoFormer, Light, SCNet) through Core ML |
| `KaraokeHTDemucs.m` | HTDemucs through Core ML, on the processor only |
| `KaraokeAppleUnit.m` | Apple's own voice isolation, with nothing to download |

`../SpeedPitch/SpeedPitchEngine.m` hands the music to `KaraokeStageRender`, before speed and pitch, and
`../SpeedPitch/SpeedPitchClock.x` has every Spotify name this needs. The Swift side is in
`Sources/EeveeSpotify/Karaoke/`.

## How it works

A model takes two seconds of a song at a time and needs up to a second for it, so it cannot run as the sound plays.
The engine pulls Spotify's mixer up to twice as fast as it plays until it holds about three and a half seconds (the
lead), and separates that ahead of the speaker. Until the vocals of a part are in, it plays as Spotify made it.

Spotify's clock counts what its decoder handed over, which is the lead ahead of what is heard. `position` and
`positionAsOfTimestamp` are corrected for it, so the progress bar, the lyrics and the lock screen follow what is heard.

- A seek or a skip drops the lead, and nothing is read ahead until Spotify is there.
- The next song of the queue is read ahead like any other sound, so its first seconds have no vocals either.
- On the queue's last song the lead plays out a second before the end, where Spotify may stop its output.
- Switched off, the lead plays out at half the speed it was built, with nothing of the song skipped.
- A model that falls 8 seconds behind is given up on and the song plays as it is.

Spotify's sound has to be float, stereo, one buffer a channel, at 44.1 or 48 kHz. At 48 kHz each window is converted for
the model and its vocals back.

### Lyrics

Karaoke's screen shows the chosen lyrics source's synced lyrics, like the custom lyrics view. Where that has none, or has
not answered in 2.5 seconds, it takes any others (`KaraokeLyricsSearch.swift`): SpicyLyrics, Spotify's own as Spotify
loads them for its card, LRCLIB, PetitLyrics. Lyrics timed by the word come before lyrics timed by the line. The lyrics
card, the lyrics button and the lyrics saved for offline stay with the chosen source. Genius has no timing. PetitLyrics
answers most songs' timed lyrics in a format of its own, which are left out.

### On a TV

`Sources/EeveeSpotify/Karaoke/TV` gives a TV or a Mac a picture of its own, over AirPlay's screen mirroring or a cable,
while the iPhone shows anything else: large lyrics beside the cover or Canvas, which also fills the screen behind them,
blurred.

- iOS 27 connects a scene for it once a view controller has registered a scene accessory, and takes it away while that
  view controller is not visible. Spotify's own are covered by its player, so `KaraokeTV` registers one in a window of a
  point's size. The calls go by name, as the SDK here does not have them. Before iOS 27 there is no TV picture.
- A countdown stands where nothing is sung for five seconds, or three at the beginning (`KaraokeTVRow.swift`). Lyrics
  timed by the line often do not say when a line ends, so there it takes a gap that no line would fill.
- Canvas comes from the player's metadata, else from the service Spotify asks for it.
- What moves is Core Animation's or drawn by the processor, as iOS keeps the graphics chip from apps in the background.

`[Karaoke][TV]` lines say when the scene comes, goes and changes state, whether the iPhone is locked, and how often the
picture was drawn since the line before. Whether it goes on while the iPhone is locked is not known yet. The TV page of
karaoke's screen has a way to turn the iPhone's screen dark without locking it.

## Models

Measured on the 50 seven-second clips of MUSDB18, the music that is left against the real one (higher is better), and
how loud the vocals still are in it (lower is better), both medians:

| Model | Size | Music | Vocals left |
|---|---|---|---|
| RoFormer | 210 MB | 16.0 dB | −22.7 dB |
| Light | 31 MB | 15.3 dB | −22.1 dB |
| SCNet | 22 MB | 14.3 dB | −18.9 dB |
| HTDemucs | 108 MB | 13.7 dB | −18.3 dB |
| Apple's unit, high quality | none | 9.6 dB | −9.4 dB |
| Apple's unit, standard | none | 6.4 dB | −1.6 dB |
| the song as it is | | 4.6 dB | 0 dB |

The RoFormer is [KimberleyJensen's vocal checkpoint](https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model)
(MIT), Light is HiDolen's Mini-BS-RoFormer-18M (MIT), SCNet is
[starrytong's](https://github.com/starrytong/SCNet) (MIT), and HTDemucs is
[Meta's](https://github.com/facebookresearch/demucs) (MIT). They are not part of this project: the app
downloads them from Hugging Face when asked to, the first three from
[Vitrine's page](https://huggingface.co/My-Name-Is-Jeff/vitrine-sing) and HTDemucs from
[t4t2k1m's](https://huggingface.co/t4t2k1m/metronitor-htdemucs-coreml), and checks them against sizes and checksums
kept in the code.

The models used in a session stay loaded beside the chosen one, so that going back to one is immediate, and the one
before plays on until a new one is ready. They are let go when another needs the memory, when iOS runs short of it, and
a minute after karaoke ends.

HTDemucs is measured above over whole clips. It hears 5.8 seconds before each window, needs iOS 17 where the others need
18, and has no copy on the Neural Engine, which answers it wrongly. On full, loud songs it can leave less of the vocals
than Light does.

## Testing

`Scripts/run-tests.sh` runs `Tests/KaraokeEngine` on the Mac: the engine against a mixer and a separator that are known
exactly, so every frame it plays is checked.

On the iPhone, turn on debug logging and look for `[Karaoke]` lines. Every 30 seconds while it is on, one says how long
a window takes (1750 ms keeps up), what is held, and where Spotify and the listener are in the song. Then check:

- the lyrics and the progress bar through a whole song, a seek, a skip, a pause, and into the next song
- pitch and speed changed while it is on
- AirPods and Bluetooth, a call or Siri, and moving playback to another device and back

### Heat

iOS gives apps no temperature, so `[Karaoke][Heat]` lines tell the models apart by the processor's power, by how long a
model is at work, and by how iOS's levels (nominal, fair, serious, critical) move meanwhile. There is one every 15
seconds and at each change of level, charging or model, then a table of all that ran since launch. A power in brackets
is what is added to the song played with no model for a minute or more in the same place (on the screen, in the
background, locked, with a TV), so play some with Original there first. The Neural Engine's energy is not in it. To compare models,
unplug the iPhone, keep the screen's brightness, and give each about five minutes from the same level.

Only at the critical level does the session itself step in: Light, or Apple's where that is not downloaded, takes over
from a downloaded model until iOS is back below serious.
