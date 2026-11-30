// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

import 'dart:async';
import 'dart:io' show Directory, Platform;

import 'package:flutter/foundation.dart'
    show Uint8List, debugPrint, defaultTargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../core/redact.dart';
import '../../servers/media_library_source.dart';
import '../../servers/server_registry.dart';
import '../settings/player_settings.dart';
import '../../sources/media_source.dart';
import 'decoder_errors.dart';
import 'device_volume.dart';
import 'gapless.dart';
import 'playback_state.dart';
import 'remembered_tracks.dart';
import 'segment_skipper.dart';
import 'server_tracks.dart';
import 'silent_end.dart';
import 'smart_subtitles.dart';
import 'subtitle_fonts.dart';

/// Hand-written, per the project's no-codegen rule for Riverpod.
final playbackControllerProvider =
    NotifierProvider<PlaybackController, PlaybackState>(
  PlaybackController.new,
);

/// Owns the `media_kit` player and translates it into [PlaybackState].
///
/// This class is the only place in the app that imports `media_kit`, apart
/// from the widget that hosts the video surface — which cannot avoid it,
/// since `Video` needs a real [VideoController].
class PlaybackController extends Notifier<PlaybackState> {
  Player? _player;
  VideoController? _videoController;

  /// Last value read from libmpv's `hwdec-current`.
  ///
  /// Held here rather than fetched where it is needed: the stats snapshot is
  /// built synchronously from several streams, and reading an mpv property is
  /// asynchronous. So the property is polled at the points it can change — a
  /// new file, a new track list, a change to the setting — and the snapshot
  /// takes whatever the last read produced.
  String? _hwdec;
  final List<StreamSubscription<void>> _subs = <StreamSubscription<void>>[];

  /// The device's media volume, heard while "Sync volume with device" is
  /// on and nothing otherwise.
  StreamSubscription<double>? _deviceVolumeSub;

  /// Guards against re-reading the chapter list on every duration tick.
  bool _chaptersLoaded = false;

  /// Held while a step is in flight, so the end of a file cannot be acted on
  /// twice — the closing report the step waits on takes long enough that a
  /// second `completed` would otherwise skip an episode.
  bool _stepping = false;

  /// Where the position stream last reported, so [_applySegments] can tell a
  /// second of playback from a seek. Null until the first tick of a file.
  Duration? _lastPosition;

  /// The segments already seeked past on this file.
  ///
  /// An auto-skip lands on the segment's end, which is one millisecond from
  /// still being inside it; without this a rounding error or a rewind to just
  /// before the end can bounce the viewer out a second time.
  final Set<MediaSegment> _skipped = <MediaSegment>{};

  /// The starting tracks are chosen once per file, on the first real track
  /// list. Rerunning on every later one would undo a track the user picked
  /// by hand.
  bool _startingTracksApplied = false;

  /// The server's subtitle for this file, when it is one of the sidecar
  /// files not yet in the decoder's list; picked up as soon as it arrives.
  int? _pendingServerSubtitle;

  /// Fires once the position has stood still near the end of a file; see
  /// `silent_end.dart`. Re-armed by every tick that moves, so it only goes off
  /// when playback has stopped moving.
  Timer? _silentEnd;

  /// An error mpv logged, held for [decoderErrorGrace] to see whether
  /// playback survives it (see `decoder_errors.dart`), and the position it
  /// was logged at.
  String? _heldError;
  Duration? _heldErrorAt;
  Timer? _heldErrorTimer;

  /// Whether the error on screen came from mpv's log rather than from
  /// opening the file, so playback moving on again may take it back.
  bool _errorFromDecoder = false;

  /// Whether the user, rather than the decoder, paused the file.
  bool _pausedByUser = false;

  /// Whether the end of the open file has been acted on, so a decoder that
  /// reports the end after [_silentEnd] has does not skip an episode.
  bool _endHandled = false;

  bool get autoPlayNext => ref.read(playerSettingsProvider).autoPlayNext;

  /// Throttles resume writes. The position stream fires several times a
  /// second; persisting that often would hammer storage for no benefit.
  DateTime _lastResumeWrite = DateTime.fromMillisecondsSinceEpoch(0);
  static const _resumeInterval = Duration(seconds: 5);


  /// The stop in flight, if there is one.
  Future<void>? _stopping;

  /// Completes once the mpv properties media_kit leaves unset have been
  /// applied. [openResolved] waits on it so the first file already benefits.
  Future<void>? _nativeReady;

  /// The next song, resolved early and appended to mpv's own playlist so it
  /// starts without a gap ([gaplessNext] says when). `mpvIndex` is where it
  /// sits in that playlist; mpv moving there is the song changing.
  ({PlayableMedia media, int mpvIndex})? _gapless;

  /// Where the playing file sits in mpv's playlist. An `open` resets it to 0.
  int _mpvIndex = 0;

  /// Bumped whenever a prepared song stops being wanted, so a resolve still
  /// in flight for it is dropped when it lands.
  int _gaplessGeneration = 0;

  /// Falls back to a plain step when mpv was handed the next song and still
  /// stopped at the end — the appended file failed to load, say.
  Timer? _gaplessFallback;

  /// Pauses playback at [PlaybackState.sleepAt]. Here rather than on a
  /// screen, so it runs with music playing behind any screen at all.
  Timer? _sleepTimer;

  @override
  PlaybackState build() {
    ref.onDispose(_teardown);
    return const PlaybackState();
  }

  /// Non-null once [open] has been called at least once. The video surface
  /// waits on this.
  VideoController? get videoController => _videoController;

  /// Resolves [mediaRef] through its source and starts playback.
  ///
  /// Failure is reported through [PlaybackState.error] rather than thrown: a
  /// missing file must render as an inline message on the player, not as an
  /// unhandled exception.
  Future<void> open(MediaRef mediaRef) async {
    final sources = ref.read(mediaSourcesProvider);
    final source = sources[mediaRef.sourceId];

    if (source == null) {
      state = state.copyWith(error: 'Unknown source "${mediaRef.sourceId}"');
      return;
    }

    state = state.copyWith(buffering: true, clearError: true);

    try {
      final media = await source.resolve(mediaRef);
      await openResolved(media);
    } on MediaSourceException catch (e) {
      state = state.copyWith(buffering: false, error: e.message);
    } catch (e) {
      state = state.copyWith(buffering: false, error: 'Could not open: ${describeError(e)}');
    }
  }

  /// Plays an already-resolved handle. Used when a caller resolved ahead of
  /// time (the picker does, so the player opens with a title already known).
  Future<void> openResolved(PlayableMedia media, {PlaybackQueue? queue}) async {
    // A stop still in flight would tear this file's decoder down under it.
    await _stopping;

    final player = _ensurePlayer();

    // Applied before the first open so the very first file gets the cache
    // directory and decoder settings too.
    await _nativeReady;

    // Otherwise a second file inherits the first one's chapter list.
    _chaptersLoaded = false;
    _startingTracksApplied = false;
    _pendingServerSubtitle = null;
    _lastPosition = null;
    _forgetDecoderError();
    _errorFromDecoder = false;
    _skipped.clear();
    _silentEnd?.cancel();
    _pausedByUser = false;
    _endHandled = false;
    // `open` replaces mpv's playlist, the prepared song with it.
    _gaplessGeneration++;
    _gapless = null;
    _mpvIndex = 0;
    _gaplessFallback?.cancel();
    // The next file may well decode differently from this one — the setting
    // is the same, the codec is not — so the reading is dropped rather than
    // carried over and shown against the wrong video.
    _hwdec = null;

    state = state.copyWith(
      media: media,
      position: Duration.zero,
      duration: Duration.zero,
      buffered: Duration.zero,
      completed: false,
      buffering: true,
      containerChapters: const <MediaChapter>[],
      queue: queue,
      // "Stop after this song" meant the one that was playing.
      stopAfterCurrent: false,
      clearError: true,
    );

    try {
      await player.open(
        Media(
          media.uri.toString(),
          httpHeaders: media.headers.isEmpty ? null : media.headers,
          start: media.startPosition == Duration.zero
              ? null
              : media.startPosition,
        ),
      );
    } catch (e) {
      state = state.copyWith(buffering: false, error: 'Playback failed: ${describeError(e)}');
      return;
    }

    // After the open, not before: `sub-files-append` is read when a file is
    // loaded, so appending first would attach this file's subtitles to
    // whatever was already playing.
    await _loadServerSubtitles(media.externalSubtitles);

    unawaited(_prepareGapless());
  }

  /// Resolves the song after this one and appends it to mpv's playlist, so
  /// mpv runs straight into it. Silent on any failure: the cost is a gap.
  Future<void> _prepareGapless() async {
    final generation = ++_gaplessGeneration;
    final media = state.media;
    final player = _player;
    if (media == null || player == null || !media.isAudio) return;

    final next = gaplessNext(
      state.queue,
      loop: state.loop,
      gapless: ref.read(playerSettingsProvider).gapless,
      stopAfterCurrent: state.stopAfterCurrent,
    );
    final nextRef = next?.current;
    if (nextRef == null) return;

    final source = ref.read(mediaSourcesProvider)[nextRef.sourceId];
    if (source == null) return;

    final PlayableMedia resolved;
    try {
      resolved = await source.resolve(nextRef);
    } catch (e) {
      debugPrint(
        'Could not prepare ${nextRef.itemId} gaplessly: ${describeError(e)}',
      );
      return;
    }

    // Something changed while it resolved: another song, a reordered queue,
    // a stop. Whoever changed it has prepared again if it was wanted.
    if (generation != _gaplessGeneration ||
        !identical(state.media, media) ||
        !identical(_player, player)) {
      return;
    }
    // `loadfile … append` carries a URL and nothing else: no headers and no
    // start position. A song needing either opens the ordinary way.
    if (!resolved.isAudio ||
        resolved.headers.isNotEmpty ||
        resolved.startPosition != Duration.zero) {
      return;
    }

    try {
      await player.add(Media(resolved.uri.toString()));
    } catch (e) {
      debugPrint('Could not append ${nextRef.itemId}: ${describeError(e)}');
      return;
    }
    if (generation != _gaplessGeneration) return;

    _gapless = (
      media: resolved,
      mpvIndex: player.state.playlist.medias.length - 1,
    );
  }

  /// Takes the prepared song back out of mpv's playlist and prepares again,
  /// after anything that may have changed what comes next.
  void _refreshGapless() {
    _gaplessGeneration++;
    final prepared = _gapless;
    _gapless = null;
    final player = _player;
    if (prepared != null && player != null) {
      unawaited(
        player.remove(prepared.mpvIndex).catchError((Object e) {
          debugPrint('Could not drop the prepared song: $e');
        }),
      );
    }
    unawaited(_prepareGapless());
  }

  /// mpv moved on to the prepared song by itself: the queue, the state and
  /// the server catch up here, as a step to the next song would have.
  void _onGaplessAdvance(PlayableMedia next) {
    _gaplessFallback?.cancel();
    _gapless = null;

    final previous = state.media;
    // The song just finished, so it played to its end.
    final finishedAt =
        state.duration > Duration.zero ? state.duration : state.position;
    final queue = gaplessNext(
      state.queue,
      loop: state.loop,
      gapless: ref.read(playerSettingsProvider).gapless,
    );

    _chaptersLoaded = false;
    _startingTracksApplied = false;
    _pendingServerSubtitle = null;
    _lastPosition = null;
    _forgetDecoderError();
    _errorFromDecoder = false;
    _skipped.clear();
    _silentEnd?.cancel();
    _pausedByUser = false;
    _endHandled = false;
    _hwdec = null;
    // The new song is reported on its first tick, not five seconds in.
    _lastResumeWrite = DateTime.fromMillisecondsSinceEpoch(0);

    state = state.copyWith(
      media: next,
      queue: queue != null && queue.current == next.ref ? queue : null,
      position: Duration.zero,
      duration: Duration.zero,
      buffered: Duration.zero,
      completed: false,
      containerChapters: const <MediaChapter>[],
      stopAfterCurrent: false,
      clearError: true,
    );

    if (previous != null) {
      unawaited(_reportStoppedFor(previous, finishedAt));
    }
    unawaited(_prepareGapless());
  }

  /// Hands libmpv the subtitle files a server keeps beside the video.
  ///
  /// Appended without being selected. Which one to show is smart subtitles'
  /// decision or the user's, and a server that holds six languages would
  /// otherwise leave whichever it listed last on the screen.
  Future<void> _loadServerSubtitles(List<ExternalSubtitle> subtitles) async {
    if (subtitles.isEmpty) return;

    final platform = _player?.platform;
    if (platform is! NativePlayer) return;

    for (final ExternalSubtitle subtitle in subtitles) {
      try {
        await platform.setProperty('sub-files-append', subtitle.uri.toString());
      } catch (e) {
        // One unreadable subtitle must not cost the user the other five, and
        // it costs them nothing they can see: the track simply is not listed.
        debugPrint('Could not attach ${subtitle.label}: ${describeError(e)}');
      }
    }
  }

  /// Acts on the stretch [now] has just entered, if the user asked for it.
  ///
  /// The rule itself lives in [segmentToSkip], where it can be tested against
  /// a table of positions rather than against a decoder.
  Future<void> _applySegments(Duration? previous, Duration now) async {
    final settings = ref.read(playerSettingsProvider);

    final segment = segmentToSkip(
      segments: state.segments,
      previous: previous,
      now: now,
      actionFor: settings.actionFor,
      alreadySkipped: _skipped,
      openedAt: state.media?.startPosition ?? Duration.zero,
    );
    if (segment == null) return;

    _skipped.add(segment);
    await seek(segment.end);
  }

  /// Works out what [mediaRef] plays alongside and turns it into the
  /// playlist.
  ///
  /// Two shapes of answer, because sources come in two shapes: a folder to
  /// list, or a server that has to be asked which episodes belong to the
  /// series. Without the second, an episode opened from a library plays alone
  /// — no prev/next, and nothing for "Auto-play next episode" to roll on to.
  ///
  /// Runs *after* playback has started, deliberately: the file the user asked
  /// for should begin immediately rather than waiting on a listing that may
  /// cross a network. Prev/next simply appear a moment later.
  ///
  /// Failure is silent by design — a listing that cannot be read costs the
  /// user the step buttons, not their video.
  Future<void> loadSiblingQueue(MediaRef mediaRef) async {
    final source = ref.read(mediaSourcesProvider)[mediaRef.sourceId];

    // There is one place a playlist can come from now. It used to fall back
    // to the Android media index, for a file handed over by another app with
    // a `content://` URI that had no directory to list; nothing hands this
    // app a file any more.
    final siblings = await _sourceSiblings(source, mediaRef);
    if (siblings == null || siblings.items.length <= 1) return;

    state = state.copyWith(
      queue: PlaybackQueue(
        items: siblings.items,
        index: siblings.index,
        // A server answers with a series, which is what makes the
        // end-of-episode prompt say "Next episode". Kept as a check rather
        // than hard-coded: a source that cannot answer `siblingsOf` has no
        // series to claim.
        kind: source is QueueableSource
            ? PlaybackQueueKind.series
            : PlaybackQueueKind.single,
      ),
    );
  }

  /// What the item's own source says plays beside it.
  ///
  /// Null rather than throwing, and null for a run of one: both mean "no
  /// playlist from here", and the caller has somewhere else to ask.
  Future<({List<MediaRef> items, int index})?> _sourceSiblings(
    MediaSource? source,
    MediaRef mediaRef,
  ) async {
    try {
      final found = switch (source) {
        final QueueableSource s => await s.siblingsOf(mediaRef),
        _ => null,
      };
      return (found == null || found.items.length <= 1) ? null : found;
    } catch (e) {
      debugPrint('No playlist from ${mediaRef.sourceId}: $e');
      return null;
    }
  }

  /// [item] straight after what is playing.
  void queueNext(MediaRef item) {
    state = state.copyWith(queue: _queueWithCurrent().playingNext(item));
    _queueChanged();
  }

  /// [item] at the end of the queue.
  void addToQueue(MediaRef item) {
    state = state.copyWith(queue: _queueWithCurrent().appended(item));
    _queueChanged();
  }

  void moveInQueue(int from, int to) {
    state = state.copyWith(queue: state.queue.moved(from, to));
    _queueChanged();
  }

  void removeFromQueue(int at) {
    state = state.copyWith(queue: state.queue.removedAt(at));
    _queueChanged();
  }

  void clearQueue() {
    state = state.copyWith(queue: state.queue.clearedUpcoming());
    _queueChanged();
  }

  /// Turns shuffle on or off without touching what is playing.
  void setShuffle(bool on) {
    state = state.copyWith(
      queue: on ? state.queue.shuffled() : state.queue.inOriginalOrder(),
    );
    _queueChanged();
  }

  /// Keeps the prepared song when it is still the one that comes next, and
  /// swaps it otherwise.
  void _queueChanged() {
    final prepared = _gapless;
    final next = gaplessNext(
      state.queue,
      loop: state.loop,
      gapless: ref.read(playerSettingsProvider).gapless,
      stopAfterCurrent: state.stopAfterCurrent,
    );
    if (prepared != null && next?.current == prepared.media.ref) return;
    if (prepared == null && next == null) return;
    _refreshGapless();
  }

  /// Pauses at the end of what is playing rather than going on to the next.
  void setStopAfterCurrent(bool on) {
    state = state.copyWith(stopAfterCurrent: on);
    _queueChanged();
  }

  /// Pauses playback once [after] has passed; null turns the timer off.
  void setSleepTimer(Duration? after) {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    if (after == null) {
      state = state.copyWith(clearSleepAt: true);
      return;
    }

    state = state.copyWith(sleepAt: DateTime.now().add(after));
    _sleepTimer = Timer(after, () {
      _sleepTimer = null;
      state = state.copyWith(clearSleepAt: true);
      unawaited(pause());
    });
  }

  /// The queue to add to. A lone song has an empty one, and adding to that
  /// has to put it in the queue first or it would be played past.
  PlaybackQueue _queueWithCurrent() {
    final media = state.media;
    if (!state.queue.isEmpty || media == null) return state.queue;
    return PlaybackQueue(
      items: <MediaRef>[media.ref],
      kind: media.isAudio ? PlaybackQueueKind.music : PlaybackQueueKind.single,
    );
  }

  /// Jumps to the item at [index] in the queue.
  Future<void> playAt(int index) async {
    if (index != state.queue.index) await _step(index - state.queue.index);
  }

  /// Plays the current item again from the top: the decoder has let go of a
  /// file it finished, so there is nothing left to seek in.
  Future<void> restartCurrent() async {
    final media = state.media;
    if (media == null || _stepping) return;

    _stepping = true;
    try {
      await _closeCurrent();
      await open(media.ref);
    } finally {
      _stepping = false;
    }
  }

  /// Steps to the previous file in the folder.
  Future<void> playPrevious() => _step(-1);

  /// Steps to the next file in the folder.
  Future<void> playNext() => _step(1);

  Future<void> _step(int delta) async {
    if (_stepping) return;

    final next = state.queue.stepTo(state.queue.index + delta);
    if (next == null) return;

    final source = ref.read(mediaSourcesProvider)[next.current!.sourceId];
    if (source == null) return;

    _stepping = true;
    try {
      await _openAt(next, source);
    } finally {
      _stepping = false;
    }
  }

  /// Plays the first file of the folder again, for [LoopMode.all].
  Future<void> _restartQueue() async {
    if (_stepping) return;

    final first = state.queue.stepTo(0);
    if (first == null) return;

    final source = ref.read(mediaSourcesProvider)[first.current!.sourceId];
    if (source == null) return;

    _stepping = true;
    try {
      await _openAt(first, source);
    } finally {
      _stepping = false;
    }
  }

  Future<void> _openAt(PlaybackQueue queue, MediaSource source) async {
    final mediaRef = queue.current;
    if (mediaRef == null) return;

    // The episode being stepped away from is done with, and nothing else
    // will say so: the teardown that normally reports it only runs when the
    // player closes, so a binge would otherwise leave a session open on the
    // server for every episode it rolled through.
    await _closeCurrent();

    state = state.copyWith(queue: queue, buffering: true, clearError: true);

    try {
      final media = await source.resolve(mediaRef);
      // No queue passed: it went into the state above, and a song added while
      // this one was resolving must not be overwritten by the older list.
      await openResolved(media);
    } on MediaSourceException catch (e) {
      state = state.copyWith(buffering: false, error: e.message);
    } catch (e) {
      state = state.copyWith(buffering: false, error: 'Could not open: ${describeError(e)}');
    }
  }

  /// Plays [media] in place of whatever is open, on the same player screen.
  ///
  /// What the phone remote's "play this" needs while a film is already up on
  /// the receiver: pushing a second `/player` would have the first one's
  /// `dispose` stop the decoder underneath the new file. The old item gets
  /// its closing report first, as a step to the next episode does.
  ///
  /// [queue] is what follows it, when the caller assembled one; otherwise the
  /// player works it out from the item.
  Future<void> openInstead(PlayableMedia media, {PlaybackQueue? queue}) async {
    await _stopping;
    await _closeCurrent();
    // An empty queue rather than null, which `copyWith` reads as "keep" —
    // the last series' episodes would otherwise sit under an unrelated film.
    await openResolved(media, queue: queue ?? const PlaybackQueue());
    if (queue == null) await loadSiblingQueue(media.ref);
  }

  Future<void> playOrPause() async {
    _pausedByUser = state.playing;
    await _player?.playOrPause();
  }

  Future<void> play() async {
    _pausedByUser = false;
    await _player?.play();
  }

  Future<void> pause() async {
    _pausedByUser = true;
    await _player?.pause();
  }

  Future<void> seek(Duration to) async {
    final duration = state.duration;
    final clamped = to < Duration.zero
        ? Duration.zero
        : (duration > Duration.zero && to > duration ? duration : to);
    await _player?.seek(clamped);
    // Optimistic: the position stream lags a frame behind a seek, and the
    // scrubber must not snap back to where it was.
    state = state.copyWith(position: clamped);
  }

  /// Relative jump for the ±10s / ±30s controls and double-tap gestures.
  Future<void> skip(Duration delta) => seek(state.position + delta);

  Future<void> setSpeed(double speed) async {
    await _player?.setRate(speed);
    state = state.copyWith(speed: speed);
  }

  /// The player's own level, 0–100, or up to 200 with "Boost volume" on.
  Future<void> setVolume(double volume) async {
    final ceiling = ref.read(playerSettingsProvider).volumeBoost.toDouble();
    final clamped = volume.clamp(0.0, ceiling);
    await _player?.setVolume(clamped);
    state = state.copyWith(volume: clamped);
  }

  /// What the volume gesture moves: [PlaybackState.volumeLevel].
  ///
  /// Synced with the device, the first 100% is the device's own volume and
  /// the rest the player's boost ([splitVolumeLevel]); otherwise it is the
  /// player's level alone.
  Future<void> setVolumeLevel(double level) async {
    if (state.deviceVolume == null) return setVolume(level);

    final ceiling = ref.read(playerSettingsProvider).volumeBoost.toDouble();
    final split = splitVolumeLevel(level.clamp(0.0, ceiling));
    // Drawn at once: the gesture reads the level back on its next frame, and
    // a round trip through the platform would make it stutter.
    state = state.copyWith(deviceVolume: split.device);
    if (state.volume != split.player) await setVolume(split.player);
    final settled = await DeviceVolume.set(split.device);
    if (settled != null && level <= 100) {
      state = state.copyWith(deviceVolume: settled);
    }
  }

  /// Starts or stops following the device's media volume, and keeps the
  /// player's own level inside what the settings now allow.
  Future<void> _applyVolumeSettings(PlayerSettings settings) async {
    if (state.volume > settings.volumeBoost) {
      await setVolume(settings.volumeBoost.toDouble());
    }

    if (!settings.syncDeviceVolume || !DeviceVolume.available) {
      await _deviceVolumeSub?.cancel();
      _deviceVolumeSub = null;
      if (state.deviceVolume != null) {
        state = state.copyWith(clearDeviceVolume: true);
      }
      return;
    }

    _deviceVolumeSub ??= DeviceVolume.changes().listen((device) {
      state = state.copyWith(deviceVolume: device);
      // The buttons turned it down from the top: the boost above the
      // device's maximum goes with it, or "quieter" would still be 180%.
      if (device < 0.999 && state.volume > 100) unawaited(setVolume(100));
    });

    final device = await DeviceVolume.get();
    if (device == null) return;
    state = state.copyWith(deviceVolume: device);
    // Synced, the device is the volume below 100%; a player left at 40%
    // underneath it would make the device's maximum only 40%.
    if (state.volume < 100) await setVolume(100);
  }

  /// Steps the loop control on to its next mode.
  ///
  /// `all` is skipped for a lone video: mpv's playlist holds exactly one item
  /// whatever the folder holds, so repeating "the playlist" and repeating the
  /// file would be the same thing with two different labels.
  Future<void> cycleLoop() =>
      setLoop(state.loop.next(hasSiblings: state.queue.hasSiblings));

  /// Repeat one goes straight into libmpv, which loops the file without a
  /// gap. Repeat all cannot: the folder is the app's queue and mpv has never
  /// been told about it, so the roll back to the first file is done in the
  /// completion handler alongside auto-play-next.
  Future<void> setLoop(LoopMode mode) async {
    await _player?.setPlaylistMode(
      mode == LoopMode.one ? PlaylistMode.single : PlaylistMode.none,
    );
    state = state.copyWith(loop: mode);
    _queueChanged();
  }

  /// The frame on screen right now, as JPEG bytes, or null.
  ///
  /// Null for an audio-only file, a frame that is not decoded yet, or a
  /// backend that cannot screenshot — the caller says so rather than writing
  /// an empty file.
  Future<Uint8List?> captureFrame() async {
    final player = _player;
    if (player == null) return null;

    try {
      return await player.screenshot();
    } catch (e) {
      debugPrint('Could not take a screenshot: $e');
      return null;
    }
  }

  /// Opens the current item again, at [at].
  ///
  /// What a quality change needs: the URL the server hands out encodes the
  /// decision it made, so a new cap only takes effect on a fresh
  /// `PlaybackInfo`. Reopening rather than seeking, because there is nothing
  /// to seek — the stream being played is a different stream afterwards.
  ///
  /// The position is passed in rather than read here: by the time this runs
  /// the sheet has been open for a moment and the film has moved on.
  Future<void> reopenCurrent({Duration? at}) async {
    final media = state.media;
    if (media == null) return;

    final source = ref.read(mediaSourcesProvider)[media.ref.sourceId];
    if (source == null) return;

    final resume = at ?? state.position;
    final queue = state.queue;

    state = state.copyWith(buffering: true, clearError: true);

    try {
      final resolved = await source.resolve(media.ref);
      await openResolved(
        resolved.startingAt(resume),
        queue: queue.isEmpty ? null : queue,
      );
    } on MediaSourceException catch (e) {
      state = state.copyWith(buffering: false, error: e.message);
    }
  }

  /// Releases the backend but keeps the notifier alive, so leaving the player
  /// screen does not strand a decoder.
  ///
  /// Whatever opens next waits for this through [_stopping]. A song tapped a
  /// moment after leaving a film would otherwise start, and then be wiped by
  /// this finishing behind it.
  Future<void> stop() {
    final run = _stopNow();
    _stopping = run;
    return run.whenComplete(() {
      if (identical(_stopping, run)) _stopping = null;
    });
  }

  Future<void> _stopNow() async {
    // Silence first, and synchronously as far as the decoder is concerned.
    //
    // Everything below this line waits on something slow — a frame grabbed
    // off the player, a write to disk, a report to a server that may be
    // unreachable — and until the teardown at the end of it the file is
    // still playing. That is what "I pressed back and the film kept going"
    // was: not a leaked route, just several seconds of bookkeeping with the
    // audio thread left running underneath it.
    await _player?.pause();

    await _closeCurrent();

    await _teardownAsync();
    _sleepTimer?.cancel();
    _sleepTimer = null;
    state = const PlaybackState();

    // The server's own shelves are what show a resumable item now, and they
    // are invalidated by the screens that draw them when they come back into
    // view — there is no local store here left to tell anything about.
  }

  /// Files the closing report for whatever is playing now.
  ///
  /// Force a final write: the throttle would otherwise drop the last few
  /// seconds, which is exactly the position the user will resume from.
  /// Awaited, unlike the periodic writes — it grabs a frame off the player,
  /// and tearing the player down underneath that would lose the still. The
  /// server report goes second and while there is still a session to close:
  /// it is what ends the transcode and what marks a finished episode watched.
  ///
  /// Bounded, because none of it is worth holding anything open for: a server
  /// that has gone away must cost the user a progress report, not a player
  /// that never closes or a next episode that never starts.
  Future<void> _closeCurrent() async {
    if (state.media == null) return;

    try {
      await Future<void>(() async {
        await _recordProgress(force: true);
        await _reportStopped();
      }).timeout(const Duration(seconds: 5));
    } catch (e) {
      debugPrint('Gave up on the closing report: $e');
    }
  }

  Player _ensurePlayer() {
    final existing = _player;
    if (existing != null) return existing;

    final player = Player(
      configuration: PlayerConfiguration(
        // Without this libmpv sets `sub-ass: no` and renders ASS/SSA as plain
        // text, discarding every style, position and karaoke tag.
        libass: true,
        // Android's fontconfig cannot see system fonts, so libass silently
        // fails to render there unless it is handed a font itself. The app
        // already bundles Roboto for its own UI; reuse it.
        libassAndroidFont:
            Platform.isAndroid ? 'assets/fonts/Roboto-Variable.ttf' : null,
        libassAndroidFontName: Platform.isAndroid ? 'Roboto' : null,
        // Warnings as well as errors: a subtitle codec that cannot be found
        // is reported at warn level, and that line is the only place the
        // failure is visible. Surfaced in the stats overlay.
        logLevel: MPVLogLevel.warn,
      ),
    );
    _player = player;
    _videoController = VideoController(player);
    _listen(player);
    _nativeReady = _configureNative(player);
    return player;
  }

  /// Selects a subtitle stream. Pass null for "off".
  Future<void> setSubtitleTrack(MediaTrack? track) async {
    final player = _player;
    if (player == null) return;
    await player.setSubtitleTrack(
      track == null || track.isOff
          ? SubtitleTrack.no()
          : SubtitleTrack(track.id, track.label, track.language),
    );
  }

  Future<void> setAudioTrack(MediaTrack track) async {
    final player = _player;
    if (player == null) return;
    await player.setAudioTrack(
      track.isAuto
          ? AudioTrack.auto()
          : AudioTrack(track.id, track.label, track.language),
    );
  }

  /// A track the user picked in the audio and subtitle dialog.
  ///
  /// Remembered for the series (or the film) so the next episode opens on
  /// it, and reported to the server at once, which keeps it as the choice for
  /// this item on every device. Tracks set by any other path — smart
  /// subtitles, the server's own default — are not the user's choice and are
  /// not remembered.
  Future<void> chooseAudioTrack(MediaTrack track) async {
    await setAudioTrack(track);
    final media = state.media;
    if (media == null) return;
    await ref
        .read(rememberedTracksProvider.notifier)
        .rememberAudio(_trackGroup(media), track);
    await _reportToSource(media, paused: !state.playing, audio: track);
  }

  /// As [chooseAudioTrack]; null is subtitles off, and that is remembered too.
  Future<void> chooseSubtitleTrack(MediaTrack? track) async {
    await setSubtitleTrack(track);
    final media = state.media;
    if (media == null) return;
    _pendingServerSubtitle = null;
    await ref
        .read(rememberedTracksProvider.notifier)
        .rememberSubtitle(_trackGroup(media), track);
    await _reportToSource(
      media,
      paused: !state.playing,
      subtitle: track ?? _offTrack,
    );
  }

  static const MediaTrack _offTrack =
      MediaTrack(id: 'no', kind: TrackKind.subtitle, label: 'Off');

  /// What a choice is remembered against: the series for an episode, the
  /// item for anything else, and the server either way — two servers' ids
  /// can meet.
  String _trackGroup(PlayableMedia media) =>
      '${media.ref.sourceId}:${media.seriesId ?? media.ref.itemId}';

  /// Chooses the tracks a file opens on.
  ///
  /// In order, each deciding only what the one before left open:
  ///
  /// 1. Tracks picked on the episode page before Play — the server was told,
  ///    and its default *is* that choice. Nothing remembered overrides it.
  /// 2. What the user last picked by hand in this series (or this film).
  ///    The server remembers per item only, so this is what carries a choice
  ///    on to the next episode.
  /// 3. Smart subtitles, with a preferred language set.
  /// 4. The server's default: the user's server-side language and subtitle
  ///    settings, and the track last reported on this item from any device.
  ///
  /// libmpv's own "auto" — whatever the muxer flagged — only where none of
  /// these could say.
  Future<void> _applyStartingTracks() async {
    final media = state.media;
    if (media == null) return;

    if (media.tracksChosen) {
      final (audio, subtitle) = await _applyServerDefaults(media);
      // A choice made before Play is a choice made by hand.
      final memory = ref.read(rememberedTracksProvider.notifier);
      final group = _trackGroup(media);
      if (audio != null) await memory.rememberAudio(group, audio);
      if (subtitle != null) {
        await memory.rememberSubtitle(group, subtitle.isOff ? null : subtitle);
      }
      return;
    }

    final remembered = await ref
        .read(rememberedTracksProvider.notifier)
        .forGroup(_trackGroup(media));
    // The viewer may have stepped on while that was read.
    if (!identical(state.media, media)) return;

    var audioDone = false;
    var subtitleDone = false;

    if (remembered?.audio case final RememberedTrack audio) {
      final track = matchRemembered(state.audioTracks, audio);
      if (track != null) {
        await setAudioTrack(track);
        audioDone = true;
      }
    }
    if (remembered?.subtitle case final RememberedTrack subtitle) {
      if (subtitle.off) {
        await setSubtitleTrack(null);
        subtitleDone = true;
      } else {
        final track = matchRemembered(state.subtitleTracks, subtitle);
        if (track != null) {
          await setSubtitleTrack(track);
          subtitleDone = true;
        }
      }
    }
    if (audioDone && subtitleDone) return;

    // Smart subtitles decide audio and subtitles together, so only where
    // memory decided neither.
    if (!audioDone && !subtitleDone && await applySmartSubtitles()) return;

    await _applyServerDefaults(
      media,
      audio: !audioDone,
      subtitle: !subtitleDone,
    );
  }

  /// Selects the server's default tracks, where they can be found in the
  /// decoder's list, and returns what was selected.
  Future<(MediaTrack?, MediaTrack?)> _applyServerDefaults(
    PlayableMedia media, {
    bool audio = true,
    bool subtitle = true,
  }) async {
    MediaTrack? audioTrack;
    MediaTrack? subtitleTrack;

    // On a transcode the server's choice is in the stream already, and the
    // decoder's list says nothing about which of the original's it is; the
    // lookups answer null there.
    final audioIndex = media.defaultAudioIndex;
    if (audio && audioIndex != null) {
      audioTrack = trackForServerIndex(
        audioIndex,
        TrackKind.audio,
        state.audioTracks,
        media,
      );
      if (audioTrack != null) await setAudioTrack(audioTrack);
    }

    final subtitleIndex = media.defaultSubtitleIndex;
    if (subtitle && subtitleIndex != null && media.isDirectPlay) {
      if (subtitleIndex == serverSubtitlesOff) {
        await setSubtitleTrack(null);
        subtitleTrack = _offTrack;
      } else {
        subtitleTrack = trackForServerIndex(
          subtitleIndex,
          TrackKind.subtitle,
          state.subtitleTracks,
          media,
        );
        if (subtitleTrack != null) {
          await setSubtitleTrack(subtitleTrack);
        } else {
          _pendingServerSubtitle = subtitleIndex;
        }
      }
    }
    return (audioTrack, subtitleTrack);
  }

  /// The server's sidecar subtitle, once the decoder has listed it.
  Future<void> _applyPendingServerSubtitle() async {
    final index = _pendingServerSubtitle;
    final media = state.media;
    if (index == null || media == null) return;
    final track = trackForServerIndex(
      index,
      TrackKind.subtitle,
      state.subtitleTracks,
      media,
    );
    if (track == null) return;
    _pendingServerSubtitle = null;
    await setSubtitleTrack(track);
  }

  void _listen(Player player) {
    final s = player.stream;
    _subs.addAll(<StreamSubscription<void>>[
      s.position.listen((v) {
        final previous = _lastPosition;
        _lastPosition = v;
        state = state.copyWith(position: v);
        _settleDecoderError(onTick: true);
        unawaited(_applySegments(previous, v));
        unawaited(_recordProgress());
        _watchForSilentEnd();
      }),
      s.duration.listen((v) {
        state = state.copyWith(duration: v);
        // A known duration means the file is demuxed, which is the earliest
        // point the container's chapter list can be read.
        if (v > Duration.zero && !_chaptersLoaded) {
          _chaptersLoaded = true;
          unawaited(_loadContainerChapters(v));
        }
      }),
      s.buffer.listen((v) => state = state.copyWith(buffered: v)),
      s.playlist.listen((playlist) {
        if (playlist.index == _mpvIndex) return;
        _mpvIndex = playlist.index;
        final prepared = _gapless;
        // A step in progress opens its own file; mpv running on underneath it
        // would report the same song twice.
        if (prepared != null &&
            playlist.index == prepared.mpvIndex &&
            !_stepping) {
          _onGaplessAdvance(prepared.media);
        }
      }),
      s.playing.listen((v) => state = state.copyWith(playing: v)),
      s.buffering.listen((v) => state = state.copyWith(buffering: v)),
      s.completed.listen((v) {
        state = state.copyWith(completed: v);
        if (v) _onFileEnded();
      }),
      s.volume.listen((v) => state = state.copyWith(volume: v)),
      s.rate.listen((v) => state = state.copyWith(speed: v)),
      s.tracks.listen((t) {
        state = state.copyWith(
          audioTracks: t.audio.map(_toTrack).toList(),
          subtitleTracks: t.subtitle.map(_toTrack).toList(),
        );

        // mpv publishes a list holding only its "auto" and "no" placeholders
        // before a file is demuxed; waiting for a real track keeps the rule
        // from running against nothing.
        final real = state.audioTracks.where((x) => !x.isAuto && !x.isOff);
        if (!_startingTracksApplied && real.isNotEmpty) {
          _startingTracksApplied = true;
          unawaited(_applyStartingTracks());
        } else {
          unawaited(_applyPendingServerSubtitle());
        }

        // A demuxed file is the earliest point mpv has chosen a decoder for
        // it, and a codec the GPU refuses is exactly the case worth
        // reporting — the setting says "prefer hardware" and the picture is
        // coming off the CPU regardless.
        unawaited(refreshDecoder());
      }),
      s.track.listen((t) {
        state = state.copyWith(
          activeAudio: _toTrack(t.audio),
          activeSubtitle: _toTrack(t.subtitle),
          stats: _statsFrom(player, t),
        );
      }),
      s.width.listen((_) => state = state.copyWith(stats: _statsFrom(player))),
      s.height.listen((_) => state = state.copyWith(stats: _statsFrom(player))),
      s.error.listen((e) {
        // mpv names the stream it could not open, token and all; this line
        // goes on screen and out to a phone remote.
        //
        // Not straight away: media_kit reports every error-level log line,
        // including a read FFmpeg retries and recovers from, so the line is
        // held until it is clear playback did not carry on regardless.
        _heldError = redactSecrets(e);
        _heldErrorAt = _lastPosition;
        _heldErrorTimer?.cancel();
        _heldErrorTimer = Timer(decoderErrorGrace, _settleDecoderError);
      }),
      s.log.listen((entry) {
        final line = redactSecrets(
          '[${entry.level}] ${entry.prefix}: ${entry.text.trim()}',
        );
        state = state.copyWith(
          logLines: <String>[
            // Oldest first, capped — an unbounded list on a long film would
            // grow without limit.
            ...state.logLines.length >= PlaybackState.logLimit
                ? state.logLines.skip(1)
                : state.logLines,
            line,
          ],
        );
      }),
    ]);
  }

  /// Reports where playback got to, at most once every [_resumeInterval].
  ///
  /// Throttled because the position stream fires several times a second and
  /// each report is a request.
  ///
  /// **The server is the only place this goes now.** It used to write a local
  /// resume point first — with a JPEG of the current frame beside it — and
  /// tell the server second, so that the Continue-watching shelf on the Files
  /// tab worked offline. There is no Files tab and no local library: every
  /// item playing came from a server, and that server has been collecting the
  /// position from every device the user owns. A second copy on this one
  /// could only disagree with it.
  Future<void> _recordProgress({bool force = false}) async {
    final media = state.media;
    if (media == null || state.duration <= Duration.zero) return;

    final now = DateTime.now();
    if (!force && now.difference(_lastResumeWrite) < _resumeInterval) return;
    _lastResumeWrite = now;

    await _reportToSource(media, paused: !state.playing);
  }

  /// Passes the position on to a source that keeps watch state of its own,
  /// with the tracks playing — [audio] and [subtitle] where the caller knows
  /// better than the state, which catches up a moment after a switch.
  Future<void> _reportToSource(
    PlayableMedia media, {
    required bool paused,
    MediaTrack? audio,
    MediaTrack? subtitle,
  }) {
    final source = ref.read(mediaSourcesProvider)[media.ref.sourceId];
    if (source case final ProgressReporting reporter) {
      final playingAudio = audio ?? state.activeAudio;
      final playingSubtitle = subtitle ?? state.activeSubtitle;
      return reporter.reportProgress(
        media.ref.itemId,
        position: state.position,
        isPaused: paused,
        audioStreamIndex: playingAudio == null
            ? null
            : serverIndexOf(playingAudio, state.audioTracks, media),
        subtitleStreamIndex: playingSubtitle == null
            ? null
            : serverIndexOf(playingSubtitle, state.subtitleTracks, media),
      );
    }
    return Future<void>.value();
  }

  /// Switches between hardware and software decoding without leaving the film.
  ///
  /// The same preference the Player settings page owns, written through the
  /// same notifier — a shortcut to it, not a second setting. Reachable from
  /// the player because the file that needs it is the one already on screen:
  /// a driver that mishandles a codec shows a green or juddering picture, and
  /// "software" is the only way past it.
  ///
  /// mpv reinitialises the video chain on an `hwdec` change, so this takes
  /// effect on the frame after it rather than on the next file.
  Future<void> setHardwareDecoding(HardwareDecoding mode) async {
    final settings = ref.read(playerSettingsProvider);
    if (settings.hardwareDecoding == mode) return;

    final next = settings.copyWith(hardwareDecoding: mode);
    await ref.read(playerSettingsProvider.notifier).update(next);
    // Which also re-reads what mpv settled on, so there is one place that
    // pushes `hwdec` and one place that reports the result of having done so.
    await applySettings(next);
  }

  /// Re-reads which decoder is running and publishes it.
  ///
  /// Asking for hardware is not the same as getting it: mpv falls back to
  /// software on its own whenever the GPU cannot take a codec, and says so
  /// nowhere but this property. Without it the picker would report the
  /// user's request back to them as though it were the outcome.
  Future<void> refreshDecoder() async {
    final player = _player;
    final platform = player?.platform;
    // Any backend without the mpv property interface simply never reports a
    // decoder, and the stats line falls back to the description heuristic.
    if (player == null || platform is! NativePlayer) return;

    try {
      final value = (await platform.getProperty('hwdec-current')).trim();
      if (value.isEmpty || value == _hwdec) return;
      _hwdec = value;
      state = state.copyWith(stats: _statsFrom(player));
    } catch (e) {
      debugPrint('Could not read hwdec-current: $e');
    }
  }

  /// Waits out mpv's decoder reinitialisation, then reports what it landed on.
  ///
  /// The property does not change on the same turn the option is set — the
  /// video chain is torn down and rebuilt first — so reading it immediately
  /// gives the previous answer. Polled because there is no event to await,
  /// and a second is far longer than a reinit takes.
  Future<void> _awaitDecoderSwitch() async {
    const step = Duration(milliseconds: 60);
    final before = _hwdec;

    for (var waited = Duration.zero;
        waited < const Duration(seconds: 1);
        waited += step) {
      await Future<void>.delayed(step);
      await refreshDecoder();
      if (_hwdec != before) return;
    }
  }

  /// Applies mpv options media_kit never sets.
  ///
  /// Both of these show up as errors in the mpv log and nowhere else, which is
  /// why they went unnoticed until the log was surfaced in the stats overlay.
  Future<void> _configureNative(Player player) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;

    try {
      // media_kit turns on `cache-on-disk` but never says *where*, so mpv
      // fails with "Failed to create file cache". Point it at the app's own
      // temporary directory, which is writable on every platform and is
      // cleaned up by the OS.
      final cacheDir = await getTemporaryDirectory();
      final mpvCache = Directory(p.join(cacheDir.path, 'mpv-cache'));
      await mpvCache.create(recursive: true);
      await platform.setProperty('cache-dir', mpvCache.path);

      // The fonts the app carries, where libass can read them. Before the
      // first file, because libass reads the folder when a subtitle track
      // is set up. On a desktop the system's own fonts stay reachable too.
      final fonts = await prepareSubtitleFontsDir();
      if (fonts != null) await platform.setProperty('sub-fonts-dir', fonts);

      // Unset by media_kit, so mpv falls back to its own default and can end
      // up attempting an interop that fails — on Windows the log shows
      // "dxva2-egl: Failed to create EGL surface".
      await applySettings(ref.read(playerSettingsProvider));
    } catch (e) {
      // Tuning is best-effort: playback works without it, and a failure here
      // must not stop a file from opening.
      debugPrint('Could not apply mpv tuning: $e');
    }
  }

  /// Pushes the user's preferences into libmpv.
  ///
  /// Called on open and again whenever the settings change, so a slider moved
  /// mid-playback takes effect without restarting the file.
  ///
  /// Subtitle styling reaches plain-text formats (SRT, WebVTT). ASS/SSA carry
  /// their own styling and libmpv honours that instead — deliberately, since
  /// overriding it would throw away the positioning and karaoke the file asks
  /// for.
  Future<void> applySettings(PlayerSettings settings) async {
    await _applyVolumeSettings(settings);

    final platform = _player?.platform;
    if (platform is! NativePlayer) return;

    try {
      await platform.setProperty(
        'hwdec',
        settings.hardwareDecoding.mpvValueOn(defaultTargetPlatform),
      );
      await platform.setProperty(
        'sub-font-size',
        '${settings.mpvSubtitleFontSize}',
      );
      await platform.setProperty('sub-color', settings.mpvSubtitleColour);
      // Plain-text subtitles only; an ASS file keeps the fonts it names.
      await platform.setProperty('sub-font', settings.subtitleFont);
      await platform.setProperty(
        'sub-back-color',
        settings.mpvSubtitleBackColour,
      );
      await platform.setProperty(
        'sub-delay',
        '${settings.subtitleDelay.inMilliseconds / 1000}',
      );
      // mpv takes both delays in seconds, and both accept a negative value —
      // audio ahead of the picture is as common as behind it.
      await platform.setProperty(
        'audio-delay',
        '${settings.audioDelay.inMilliseconds / 1000}',
      );
      // Empty means "decode everything here", which is the safe default: a
      // device with no receiver attached plays silence otherwise.
      await platform.setProperty('audio-spdif', settings.mpvSpdif);
      await platform.setProperty('volume-max', '${settings.volumeBoost}');
      await platform.setProperty('gapless-audio', settings.gapless.mpvValue);
      await platform.setProperty('replaygain', settings.replayGain.mpvValue);
    } catch (e) {
      // Best-effort: a property mpv does not know must not stop playback.
      debugPrint('Could not apply player settings: $e');
    }

    // Gapless off means no song prepared ahead; on again, one is.
    _queueChanged();

    // `hwdec` was just written, so whatever was last read about the decoder
    // may no longer be true. Here rather than only in [setHardwareDecoding]
    // because the Player settings page reaches this method directly, and a
    // change made there must not leave a stale reading behind it.
    unawaited(_awaitDecoderSwitch());
  }

  /// Picks the audio and subtitle tracks the user's language preference asks
  /// for, once per file.
  ///
  /// Public so the settings page can re-run it when the preference changes
  /// mid-film — the alternative is telling the user to reopen the file.
  ///
  /// True when it selected anything.
  Future<bool> applySmartSubtitles() async {
    final settings = ref.read(playerSettingsProvider);
    if (!settings.smartSubtitles) return false;

    final selection = smartSelection(
      audioTracks: state.audioTracks,
      subtitleTracks: state.subtitleTracks,
      activeAudio: state.activeAudio,
      preferred: settings.preferredLanguage,
    );
    if (selection.isEmpty) return false;

    final audio = selection.audio;
    if (audio != null) await setAudioTrack(audio);

    if (selection.subtitlesOff) {
      await setSubtitleTrack(null);
    } else if (selection.subtitle != null) {
      await setSubtitleTrack(selection.subtitle);
    }
    return true;
  }

  /// Reads the container's own chapter list out of libmpv.
  ///
  /// MKV and MP4 routinely embed chapters, so a local file is not
  /// chapterless — only *intro marking* needs a server. Read through the
  /// `chapter-list` properties because media_kit exposes no chapter API.
  Future<void> _loadContainerChapters(Duration duration) async {
    final platform = _player?.platform;
    // Web and any future backend without the mpv property interface simply
    // report no chapters rather than failing.
    if (platform is! NativePlayer) return;

    try {
      final rawCount = await platform.getProperty('chapter-list/count');
      final count = int.tryParse(rawCount.trim()) ?? 0;
      if (count <= 0) return;

      final starts = <Duration>[];
      final titles = <String>[];

      for (var i = 0; i < count; i++) {
        final rawTime = await platform.getProperty('chapter-list/$i/time');
        final seconds = double.tryParse(rawTime.trim()) ?? 0;
        starts.add(Duration(milliseconds: (seconds * 1000).round()));

        final title = (await platform.getProperty('chapter-list/$i/title')).trim();
        titles.add(title.isEmpty ? 'Chapter ${i + 1}' : title);
      }

      final chapters = <MediaChapter>[
        for (var i = 0; i < count; i++)
          MediaChapter(
            title: titles[i],
            start: starts[i],
            // A chapter runs until the next one begins.
            end: i + 1 < count ? starts[i + 1] : duration,
          ),
      ];

      state = state.copyWith(containerChapters: chapters);
    } catch (_) {
      // The property is absent on some demuxers; no chapters is a valid
      // answer, not an error worth surfacing to the user.
    }
  }

  /// Flattens a backend track into the label the design's pills show.
  MediaTrack _toTrack(dynamic t) {
    final String id = t.id as String;
    final String? title = t.title as String?;
    final String? language = t.language as String?;

    final kind = t is VideoTrack
        ? TrackKind.video
        : (t is AudioTrack ? TrackKind.audio : TrackKind.subtitle);

    return MediaTrack(
      id: id,
      kind: kind,
      label: _labelFor(id, title, language, t),
      language: language,
      isDefault: (t.isDefault as bool?) ?? false,
      codec: t.codec as String?,
    );
  }

  String _labelFor(String id, String? title, String? language, dynamic t) {
    if (id == 'no') return 'Off';
    if (id == 'auto') return 'Auto';

    // Prefer the embedded title, then language, then a codec summary — a
    // bare track number tells the user nothing.
    final parts = <String>[
      if (title != null && title.isNotEmpty) title
      else if (language != null && language.isNotEmpty) language.toUpperCase(),
    ];

    final codec = t.codec as String?;
    final channels = t.channels as String?;
    if (parts.isEmpty && codec != null) parts.add(codec.toUpperCase());
    if (channels != null && channels.isNotEmpty) parts.add(channels);

    return parts.isEmpty ? 'Track $id' : parts.join(' · ');
  }

  PlaybackStats _statsFrom(Player player, [Track? track]) {
    final ps = player.state;
    final audio = track?.audio ?? ps.track.audio;
    final video = track?.video ?? ps.track.video;

    return PlaybackStats(
      width: ps.width,
      height: ps.height,
      videoCodec: video.codec,
      videoDecoder: video.decoder,
      fps: video.fps,
      videoBitrate: video.bitrate,
      audioCodec: audio.codec,
      audioChannels: audio.channels,
      audioSampleRate: audio.samplerate,
      audioBitrate: ps.audioBitrate,
      hwdec: _hwdec,
    );
  }

  void _teardown() {
    unawaited(_teardownAsync());
  }

  /// Decides what to do with an error mpv logged: drop it once playback has
  /// moved on past it, else show it when [decoderErrorGrace] runs out.
  /// A position tick ([onTick]) also takes back a decoder error already on
  /// screen once playback is moving again.
  void _settleDecoderError({bool onTick = false}) {
    final outlived = playbackOutlived(at: _heldErrorAt, now: _lastPosition);
    if (onTick) {
      if (!outlived) return;
      if (_heldError != null) _forgetDecoderError();
      if (_errorFromDecoder && state.error != null) {
        _errorFromDecoder = false;
        state = state.copyWith(clearError: true);
      }
      return;
    }

    final message = _heldError;
    if (message == null || outlived) {
      _forgetDecoderError();
      return;
    }
    // Paused by hand, the position stands still whether or not the stream
    // is alive; the next tick after Play decides instead.
    if (_pausedByUser) return;
    _forgetDecoderError();
    _errorFromDecoder = true;
    state = state.copyWith(buffering: false, error: message);
  }

  void _forgetDecoderError() {
    _heldErrorTimer?.cancel();
    _heldErrorTimer = null;
    _heldError = null;
  }

  /// Tells a server that playback ended.
  ///
  /// Separate from the throttled progress write because it must happen once
  /// and exactly once: it is what ends the session, and a transcode left
  /// unclosed keeps ffmpeg running on the far end until the server gives up
  /// on it.
  Future<void> _reportStopped() async {
    final media = state.media;
    if (media == null) return;
    await _reportStoppedFor(media, state.position);
  }

  /// [_reportStopped] for a file that is no longer [PlaybackState.media]:
  /// the song mpv has just run on from.
  Future<void> _reportStoppedFor(PlayableMedia media, Duration position) async {
    final source = ref.read(mediaSourcesProvider)[media.ref.sourceId];
    if (source case final ProgressReporting reporter) {
      try {
        await reporter.reportStopped(media.ref.itemId, position: position);
      } finally {
        // After the report, so a detail screen asking again reads the
        // position this stop just wrote.
        ref.read(playbackStopsProvider.notifier).record(media.ref.itemId);
      }
    }
  }

  /// What the end of a file does, whoever noticed it: mpv, or [_silentEnd].
  ///
  /// Roll on to the next file in the folder, which is what the Player settings
  /// page calls "Auto-play next episode". Music rolls on regardless, and the
  /// last file simply stops.
  void _onFileEnded() {
    _silentEnd?.cancel();
    if (_endHandled) return;
    _endHandled = true;

    if (state.stopAfterCurrent) {
      // Done as asked; the next file is the user's to start.
      state = state.copyWith(stopAfterCurrent: false);
      return;
    }

    if (_gapless != null) {
      // mpv was handed the next song and moves on by itself. If it has not
      // within a few seconds the file failed to load, and a plain step does.
      final media = state.media;
      _gaplessFallback?.cancel();
      _gaplessFallback = Timer(const Duration(seconds: 3), () {
        if (!identical(state.media, media)) return;
        _gapless = null;
        unawaited(
          state.loop == LoopMode.all && !state.queue.hasNext
              ? _restartQueue()
              : playNext(),
        );
      });
      return;
    }

    if (state.queue.rollsOn(autoPlay: autoPlayNext)) {
      unawaited(playNext());
    } else if (state.loop == LoopMode.all && !state.queue.hasNext) {
      // The end of the folder with repeat-all on: back to the top. mpv never
      // saw the folder, so this is the one loop it cannot do itself.
      // `hasNext` guards it so the roll-on above still wins mid-folder.
      unawaited(_restartQueue());
    }
  }

  /// Arms [_silentEnd] while the position is near the end, from the latest
  /// tick, so it goes off only once ticks stop arriving.
  void _watchForSilentEnd() {
    _silentEnd?.cancel();
    if (_endHandled || state.completed || state.media == null) return;
    if (!endedSilently(
      position: state.position,
      duration: state.duration,
      pausedByUser: _pausedByUser,
    )) {
      return;
    }

    final media = state.media;
    _silentEnd = Timer(silentEndStall, () {
      // Still the same file, still not paused by hand, still not reported.
      if (!identical(state.media, media) || state.completed) return;
      if (!endedSilently(
        position: state.position,
        duration: state.duration,
        pausedByUser: _pausedByUser,
      )) {
        return;
      }
      debugPrint(
        'Ended without eof-reached at ${state.position} of ${state.duration}',
      );
      _onFileEnded();
    });
  }

  Future<void> _teardownAsync() async {
    _silentEnd?.cancel();
    _forgetDecoderError();
    _gaplessFallback?.cancel();
    _gaplessGeneration++;
    _gapless = null;
    _mpvIndex = 0;
    for (final sub in _subs) {
      await sub.cancel();
    }
    _subs.clear();
    await _deviceVolumeSub?.cancel();
    _deviceVolumeSub = null;

    final player = _player;
    _player = null;
    _videoController = null;
    _chaptersLoaded = false;
    _startingTracksApplied = false;
    _pendingServerSubtitle = null;

    if (player == null) return;

    // Stop before disposing. `dispose()` alone can leave the audio thread
    // running long enough to be heard after the screen is gone, and each step
    // is guarded so a failure in one still lets the next run — a leaked
    // decoder keeps playing forever.
    try {
      await player.stop();
    } catch (_) {
      // Already gone; disposing is still worth attempting.
    }
    try {
      await player.dispose();
    } catch (_) {
      // Nothing further we can do, and throwing out of teardown would take
      // the navigation pop down with it.
    }
  }
}
