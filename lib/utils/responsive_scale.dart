// FILE: utils/responsive_scale.dart
// Keeps the whole app in proportion on every phone.
//
// The screens are designed for a ~390 dp wide phone. This wrapper scales the whole UI by
// (screen width ÷ 390) in BOTH directions, so:
//   • big phones (Pro Max, large Androids)  → UI grows a little, nothing looks tiny
//   • small phones (320–360 dp)             → UI shrinks a little, nothing looks huge or overflows
//   • tablets                               → capped, so the UI never becomes giant
// The system "font size" setting is also limited, so one user's huge/tiny text setting cannot break the layout.

import 'package:flutter/widgets.dart';

/// Design width the screens were built for (dp).
const double kDesignWidth = 390;

/// Smallest / largest scale allowed.
const double kMinUiScale = 0.88;
const double kMaxUiScale = 1.10;

/// System font-size setting limits (1.0 = normal).
const double kMinTextScale = 0.90;
const double kMaxTextScale = 1.15;

/// Wrap the app's `MaterialApp.builder` child with this.
class ResponsiveScale extends StatelessWidget {
  final Widget child;
  const ResponsiveScale({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final clampedText = mq.textScaler.clamp(
      minScaleFactor: kMinTextScale,
      maxScaleFactor: kMaxTextScale,
    );

    final width = mq.size.shortestSide; // phones in portrait; tablets are capped by kMaxUiScale
    final scale = (width / kDesignWidth).clamp(kMinUiScale, kMaxUiScale).toDouble();

    // Already close to the design width: leave the layout alone (only limit the font size).
    if ((scale - 1.0).abs() <= 0.02) {
      return MediaQuery(data: mq.copyWith(textScaler: clampedText), child: child);
    }

    final logical = Size(mq.size.width / scale, mq.size.height / scale);
    return MediaQuery(
      data: mq.copyWith(
        size: logical,
        textScaler: clampedText,
        padding: mq.padding / scale,
        viewPadding: mq.viewPadding / scale,
        viewInsets: mq.viewInsets / scale,
        systemGestureInsets: mq.systemGestureInsets / scale,
      ),
      child: ClipRect(
        child: OverflowBox(
          alignment: Alignment.topLeft,
          minWidth: logical.width,
          maxWidth: logical.width,
          minHeight: logical.height,
          maxHeight: logical.height,
          child: Transform.scale(
            scale: scale,
            alignment: Alignment.topLeft,
            child: SizedBox(width: logical.width, height: logical.height, child: child),
          ),
        ),
      ),
    );
  }
}