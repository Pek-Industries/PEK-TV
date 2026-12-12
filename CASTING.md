# Play on TV (send a film from your phone to the TV)

On a phone, tablet or PC, a movie or episode page has a **Play on TV** button (in the Simple layout too). It sends the title to a TV on
the same Wi-Fi and turns the phone into its remote: play / pause, back 10 s, forward 30 s, a seek bar, volume (PEK TV only) and
**Stop playing on TV**. The resume point stays on the phone, as if it had been watched there. TVs never show the button.

Play on TV is part of **PEK Cloud** (any paid plan, a grandfathered account, or an account on your own PEK Server). The list of TVs is
shown to everyone; picking one on a free account opens the usual PEK Cloud dialog, and a signed-out device is asked to sign in first.
The check is in the app (`Cloud.entitled`), like the other PEK Cloud features.

Code: `flutter_ui/lib/src/cast.dart` (session, list of TVs, controls), `cast_server.dart` (the phone's stream), `dlna.dart` (smart TVs),
`remote_host.dart` / `remote_client.dart` (PEK TV), `android/.../CastService.kt` (screen off). Tests: `test/cast_test.dart`,
`test/cast_ui_test.dart`.

## Where it can play

| | What it needs | What works there |
|---|---|---|
| **A TV with PEK TV** (Google TV, Chromecast with Google TV, Fire TV, Android TV boxes) | PEK TV open on the TV, and this phone paired with it once (Remote > Pair a phone, the same pairing as the phone remote). "Pair a TV" in the list opens the pairing screen. | Everything the TV's player does: any file PEK TV plays, subtitles (also the online search), sound settings, Skip Intro. A film split over several files plays as one. |
| **A DLNA smart TV** (Samsung, LG, Sony, Philips, many set-top boxes and soundbars) | Nothing: the list finds them on the network. | The TV's own player. What it can open depends on the TV: MP4 almost always, MKV on most recent TVs, HEVC / DTS / some subtitles not on all. Of a film split over several files, the first part plays. |
| **Mirror your screen** | Android's own screen casting (Cast screen, Smart View ...). | Shows the whole phone screen on the TV. The app only opens Android's settings for it (`openCastSettings`). Free for everyone: it is the phone's feature. |

Not sent yet: torrent streams, DVDs (`.iso` / `VIDEO_TS`) and music. Classic Chromecast dongles without Google TV are not supported
(they speak Google Cast, not DLNA).

## How it works

```
phone ── /api/stream/<id> (127.0.0.1 or the paired PEK Server, with the phone's key) ──▶ library server
  │
  └─ CastServer on :8768  ──  http://<phone>:8768/c/<32 hex token>/<part>/video.<ext>  ◀── the TV fetches this (Range works)

PEK TV:  phone ──ws :8766 {"t":"cast","urls":[...],"title","start","meta"}──▶ TV ── opens the links in PlayerScreen
         TV ──{"t":"status", ..., "cast":true, "ended"}──▶ phone (every 0.5 s; position for the controls and the resume point)
DLNA:    phone ──SSDP M-SEARCH AVTransport──▶ TVs; SOAP SetAVTransportURI / Play / Pause / Seek / Stop; GetPositionInfo every 1 s
```

- **The phone's stream (`CastServer`)** runs only while something is being cast and stops with the last link. Each cast gets a
  random 128-bit token; any other path, a wrong token, a method other than GET / HEAD, or a request with an `Origin` header (a web
  page) gets 404. It only passes bytes through: the TV's `Range` goes to the library server and the answer comes back unchanged.
  The phone's own key (`X-Pek-Token`, or a PEK Server's access key) is added on the way and never sent to the TV. DLNA TVs that ask
  get `contentFeatures.dlna.org` / `transferMode.dlna.org`.
- **PEK TV only plays what the phone itself serves.** A `cast` message is only taken from a paired, signed-in phone connection, and
  `RemoteProtocol.castUrls` refuses every link that is not `http://<that phone's IP>:8768/c/<token>/<n>/<name>`. If a film is already
  playing on the TV, it is closed first. `cast_stop` closes the film the phone sent (and nothing else). The TV records no resume point
  for it; the phone does.
- **Screen off (Android):** while casting, `CastService` (a `mediaPlayback` foreground service) shows "Playing on <TV>" and holds a
  CPU and Wi-Fi lock, so the stream keeps going when the phone locks. It stops when the cast ends or PEK TV is closed. The film still
  comes from the phone, so PEK TV must stay running there (not swiped away), and the phone must stay on the Wi-Fi.
- Leaving the Remote screen normally closes the phone remote connection; while a film from this phone is on a PEK TV it stays open,
  because the controls use it.

## Limits

- Phone and TV must be on the same network (the same /24 is preferred when the phone has several addresses). Guest Wi-Fi with
  "client isolation" blocks it.
- DLNA TVs differ: if one refuses a file ("Illegal MIME-type", or it shows an error), play it on a PEK TV instead. No transcoding is done.
- A TV running an older PEK TV does not answer `cast`; the phone says to update the TV.
