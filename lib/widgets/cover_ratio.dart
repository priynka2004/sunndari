import 'package:flutter/material.dart';

/// Gives a banner the same shape as the artist's cover photo, so the photo fits
/// without side bars or cropping. Very tall or very wide photos are limited.
class CoverRatio extends StatefulWidget {
  final ImageProvider? image;
  final Widget Function(double ratio) builder;
  const CoverRatio({super.key, required this.image, required this.builder});

  @override
  State<CoverRatio> createState() => _CoverRatioState();
}

class _CoverRatioState extends State<CoverRatio> {
  double _ratio = 2;
  ImageStream? _stream;
  late final ImageStreamListener _listener = ImageStreamListener(
    (info, _) {
      final r = (info.image.width / info.image.height).clamp(1.5, 2.8).toDouble();
      info.dispose();
      if (mounted && r != _ratio) setState(() => _ratio = r);
    },
    onError: (_, __) {},
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _listen();
  }

  @override
  void didUpdateWidget(CoverRatio old) {
    super.didUpdateWidget(old);
    if (old.image != widget.image) _listen();
  }

  void _listen() {
    final next = widget.image?.resolve(createLocalImageConfiguration(context));
    if (next?.key == _stream?.key) return;
    _stream?.removeListener(_listener);
    _stream = next;
    _stream?.addListener(_listener);
  }

  @override
  void dispose() {
    _stream?.removeListener(_listener);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(_ratio);
}
