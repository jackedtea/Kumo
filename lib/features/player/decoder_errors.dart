// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

/// How long an error mpv logged is held back before it goes on screen.
///
/// media_kit turns **every** error-level log line from mpv into an error
/// event — among them `tcp: ffurl_read returned …`, which FFmpeg logs when a
/// read on the HTTP stream fails and then quietly reconnects. The film plays
/// on; a message over the middle of it saying otherwise is the bug. Waiting
/// this long tells the two apart: a stream that really died has not moved.
const decoderErrorGrace = Duration(seconds: 3);

/// How far playback has to move past an error for it to count as survived.
const decoderErrorRecovery = Duration(seconds: 1);

/// Whether playback carried on after an error logged at [at] — the position
/// is now [now] and has moved at least [decoderErrorRecovery] past it.
///
/// A null [at] is an error before the first position tick (opening the
/// file); any tick since then that reaches [decoderErrorRecovery] is
/// playback.
bool playbackOutlived({required Duration? at, required Duration? now}) {
  if (now == null) return false;
  return now - (at ?? Duration.zero) >= decoderErrorRecovery;
}
