import 'dart:async';

import 'package:flutter/material.dart';

/// Pinch in and out, and double-tap zoom, for a file page.
/// One finger still scrolls the document. Two fingers zoom around the fingers.
class FileZoom extends StatefulWidget {
  const FileZoom({
    super.key,
    required this.controller,
    required this.child,
    this.minScale = 1,
    this.maxScale = 5,
    this.freePan = false,
    this.onTap,
    this.onDoubleTap,
    this.holdScroll,
    this.releaseScroll,
  });

  final TransformationController controller;
  final Widget child;
  final double minScale;
  final double maxScale;

  /// A picture has no page list, so one finger pans after the user has zoomed in.
  final bool freePan;
  final VoidCallback? onTap;
  final void Function(Offset localPosition)? onDoubleTap;

  /// Keeps the page list from sliding while two fingers are down.
  final VoidCallback? holdScroll;
  final VoidCallback? releaseScroll;

  @override
  State<FileZoom> createState() => _FileZoomState();
}

enum _Touch { none, undecided, pan, pinch }

class _FileZoomState extends State<FileZoom> {
  final Map<int, Offset> _points = {};
  Size _viewport = Size.zero;
  _Touch _touch = _Touch.none;
  double _startScale = 1;
  double _startTx = 0;
  double _startTy = 0;
  Offset _startFocal = Offset.zero;
  double _startDist = 1;
  Timer? _singleTap;
  int _lastTapMs = 0;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
  }

  @override
  void didUpdateWidget(FileZoom oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
  }

  @override
  void dispose() {
    _singleTap?.cancel();
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  double get _scale => widget.controller.value.getMaxScaleOnAxis();

  void _remember() {
    final matrix = widget.controller.value;
    _startScale = matrix.getMaxScaleOnAxis();
    if (_startScale < 0.01) _startScale = 1;
    _startTx = matrix.storage[12];
    _startTy = matrix.storage[13];
  }

  void _down(PointerDownEvent event) {
    _points[event.pointer] = event.localPosition;
    if (_points.length >= 2) {
      _singleTap?.cancel();
      _touch = _Touch.pinch;
      _remember();
      final pair = _points.values.toList();
      _startFocal = (pair[0] + pair[1]) / 2;
      _startDist = (pair[0] - pair[1]).distance.clamp(1.0, double.infinity);
      widget.holdScroll?.call();
      return;
    }
    _touch = _Touch.undecided;
    _startFocal = event.localPosition;
    _remember();
  }

  void _move(PointerMoveEvent event) {
    if (!_points.containsKey(event.pointer)) return;
    _points[event.pointer] = event.localPosition;
    if (_points.length >= 2) {
      if (_touch != _Touch.pinch) {
        _touch = _Touch.pinch;
        _remember();
        final pair = _points.values.toList();
        _startFocal = (pair[0] + pair[1]) / 2;
        _startDist = (pair[0] - pair[1]).distance.clamp(1.0, double.infinity);
      }
      widget.holdScroll?.call();
      final pair = _points.values.toList();
      final dist = (pair[0] - pair[1]).distance;
      final focal = (pair[0] + pair[1]) / 2;
      final desired = (_startScale * dist / _startDist).clamp(widget.minScale, widget.maxScale);
      _place(desired, focal, panY: true);
      return;
    }
    if (_scale <= 1.01) return;
    final delta = event.localPosition - _startFocal;
    if (delta.distance < 8) return;
    if (!widget.freePan && delta.dx.abs() <= delta.dy.abs()) return;
    if (_touch != _Touch.pan) {
      _touch = _Touch.pan;
      _singleTap?.cancel();
      _startFocal = event.localPosition;
      _remember();
    }
    if (!widget.freePan) widget.holdScroll?.call();
    _place(_startScale, event.localPosition, panY: widget.freePan);
  }

  void _place(double scale, Offset focal, {required bool panY}) {
    final sceneX = (_startFocal.dx - _startTx) / _startScale;
    final sceneY = (_startFocal.dy - _startTy) / _startScale;
    var tx = focal.dx - sceneX * scale;
    var ty = panY ? focal.dy - sceneY * scale : _startTy;
    final width = _viewport.width;
    final height = _viewport.height;
    if (width > 0) tx = tx.clamp(width * (1 - scale), 0.0);
    if (height > 0) ty = ty.clamp(height * (1 - scale), 0.0);
    widget.controller.value = Matrix4.diagonal3Values(scale, scale, 1)..setTranslationRaw(tx, ty, 0);
  }

  void _up(PointerEvent event) {
    final touch = _touch;
    final pos = event.localPosition;
    _points.remove(event.pointer);
    if (_points.length < 2 && touch == _Touch.pinch) {
      widget.releaseScroll?.call();
      _touch = _points.isEmpty ? _Touch.none : _Touch.undecided;
    }
    if (_points.isNotEmpty) return;
    if (touch == _Touch.pan) widget.releaseScroll?.call();
    if (touch == _Touch.undecided) _considerTap(pos);
    _touch = _Touch.none;
  }

  void _considerTap(Offset position) {
    if ((position - _startFocal).distance > 18) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastTapMs < 300) {
      _singleTap?.cancel();
      _lastTapMs = 0;
      widget.onDoubleTap?.call(position);
      return;
    }
    _lastTapMs = now;
    _singleTap?.cancel();
    _singleTap = Timer(const Duration(milliseconds: 280), () {
      if (mounted) widget.onTap?.call();
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        _viewport = constraints.biggest;
        final matrix = widget.controller.value;
        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _down,
          onPointerMove: _move,
          onPointerUp: _up,
          onPointerCancel: _up,
          child: ClipRect(
            child: Transform(
              alignment: Alignment.topLeft,
              transform: matrix,
              child: widget.child,
            ),
          ),
        );
      },
    );
  }
}
