// FILE: utils/booking_pin.dart
// Carries the customer's exact map pin WITH the booking, so the artist's "Get Directions" always goes to the pinned spot,
// even if the server does not send the address coordinates to the artist.
//
// How: the customer app appends a tiny marker "[[pin:26.846712,80.912345]]" to the booking notes when the booking is
// created. Both apps remove the marker again when they read the notes, so nobody ever sees it. The artist app only uses it
// when the booking's address came without coordinates (a pin sent by the server always wins).
class BookingPin {
  static final RegExp _marker = RegExp(r'\s*\[\[pin:(-?[0-9]{1,3}(?:\.[0-9]+)?),(-?[0-9]{1,3}(?:\.[0-9]+)?)\]\]');

  /// Returns [notes] with the pin marker added (replacing an older one). No valid coordinates -> [notes] unchanged.
  static String? attach(String? notes, double? lat, double? lng) {
    if (lat == null || lng == null || (lat == 0 && lng == 0)) return notes;
    if (lat.abs() > 90 || lng.abs() > 180) return notes;
    final base = (strip(notes) ?? '').trim();
    final tag = '[[pin:${lat.toStringAsFixed(6)},${lng.toStringAsFixed(6)}]]';
    return base.isEmpty ? tag : '$base\n$tag';
  }

  /// [lat, lng] from the marker, or null.
  static List<double>? read(String? notes) {
    if (notes == null) return null;
    final m = _marker.firstMatch(notes);
    if (m == null) return null;
    final lat = double.tryParse(m.group(1)!);
    final lng = double.tryParse(m.group(2)!);
    if (lat == null || lng == null || (lat == 0 && lng == 0)) return null;
    return [lat, lng];
  }

  /// [notes] without the marker; null when nothing else is left.
  static String? strip(String? notes) {
    if (notes == null) return null;
    final out = notes.replaceAll(_marker, '').trim();
    return out.isEmpty ? null : out;
  }
}
