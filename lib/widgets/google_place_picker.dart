// FILE: widgets/google_place_picker.dart
// WIDGET: Google Location address picker (bottom sheet).
//
// The artist / customer searches an address (Google Places) or taps "Use My Current Location" and gets back a
// [PickedPlace] with the address parts AND the exact latitude / longitude, so the right location is saved.
//
// Usage:
//   final place = await showGooglePlacePicker(context, title: 'Search Your Salon / Studio');
//   if (place != null) { ...place.line1, place.area, place.city, place.pincode, place.lat, place.lng... }
//
// APIs (Google, key from GooglePlacesConfig):
//   Places API (New): POST places.googleapis.com/v1/places:autocomplete  +  GET places.googleapis.com/v1/places/{id}
//   (or the legacy maps.googleapis.com/maps/api/place/autocomplete + details when useNewPlacesApi is false)
//   GET maps.googleapis.com/maps/api/geocode/json   (reverse geocode for "current location")
// This file is self-contained so the same widget can be copied into the Customer app.

import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;
import '../theme/tokens.dart';
import '../utils/api_logger.dart';
import '../utils/google_places_config.dart';

/// One address chosen on Google Maps.
class PickedPlace {
  final String placeId;
  final String formattedAddress;
  final String name; // building / business name when Google has one
  final String line1; // house no. / building / street
  final String area; // sub-locality
  final String city;
  final String state;
  final String pincode;
  final double lat;
  final double lng;

  const PickedPlace({
    required this.placeId,
    required this.formattedAddress,
    required this.name,
    required this.line1,
    required this.area,
    required this.city,
    required this.state,
    required this.pincode,
    required this.lat,
    required this.lng,
  });

  /// "house / street, area" — the address line the backend stores.
  String get addressLine {
    final parts = <String>[];
    for (final p in [line1, area]) {
      final t = p.trim();
      if (t.isEmpty) continue;
      if (parts.any((e) => e.toLowerCase().contains(t.toLowerCase()))) continue;
      parts.add(t);
    }
    if (parts.isEmpty) return formattedAddress;
    return parts.join(', ');
  }
}

/// Opens the picker. Returns null if the person closes it without choosing.
/// The typed-address search sheet (opened from the map picker's search box).
Future<PickedPlace?> showGooglePlaceSearchSheet(BuildContext context, {String title = 'Search Address'}) {
  return showModalBottomSheet<PickedPlace>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _PlacePickerSheet(title: title),
  );
}

class _Prediction {
  final String placeId;
  final String main;
  final String secondary;
  const _Prediction(this.placeId, this.main, this.secondary);
}

class _PlacePickerSheet extends StatefulWidget {
  final String title;
  const _PlacePickerSheet({required this.title});

  @override
  State<_PlacePickerSheet> createState() => _PlacePickerSheetState();
}

class _PlacePickerSheetState extends State<_PlacePickerSheet> {
  final TextEditingController _ctrl = TextEditingController();
  Timer? _debounce;
  List<_Prediction> _results = [];
  bool _loading = false;
  bool _picking = false;
  bool _detecting = false;
  String? _message;
  final String _session = DateTime.now().microsecondsSinceEpoch.toString();

  @override
  void dispose() {
    _debounce?.cancel();
    _ctrl.dispose();
    super.dispose();
  }

  void _onChanged(String v) {
    _debounce?.cancel();
    final q = v.trim();
    if (q.length < 3) {
      setState(() {
        _results = [];
        _message = null;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 400), () => _search(q));
  }

  Future<void> _search(String q) async {
    setState(() {
      _loading = true;
      _message = null;
    });
    try {
      if (!GooglePlacesConfig.isSet) throw Exception('REQUEST_DENIED'); // no key pasted yet
      final list = GooglePlacesConfig.useNewPlacesApi ? await _searchNew(q) : await _searchLegacy(q);
      if (!mounted || q != _ctrl.text.trim()) return;
      setState(() {
        _results = list;
        _message = list.isEmpty ? 'No Address Found. Try A Nearby Landmark Or Area.' : null;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _message = '$e'.contains('REQUEST_DENIED')
            ? 'Google Maps Search Is Not Set Up Yet (API Key). Please Contact Support.'
            : 'Could Not Search Right Now. Please Check Your Internet And Try Again.');
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }


  // ───────────── Places API (New) ─────────────

  bool _isDenied(int code, Map err) =>
      code == 401 || code == 403 || '${err['message'] ?? ''}'.toLowerCase().contains('api key');

  /// POST https://places.googleapis.com/v1/places:autocomplete
  Future<List<_Prediction>> _searchNew(String q) async {
    final r = await ApiLog.post(
      Uri.parse('https://places.googleapis.com/v1/places:autocomplete'),
      headers: {'Content-Type': 'application/json', 'X-Goog-Api-Key': GooglePlacesConfig.apiKey},
      body: jsonEncode({'input': q, 'includedRegionCodes': ['in'], 'sessionToken': _session}),
      tag: 'HTTP/places-address',
    );
    final data = jsonDecode(r.body);
    if (r.statusCode != 200) {
      final err = data is Map && data['error'] is Map ? data['error'] as Map : const {};
      ApiLog.info('Places', 'address autocomplete (new) ${r.statusCode} ${err['status'] ?? ''} ${err['message'] ?? ''}');
      throw Exception(_isDenied(r.statusCode, err) ? 'REQUEST_DENIED' : 'HTTP ${r.statusCode}');
    }
    String t(dynamic o) => o is Map ? (o['text'] ?? '').toString() : '';
    final suggestions = data is Map ? (data['suggestions'] as List? ?? const []) : const [];
    return suggestions
        .whereType<Map>()
        .map((s) {
          final p = s['placePrediction'];
          if (p is! Map) return null;
          final sf = p['structuredFormat'] is Map ? p['structuredFormat'] as Map : const {};
          final main = t(sf['mainText']).isNotEmpty ? t(sf['mainText']) : t(p['text']);
          return _Prediction((p['placeId'] ?? '').toString(), main, t(sf['secondaryText']));
        })
        .whereType<_Prediction>()
        .where((p) => p.placeId.isNotEmpty && p.main.isNotEmpty)
        .toList();
  }

  /// GET https://places.googleapis.com/v1/places/{placeId} — converted to the shape [_parse] already understands.
  Future<PickedPlace?> _detailsNew(_Prediction p) async {
    final r = await ApiLog.get(
      Uri.parse('https://places.googleapis.com/v1/places/${Uri.encodeComponent(p.placeId)}'
          '?languageCode=en&sessionToken=$_session'),
      headers: {
        'X-Goog-Api-Key': GooglePlacesConfig.apiKey,
        'X-Goog-FieldMask': 'id,displayName,formattedAddress,location,addressComponents',
      },
      tag: 'HTTP/places-details',
    );
    final d = jsonDecode(r.body);
    if (r.statusCode != 200 || d is! Map) throw Exception('HTTP ${r.statusCode}');
    final loc = d['location'] is Map ? d['location'] as Map : const {};
    final comps = (d['addressComponents'] as List? ?? const [])
        .whereType<Map>()
        .map((c) => <String, dynamic>{'long_name': c['longText'], 'short_name': c['shortText'], 'types': c['types'] ?? const []})
        .toList();
    return _parse(<String, dynamic>{
      'name': d['displayName'] is Map ? (d['displayName'] as Map)['text'] : '',
      'formatted_address': d['formattedAddress'] ?? '',
      'place_id': d['id'] ?? p.placeId,
      'geometry': {'location': {'lat': loc['latitude'], 'lng': loc['longitude']}},
      'address_components': comps,
    }, placeId: p.placeId);
  }

  // ───────────── Legacy Places API (only for Google projects created before 1 March 2025) ─────────────

  Future<List<_Prediction>> _searchLegacy(String q) async {
    final url = Uri.parse(
      'https://maps.googleapis.com/maps/api/place/autocomplete/json'
      '?input=${Uri.encodeQueryComponent(q)}'
      '&components=country:in'
      '&sessiontoken=$_session'
      '&key=${GooglePlacesConfig.apiKey}',
    );
    final r = await ApiLog.get(url, tag: 'HTTP/places-address');
    if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
    final data = jsonDecode(r.body) as Map<String, dynamic>;
    final status = (data['status'] ?? '').toString();
    if (status != 'OK' && status != 'ZERO_RESULTS') {
      ApiLog.info('Places', 'address autocomplete status=$status ${data['error_message'] ?? ''}');
      throw Exception(status);
    }
    return (data['predictions'] as List? ?? []).whereType<Map>().map((p) {
      final sf = p['structured_formatting'] is Map ? p['structured_formatting'] as Map : const {};
      return _Prediction(
        (p['place_id'] ?? '').toString(),
        (sf['main_text'] ?? p['description'] ?? '').toString(),
        (sf['secondary_text'] ?? '').toString(),
      );
    }).where((p) => p.placeId.isNotEmpty && p.main.isNotEmpty).toList();
  }

  Future<PickedPlace?> _detailsLegacy(_Prediction p) async {
    final url = Uri.parse(
      'https://maps.googleapis.com/maps/api/place/details/json'
      '?place_id=${Uri.encodeQueryComponent(p.placeId)}'
      '&fields=place_id,name,formatted_address,geometry,address_component'
      '&sessiontoken=$_session'
      '&key=${GooglePlacesConfig.apiKey}',
    );
    final r = await ApiLog.get(url, tag: 'HTTP/places-details');
    final data = jsonDecode(r.body) as Map<String, dynamic>;
    if (data['status'] != 'OK' || data['result'] is! Map) throw Exception('${data['status']}');
    return _parse(Map<String, dynamic>.from(data['result'] as Map), placeId: p.placeId);
  }

  /// Parses Google address_components into a [PickedPlace].
  PickedPlace? _parse(Map<String, dynamic> result, {String placeId = ''}) {
    final loc = (result['geometry'] is Map && (result['geometry'] as Map)['location'] is Map)
        ? (result['geometry'] as Map)['location'] as Map
        : null;
    final lat = (loc?['lat'] as num?)?.toDouble();
    final lng = (loc?['lng'] as num?)?.toDouble();
    if (lat == null || lng == null) return null;

    String pick(List<String> types, {bool short = false}) {
      for (final c in (result['address_components'] as List? ?? []).whereType<Map>()) {
        final t = (c['types'] as List? ?? []).map((e) => '$e').toList();
        if (types.any(t.contains)) return ((short ? c['short_name'] : c['long_name']) ?? '').toString();
      }
      return '';
    }

    final streetNo = pick(['street_number']);
    final premise = pick(['premise', 'subpremise']);
    final route = pick(['route']);
    final neighbourhood = pick(['neighborhood']);
    final sub1 = pick(['sublocality_level_1', 'sublocality']);
    final sub2 = pick(['sublocality_level_2']);
    final city = pick(['locality']).isNotEmpty
        ? pick(['locality'])
        : (pick(['administrative_area_level_2']).isNotEmpty ? pick(['administrative_area_level_2']) : pick(['administrative_area_level_3']));
    final name = (result['name'] ?? '').toString();
    final formatted = (result['formatted_address'] ?? '').toString();

    final sub3 = pick(['sublocality_level_3']);
    // Keep EVERY local part of the address (block, colony / nagar, neighbourhood): "Block C, Rajajipuram".
    // Before, only one of them was kept, so the colony name (Rajajipuram) was dropped from the saved address and the
    // artist's navigation / geocoding picked a different "C Block" in another part of the city.
    final seen = <String>{};
    final area = [sub3, sub2, sub1, neighbourhood]
        .where((e) => e.trim().isNotEmpty && seen.add(e.trim().toLowerCase()))
        .join(', ');
    final line1 = [
      [streetNo, premise].where((e) => e.isNotEmpty).join(' '),
      route,
    ].where((e) => e.trim().isNotEmpty).join(', ');

    final stateName = pick(['administrative_area_level_1']);
    final pin = pick(['postal_code']);
    final local = _localAddressParts(formatted, city: city, state: stateName, pincode: pin);
    var firstLine = line1.isNotEmpty ? line1 : (name != formatted ? name : '');
    if (firstLine.isEmpty && local.isNotEmpty) firstLine = local.first;
    // Line 2 = every local part Google shows that Line 1 does not already contain (block, colony, landmark...).
    final fl = firstLine.toLowerCase();
    final extra = local.where((p) => !fl.contains(p.toLowerCase())).toList();
    final secondLine = extra.isNotEmpty ? extra.join(', ') : area;

    return PickedPlace(
      placeId: placeId.isNotEmpty ? placeId : (result['place_id'] ?? '').toString(),
      formattedAddress: formatted,
      name: name == formatted ? '' : name,
      line1: firstLine,
      area: secondLine,
      city: city,
      state: stateName,
      pincode: pin,
      lat: lat,
      lng: lng,
    );
  }

  Future<void> _choose(_Prediction p) async {
    if (_picking) return;
    setState(() {
      _picking = true;
      _message = null;
    });
    try {
      final place = GooglePlacesConfig.useNewPlacesApi ? await _detailsNew(p) : await _detailsLegacy(p);
      if (place == null) throw Exception('No coordinates');
      if (mounted) Navigator.of(context).pop(place);
    } catch (_) {
      if (mounted) {
        setState(() {
          _picking = false;
          _message = 'Could Not Read This Address. Please Choose Another Result.';
        });
      }
    }
  }

  Future<void> _useCurrentLocation() async {
    setState(() {
      _detecting = true;
      _message = null;
    });
    try {
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied || permission == LocationPermission.deniedForever) {
        setState(() => _message = 'Location Permission Denied — Please Search Your Address Instead.');
        return;
      }
      if (!await Geolocator.isLocationServiceEnabled()) {
        setState(() => _message = 'Please Turn On Location Services And Try Again.');
        return;
      }
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
      );
      if (!GooglePlacesConfig.isSet) throw Exception('REQUEST_DENIED');
      final url = Uri.parse(
        'https://maps.googleapis.com/maps/api/geocode/json'
        '?latlng=${pos.latitude},${pos.longitude}&key=${GooglePlacesConfig.apiKey}',
      );
      final r = await ApiLog.get(url, tag: 'HTTP/reverse-geocode-google');
      final data = jsonDecode(r.body) as Map<String, dynamic>;
      final list = (data['results'] as List? ?? []).whereType<Map>().toList();
      if (data['status'] != 'OK' || list.isEmpty) {
        // Google's own reason (REQUEST_DENIED = key missing / API not enabled / key restricted; OVER_QUERY_LIMIT = billing).
        throw Exception('${data['status']}${data['error_message'] != null ? ': ${data['error_message']}' : ''}');
      }
      // Google returns several results for one point, from most to least specific in no fixed order.
      // Prefer a real house / street address; fall back to the first result.
      Map pickBest() {
        const good = ['street_address', 'premise', 'subpremise', 'establishment', 'point_of_interest'];
        for (final r in list) {
          final types = (r['types'] as List? ?? []).map((e) => '$e').toList();
          if (good.any(types.contains)) return r;
        }
        return list.first;
      }

      final res = Map<String, dynamic>.from(pickBest());
      res['geometry'] = {
        'location': {'lat': pos.latitude, 'lng': pos.longitude}, // the exact spot, not the street centre
      };
      final place = _parse(res);
      if (place == null) throw Exception('parse');
      if (mounted) Navigator.of(context).pop(place);
    } catch (_) {
      if (mounted) setState(() => _message = 'Could Not Detect Your Location — Please Search Your Address Instead.');
    } finally {
      if (mounted) setState(() => _detecting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return Padding(
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: Container(
        height: media.size.height * 0.88,
        decoration: const BoxDecoration(
          color: AiraColors.bg,
          borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
        ),
        child: Column(
          children: [
            const SizedBox(height: 10),
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(color: AiraColors.hair, borderRadius: BorderRadius.circular(2)),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 12, 10),
              child: Row(
                children: [
                  Expanded(child: Text(widget.title, style: AiraText.serif(fontSize: 18, fontWeight: FontWeight.w600))),
                  IconButton(
                    icon: const Icon(Icons.close, size: 20, color: AiraColors.charcoal),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Container(
                decoration: BoxDecoration(
                  color: AiraColors.card,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AiraColors.hair),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: TextField(
                  controller: _ctrl,
                  autofocus: true,
                  textInputAction: TextInputAction.search,
                  style: AiraText.sans(fontSize: 15),
                  decoration: InputDecoration(
                    border: InputBorder.none,
                    hintText: 'Search House, Street, Area Or Landmark…',
                    hintStyle: AiraText.sans(fontSize: 14, color: AiraColors.charcoalSoft),
                    icon: const Icon(Icons.search, size: 20, color: AiraColors.charcoalSoft),
                    suffixIcon: (_loading || _picking)
                        ? const Padding(
                            padding: EdgeInsets.all(14),
                            child: SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2, color: AiraColors.rose),
                            ),
                          )
                        : null,
                  ),
                  onChanged: _onChanged,
                ),
              ),
            ),
            ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 20),
              leading: _detecting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: AiraColors.rose),
                    )
                  : const Icon(Icons.my_location_rounded, size: 20, color: AiraColors.roseDeep),
              title: Text('Use My Current Location',
                  style: AiraText.sans(fontSize: 14, fontWeight: FontWeight.w600, color: AiraColors.roseDeep)),
              onTap: (_detecting || _picking) ? null : _useCurrentLocation,
            ),
            const Divider(height: 1, color: AiraColors.hair),
            if (_message != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 14, 20, 4),
                child: Text(_message!, style: AiraText.sans(fontSize: 12.5, color: AiraColors.charcoalSoft, height: 1.4)),
              ),
            Expanded(
              child: ListView.separated(
                keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.symmetric(vertical: 4),
                itemCount: _results.length,
                separatorBuilder: (_, __) => const Divider(height: 1, color: AiraColors.hair),
                itemBuilder: (_, i) {
                  final p = _results[i];
                  return ListTile(
                    dense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                    leading: const Icon(Icons.location_on_outlined, size: 20, color: AiraColors.roseDeep),
                    title: Text(p.main, style: AiraText.sans(fontSize: 14.5, fontWeight: FontWeight.w600, color: AiraColors.charcoal)),
                    subtitle: p.secondary.isEmpty
                        ? null
                        : Text(p.secondary, style: AiraText.sans(fontSize: 12, color: AiraColors.charcoalSoft)),
                    onTap: _picking ? null : () => _choose(p),
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 8, top: 4),
              child: Text('Powered by Google', style: AiraText.sans(fontSize: 10.5, color: AiraColors.charcoalSoft)),
            ),
          ],
        ),
      ),
    );
  }
}

// ═════════════════════════════════════════════════════════════════════════
// MAP PICKER — opens straight on a Google Map (no typing first).
// The map starts on: 1) the saved location passed in [initialLat]/[initialLng], else
// 2) the phone's current GPS position, else 3) a default view of India.
// The person moves the map under the centre pin; the address under the pin is read
// with Google reverse-geocoding, and "Confirm Location" returns it as a [PickedPlace].
// A search box on top (the old address search) is still there for typing an address.
// ═════════════════════════════════════════════════════════════════════════

/// Opens the map picker full-screen. Returns null if the person goes back without confirming.
Future<PickedPlace?> showGooglePlacePicker(
  BuildContext context, {
  String title = 'Search Address',
  double? initialLat,
  double? initialLng,
}) {
  return Navigator.of(context).push<PickedPlace>(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => _MapPickerPage(
        title: title,
        initial: (initialLat != null && initialLng != null) ? LatLng(initialLat, initialLng) : null,
      ),
    ),
  );
}

/// The local part of a Google formatted address = everything before the city / state / pincode / country.
/// e.g. "C-1899, near old cms, Block C, Rajajipuram, Lucknow, Uttar Pradesh 226017, India"
///   -> ["C-1899", "near old cms", "Block C", "Rajajipuram"]
/// Used so that NOTHING Google shows in the address (like the colony name) is lost when we fill Address Line 1 / 2.
List<String> _localAddressParts(String formatted, {String city = '', String state = '', String pincode = ''}) {
  final out = <String>[];
  final plusCode = RegExp(r'^[A-Z0-9]{4,8}\+[A-Z0-9]{2,}');
  for (var part in formatted.split(',')) {
    part = part.trim();
    if (part.isEmpty) continue;
    final low = part.toLowerCase();
    if (low == 'india') continue;
    if (city.isNotEmpty && low == city.toLowerCase()) continue;
    if (state.isNotEmpty && low.startsWith(state.toLowerCase())) continue; // "Uttar Pradesh 226017"
    if (pincode.isNotEmpty && low.contains(pincode)) continue;
    if (RegExp(r'^\d{6}$').hasMatch(part)) continue;
    if (plusCode.hasMatch(part)) continue; // Google "plus code" such as 4X5Q+9G
    out.add(part);
  }
  return out;
}

PickedPlace? _parseGoogleAddress(Map<String, dynamic> result, {String placeId = ''}) {
  final loc = (result['geometry'] is Map && (result['geometry'] as Map)['location'] is Map)
      ? (result['geometry'] as Map)['location'] as Map
      : null;
  final lat = (loc?['lat'] as num?)?.toDouble();
  final lng = (loc?['lng'] as num?)?.toDouble();
  if (lat == null || lng == null) return null;

  String pick(List<String> types) {
    for (final c in (result['address_components'] as List? ?? []).whereType<Map>()) {
      final t = (c['types'] as List? ?? []).map((e) => '$e').toList();
      if (types.any(t.contains)) return (c['long_name'] ?? '').toString();
    }
    return '';
  }

  final streetNo = pick(['street_number']);
  final premise = pick(['premise', 'subpremise']);
  final route = pick(['route']);
  final neighbourhood = pick(['neighborhood']);
  final sub1 = pick(['sublocality_level_1', 'sublocality']);
  final sub2 = pick(['sublocality_level_2']);
  final city = pick(['locality']).isNotEmpty
      ? pick(['locality'])
      : (pick(['administrative_area_level_2']).isNotEmpty
          ? pick(['administrative_area_level_2'])
          : pick(['administrative_area_level_3']));
  final formatted = (result['formatted_address'] ?? '').toString();
  final sub3 = pick(['sublocality_level_3']);
  final seen = <String>{};
  final area = [sub3, sub2, sub1, neighbourhood]
      .where((e) => e.trim().isNotEmpty && seen.add(e.trim().toLowerCase()))
      .join(', '); // "Block C, Rajajipuram" - keep every local part
  final line1 = [
    [streetNo, premise].where((e) => e.isNotEmpty).join(' '),
    route,
  ].where((e) => e.trim().isNotEmpty).join(', ');

  final stateName = pick(['administrative_area_level_1']);
  final pin = pick(['postal_code']);
  final local = _localAddressParts(formatted, city: city, state: stateName, pincode: pin);
  var firstLine = line1;
  if (firstLine.isEmpty && local.isNotEmpty) firstLine = local.first;
  final fl = firstLine.toLowerCase();
  final extra = local.where((p) => !fl.contains(p.toLowerCase())).toList();
  final secondLine = extra.isNotEmpty ? extra.join(', ') : area; // keep block + colony (Rajajipuram) + landmark

  return PickedPlace(
    placeId: placeId.isNotEmpty ? placeId : (result['place_id'] ?? '').toString(),
    formattedAddress: formatted,
    name: '',
    line1: firstLine,
    area: secondLine,
    city: city,
    state: stateName,
    pincode: pin,
    lat: lat,
    lng: lng,
  );
}

class _MapPickerPage extends StatefulWidget {
  final String title;
  final LatLng? initial;
  const _MapPickerPage({required this.title, this.initial});

  @override
  State<_MapPickerPage> createState() => _MapPickerPageState();
}

class _MapPickerPageState extends State<_MapPickerPage> {
  static const LatLng _indiaCentre = LatLng(22.9734, 78.6569);
  static const Color _brand = Color(0xFFD7154D);

  GoogleMapController? _map;
  LatLng? _start; // null while the starting position is still being worked out
  double _startZoom = 16.5;
  LatLng _center = _indiaCentre;
  bool _gpsAllowed = false;
  bool _moving = false;
  bool _reading = false;
  PickedPlace? _place;
  String? _message;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _resolveStart();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _map?.dispose();
    super.dispose();
  }

  /// Current GPS position, or null when permission / services are off. Never throws.
  Future<LatLng?> _gps({bool quick = false}) async {
    try {
      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied || permission == LocationPermission.deniedForever) return null;
      if (!await Geolocator.isLocationServiceEnabled()) return null;
      _gpsAllowed = true;
      if (quick) {
        final last = await Geolocator.getLastKnownPosition();
        if (last != null) return LatLng(last.latitude, last.longitude);
      }
      final pos = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
        timeLimit: const Duration(seconds: 10),
      );
      return LatLng(pos.latitude, pos.longitude);
    } catch (_) {
      return null;
    }
  }

  Future<void> _resolveStart() async {
    LatLng? p = widget.initial;
    if (p == null) p = await _gps(quick: true);
    if (p == null) _startZoom = 4.8; // nothing known → show all of India
    if (!mounted) return;
    setState(() {
      _start = p ?? _indiaCentre;
      _center = _start!;
    });
    if (p != null) _readAddress();
  }

  Future<void> _goToMyLocation() async {
    final p = await _gps();
    if (!mounted) return;
    if (p == null) {
      setState(() => _message = 'Could not get your location. Turn on Location and allow permission, or search an address.');
      return;
    }
    await _map?.animateCamera(CameraUpdate.newLatLngZoom(p, 17));
  }

  void _onCameraIdle() {
    if (_start == null) return;
    setState(() => _moving = false);
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), _readAddress);
  }

  Future<void> _readAddress() async {
    final at = _center;
    setState(() {
      _reading = true;
      _message = null;
    });
    try {
      final url = Uri.parse(
        'https://maps.googleapis.com/maps/api/geocode/json'
        '?latlng=${at.latitude},${at.longitude}&key=${GooglePlacesConfig.apiKey}',
      );
      final r = await http.get(url).timeout(const Duration(seconds: 20));
      final data = jsonDecode(r.body) as Map<String, dynamic>;
      final list = (data['results'] as List? ?? []).whereType<Map>().toList();
      if (data['status'] != 'OK' || list.isEmpty) throw Exception('${data['status']}');
      final res = Map<String, dynamic>.from(list.first);
      res['geometry'] = {
        'location': {'lat': at.latitude, 'lng': at.longitude}, // the exact pin, not the street centre
      };
      final place = _parseGoogleAddress(res);
      if (!mounted || at != _center) return; // the map moved again meanwhile
      setState(() => _place = place);
    } catch (e) {
      if (mounted && at == _center) {
        final why = '$e'.replaceFirst('Exception: ', '');
        final keyProblem = !GooglePlacesConfig.isSet
            ? 'Google key is not set in the app.'
            : (why.contains('REQUEST_DENIED') || why.contains('API key'))
                ? 'Google refused the key (enable Geocoding API and check the key restrictions).'
                : why.contains('OVER_QUERY_LIMIT')
                    ? 'Google quota / billing problem on this key.'
                    : null;
        setState(() {
          _place = null;
          _message = keyProblem ?? 'Could not read this spot. Move the map a little or search an address.';
        });
      }
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  Future<void> _openSearch() async {
    final found = await showGooglePlaceSearchSheet(context, title: widget.title);
    if (found == null || !mounted) return;
    final p = LatLng(found.lat, found.lng);
    setState(() {
      _center = p;
      _place = found;
      _message = null;
    });
    await _map?.animateCamera(CameraUpdate.newLatLngZoom(p, 17));
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final canConfirm = _place != null && !_reading && !_moving;
    return Scaffold(
      body: _start == null
          ? const Center(child: CircularProgressIndicator(color: _brand))
          : Stack(children: [
              GoogleMap(
                initialCameraPosition: CameraPosition(target: _start!, zoom: _startZoom),
                myLocationEnabled: _gpsAllowed,
                myLocationButtonEnabled: false,
                zoomControlsEnabled: false,
                mapToolbarEnabled: false,
                compassEnabled: false,
                onMapCreated: (c) => _map = c,
                onCameraMoveStarted: () => setState(() => _moving = true),
                onCameraMove: (pos) => _center = pos.target,
                onCameraIdle: _onCameraIdle,
              ),
              // centre pin (its tip sits on the exact spot)
              IgnorePointer(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 40),
                    child: AnimatedScale(
                      scale: _moving ? 1.25 : 1.0,
                      duration: const Duration(milliseconds: 120),
                      child: const Icon(Icons.location_on_rounded, size: 46, color: _brand),
                    ),
                  ),
                ),
              ),
              // top bar: back + search
              Positioned(
                top: media.padding.top + 10,
                left: 12,
                right: 12,
                child: Row(children: [
                  Material(
                    color: Colors.white,
                    shape: const CircleBorder(),
                    elevation: 3,
                    child: IconButton(
                      icon: const Icon(Icons.arrow_back_rounded, color: Color(0xFF22120D)),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Material(
                      color: Colors.white,
                      elevation: 3,
                      borderRadius: BorderRadius.circular(24),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(24),
                        onTap: _openSearch,
                        child: const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 14, vertical: 13),
                          child: Row(children: [
                            Icon(Icons.search_rounded, size: 20, color: Color(0xFF6E6478)),
                            SizedBox(width: 8),
                            Expanded(
                              child: Text('Search house, street, area or landmark',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 13.5, color: Color(0xFF6E6478))),
                            ),
                          ]),
                        ),
                      ),
                    ),
                  ),
                ]),
              ),
              // my-location button
              Positioned(
                right: 14,
                bottom: 190 + media.padding.bottom,
                child: Material(
                  color: Colors.white,
                  shape: const CircleBorder(),
                  elevation: 3,
                  child: IconButton(
                    icon: const Icon(Icons.my_location_rounded, color: _brand),
                    onPressed: _goToMyLocation,
                  ),
                ),
              ),
              // bottom card: the address under the pin + confirm
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: EdgeInsets.fromLTRB(16, 14, 16, 14 + media.padding.bottom),
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
                    boxShadow: [BoxShadow(color: Color(0x22000000), blurRadius: 12)],
                  ),
                  child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    const Text('Selected location',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF6E6478))),
                    const SizedBox(height: 6),
                    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      const Icon(Icons.location_on_outlined, size: 20, color: _brand),
                      const SizedBox(width: 8),
                      Expanded(
                        child: (_reading || _moving)
                            ? const Text('Finding address…', style: TextStyle(fontSize: 14, color: Color(0xFF6E6478)))
                            : Text(
                                _place?.formattedAddress.isNotEmpty == true
                                    ? _place!.formattedAddress
                                    : (_message ?? 'Move the map to choose a spot.'),
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14,
                                  height: 1.35,
                                  color: _place == null ? const Color(0xFF6E6478) : const Color(0xFF22120D),
                                  fontWeight: _place == null ? FontWeight.w400 : FontWeight.w600,
                                ),
                              ),
                      ),
                    ]),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      height: 48,
                      child: ElevatedButton(
                        onPressed: canConfirm ? () => Navigator.of(context).pop(_place) : null,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: _brand,
                          foregroundColor: Colors.white,
                          disabledBackgroundColor: const Color(0xFFE9C9D3),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                        child: const Text('Confirm Location', style: TextStyle(fontWeight: FontWeight.w700)),
                      ),
                    ),
                  ]),
                ),
              ),
            ]),
    );
  }
}
