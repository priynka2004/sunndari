import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:share_plus/share_plus.dart';
import '../services/deep_link_service.dart';
import 'app_feedback.dart';
import 'app_session.dart';
import 'artist_extra_details.dart';
import 'service_locator.dart';

Rect shareOrigin(BuildContext context) {
  final box = context.findRenderObject() as RenderBox?;
  if (box != null && box.hasSize && !box.size.isEmpty) {
    return box.localToGlobal(Offset.zero) & box.size;
  }
  final s = MediaQuery.sizeOf(context);
  return Rect.fromCenter(center: Offset(s.width / 2, s.height / 2), width: 2, height: 2);
}

Future<void> shareArtistProfile(BuildContext context) async {
  try {
    final extra = await ArtistExtraDetails.load();
    String? city;
    try {
      // API call: artistService.getProfile → GET /artists/profile/get/
      city = (await ServiceLocator.artistService.getProfile()).city;
    } catch (_) {}

    final services = <String>[];
    try {
      // API call: artistService.getAllServices → GET /artists/services/get_all/
      final mine = await ServiceLocator.artistService.getAllServices();
      final rows = mine is List ? mine : (mine is Map && mine['data'] is List ? mine['data'] as List : const []);
      for (final r in rows) {
        if (r is Map) {
          final n = (r['subCategoryName'] ?? r['name'] ?? '').toString().trim();
          if (n.isNotEmpty) services.add(n);
        }
      }
    } catch (_) {}

    final name = [extra.professionalName, extra.displayName, AppSession.instance.name]
        .map((e) => (e ?? '').trim())
        .firstWhere((e) => e.isNotEmpty, orElse: () => 'A Sunndari Artist');

    final String? link = await DeepLinkService.myProfileShareUrl();

    final b = StringBuffer('Book $name On Sunndari');
    if (city != null && city.trim().isNotEmpty) b.write(' — makeup artist in ${city.trim()}');
    b.write('.');
    if (services.isNotEmpty) b.write('\nServices: ${services.take(6).join(', ')}');
    if (link != null) b.write('\n$link');
    if (!context.mounted) return;
    await SharePlus.instance.share(ShareParams(text: b.toString(), sharePositionOrigin: shareOrigin(context)));
  } catch (e) {
    if (context.mounted) AppFeedback.showError(context, e);
  }
}

Future<String> captionWithProfileLink(String caption) async {
  final link = await DeepLinkService.myProfileShareUrl();
  if (link == null || caption.contains(link)) return caption;
  return '${caption.trimRight()}\n\nBook me here: $link';
}
