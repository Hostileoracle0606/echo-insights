import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../../audio/clip_player.dart';

/// The introduction's panes, in order. Times are seconds into the narration
/// (assets/audio/lumen_introduction.m4a), which the film follows exactly.
enum Pane {
  open(0, 0),
  start(7.22, 9.3),
  words(9.9, 18.34),
  jumble(18.94, 24.11),
  minute(24.71, 30.9),
  company(31.5, 37.64),
  finish(38.24, 43.07),
  remember(43.67, 53.54),
  comeBack(54.14, 67.27),
  forget(67.87, 81.35),
  begin(81.95, 84.55);

  const Pane(this.from, this.rest);

  /// When it appears, and where it is complete and waits.
  final double from;
  final double rest;

  double get end => this == begin ? filmEnd : Pane.values[index + 1].from;
}

const filmEnd = 84.55;
const _asset = 'assets/audio/lumen_introduction.m4a';

double clamp01(double x) => x < 0 ? 0 : (x > 1 ? 1 : x);
double easeOut(double x) => 1 - math.pow(1 - clamp01(x), 3).toDouble();
double glide(double x) {
  final t = clamp01(x);
  return t * t * (3 - 2 * t);
}

enum _Mode { still, film, settle, seek, drag, fling }

/// Where the introduction is, and what moves it: the film with Lumen's voice,
/// or a thumb. Letting go, the pane being looked at finishes and waits.
class FilmController extends ChangeNotifier {
  FilmController({required TickerProvider vsync, required this.clip}) {
    _ticker = vsync.createTicker(_tick);
  }

  final ClipPlayer clip;
  late final Ticker _ticker;

  /// Pane by pane instead of moving: Reduce Motion or VoiceOver is on.
  bool calm = false;

  /// A second of film for every 60 points of thumb.
  static const pointsPerSecond = 60.0;

  double _pos = 0;
  double _shown = 0;
  double _goal = 0;
  double _from = 0;
  double _progress = 0;
  double _lag = 0;
  double _captions = 1;
  int _direction = 1;
  _Mode _mode = _Mode.still;
  Duration? _last;
  Simulation? _fling;
  double _flingTime = 0;
  Timer? _rest;
  Timer? _sync;
  int _take = 0;
  bool _sound = true;
  bool _audible = false;
  bool _asked = false;
  bool _voiced = false;
  bool _disposed = false;

  /// The time on screen; follows [_pos] a breath behind.
  double get time => _shown;
  bool get playing => _mode == _Mode.film;
  bool get sound => _sound;

  /// How much of the written answers shows: none while they are being said.
  double get captions => _captions;

  Pane get pane => Pane.values.lastWhere((p) => _pos + .01 >= p.from);

  void _set(_Mode mode) {
    _mode = mode;
    if (mode == _Mode.still && _shown == _pos && _captions == _captionGoal) {
      notifyListeners();
      return;
    }
    if (!_ticker.isActive) {
      _last = null;
      _ticker.start();
    }
    notifyListeners();
  }

  void play() {
    _rest?.cancel();
    if (_pos >= filmEnd - .05) _pos = _shown = Pane.start.from;
    if (calm) {
      final next = Pane.values.where((p) => p.rest > _pos + .05);
      jump(next.isEmpty ? filmEnd : next.first.rest);
      return;
    }
    _voiced = true;
    _set(_Mode.film);
    unawaited(_speak());
  }

  void hold() {
    _rest?.cancel();
    _hush();
    _set(_Mode.still);
  }

  void toggle() => playing ? hold() : play();

  void toggleSound() {
    _sound = !_sound;
    if (!_sound) {
      _hush();
    } else if (playing) {
      unawaited(_speak());
    }
    _set(_mode);
  }

  /// Straight there, with nothing in between.
  void jump(double t) {
    _hush();
    _pos = _shown = t;
    _captions = 1;
    _voiced = false;
    _mode = _Mode.still;
    notifyListeners();
  }

  /// Winds there quickly.
  void seek(double t) {
    _rest?.cancel();
    _hush();
    if (calm) return jump(t);
    _voiced = false;
    _from = _pos;
    _goal = t;
    _progress = 0;
    _set(_Mode.seek);
  }

  /// Plays there without the voice.
  void settle(double t) {
    _hush();
    if (calm) return jump(t);
    _voiced = false;
    _goal = t;
    _set(_Mode.settle);
  }

  void back() {
    final i = pane.index;
    seek(Pane.values[math.max(0, i - 1)].rest);
  }

  void skip() {
    jump(calm ? filmEnd : Pane.begin.from);
    if (!calm) settle(filmEnd);
  }

  void dragStart() {
    _rest?.cancel();
    _hush();
    _voiced = false;
    _set(_Mode.drag);
  }

  void dragBy(double points) {
    if (points.abs() > .1) _direction = points > 0 ? 1 : -1;
    _pos = (_pos + points / pointsPerSecond).clamp(0.0, filmEnd);
  }

  void dragEnd(double pointsPerSec) {
    if (calm) {
      // A swipe turns the page.
      if (pointsPerSec.abs() < 80) return jump(pane.rest);
      final i = pane.index + (pointsPerSec > 0 ? 1 : -1);
      return jump(Pane.values[i.clamp(0, Pane.values.length - 1)].rest);
    }
    if (pointsPerSec.abs() > 60) {
      _direction = pointsPerSec > 0 ? 1 : -1;
      _fling = FrictionSimulation(.02, _pos, pointsPerSec / pointsPerSecond);
      _flingTime = 0;
      _set(_Mode.fling);
    } else {
      _settleSoon();
    }
  }

  void _settleSoon() {
    _set(_Mode.drag);
    _rest?.cancel();
    _rest = Timer(const Duration(milliseconds: 260), () {
      final now = pane;
      if ((_pos - now.rest).abs() < .03) {
        _set(_Mode.still);
      } else if (_pos < now.rest) {
        settle(now.rest);
      } else if (_direction > 0 && now != Pane.begin) {
        settle(Pane.values[now.index + 1].rest);
      } else {
        seek(now.rest);
      }
    });
  }

  /// Starts the voice where the film is. The film waits for nothing: without
  /// sound it plays on, with the words written out.
  Future<void> _speak() async {
    final take = ++_take;
    if (!_sound || calm) return;
    _asked = true;
    final started = await clip.play(_asset, at: _pos, narration: true);
    if (take != _take || _disposed) return;
    _audible = started;
    _lag = 0;
    _sync?.cancel();
    if (!started) return;
    _sync = Timer.periodic(const Duration(milliseconds: 250), (_) async {
      final heard = await clip.position();
      if (take != _take || _disposed || _mode != _Mode.film) return;
      if (heard == null) {
        // Ended, interrupted, or turned right down.
        _audible = false;
        return;
      }
      _audible = true;
      final lag = heard - _pos;
      if (lag.abs() > .35) {
        _pos = math.min(heard, filmEnd - .01);
        _lag = 0;
      } else {
        _lag = lag;
      }
    });
  }

  void _hush() {
    _take++;
    _sync?.cancel();
    if (_asked) unawaited(clip.stop());
    _asked = _audible = false;
    _lag = 0;
  }

  double get _captionGoal => _voiced && _sound && _audible && !calm ? 0 : 1;

  void _tick(Duration now) {
    final dt = _last == null
        ? .016
        : math.min(.05, (now - _last!).inMicroseconds / 1e6);
    _last = now;
    switch (_mode) {
      case _Mode.film:
        final catchUp = _lag * .08;
        _lag -= catchUp;
        _pos = math.min(filmEnd, _pos + math.max(0, dt + catchUp));
        if (_pos >= filmEnd) {
          _hush();
          _mode = _Mode.still;
        }
      case _Mode.settle:
        _pos = math.min(_goal, _pos + dt);
        if (_pos >= _goal) _mode = _Mode.still;
      case _Mode.seek:
        _progress = math.min(1, _progress + dt / .7);
        _pos = _from + (_goal - _from) * glide(_progress);
        if (_progress >= 1) _mode = _Mode.still;
      case _Mode.fling:
        _flingTime += dt;
        final x = _fling!.x(_flingTime);
        _pos = x.clamp(0.0, filmEnd);
        if (_fling!.dx(_flingTime).abs() < .4 || x != _pos) _settleSoon();
      case _Mode.drag || _Mode.still:
    }
    final goal = _captionGoal;
    _captions += (goal - _captions).clamp(-dt / .4, dt / .4).toDouble();
    final gap = _pos - _shown;
    _shown = calm || gap.abs() < .004
        ? _pos
        : _shown + gap * (1 - math.exp(-dt * 12));
    if (_mode == _Mode.still && _shown == _pos && _captions == goal) {
      _ticker.stop();
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _rest?.cancel();
    _hush();
    _ticker.dispose();
    super.dispose();
  }
}

/// Hands the film's time to the panes.
class FilmScope extends InheritedNotifier<FilmController> {
  const FilmScope({
    super.key,
    required FilmController film,
    required super.child,
  }) : super(notifier: film);

  /// The film, rebuilding the caller as it moves.
  static FilmController of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<FilmScope>()!.notifier!;
}
