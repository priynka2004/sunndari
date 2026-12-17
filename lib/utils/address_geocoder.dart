// FILE: utils/address_geocoder.dart
// Converts a text address into lat/lng (used for distance to customer) + LatLng class.

import 'dart:convert';
import 'api_logger.dart';
import 'google_places_config.dart';
import '../models/user/customer_address.dart';

/// Address Geocoder.
class AddressGeocoder {
  static final Map<String, LatLng> _cache = {};

  /// Exact coordinates from the API if present, otherwise geocodes the address
  /// (full address first, then shorter fallbacks).
  static Future<LatLng?> forAddress(CustomerAddress address) async {
    if (address.hasCoordinates) return LatLng(address.latitude!, address.longitude!);
    for (final q in address.geocodeQueries) {
      final r = await geocode(q, pin: address.pinCode);
      if (r != null) return r;
    }
    return null;
  }

  /// Converts address to coordinates for.
  static Future<LatLng?> geocode(String query, {String? pin}) async {
    if (query.trim().isEmpty) return null;
    final cacheKey = '$query|${pin ?? ''}';
    final cached = _cache[cacheKey];
    if (cached != null) return cached;

    // 1) Google Geocoding first: far better than OpenStreetMap for Indian colony / sector addresses
    //    (e.g. "C-1899, Rajajipuram, Lucknow" was resolved to Mahanagar by Nominatim).
    final g = await _googleGeocode(query, pin: pin);
    if (g != null) {
      _cache[cacheKey] = g;
      return g;
    }

    // 2) Fallback: OpenStreetMap Nominatim.
    try {
      final url = Uri.parse(
        'https://nominatim.openstreetmap.org/search'
        '?q=${Uri.encodeQueryComponent(query)}&format=json&limit=1&countrycodes=in',
      );
      final response = await ApiLog.get(
        url,
        headers: {'Accept-Language': 'en', 'User-Agent': 'SunndariArtistApp/1.0'},
        tag: 'HTTP/geocode',
      );
      if (response.statusCode != 200) return null;
      final results = jsonDecode(response.body) as List<dynamic>;
      if (results.isEmpty) return null;
      final first = results.first as Map<String, dynamic>;
      final lat = double.tryParse(first['lat']?.toString() ?? '');
      final lng = double.tryParse(first['lon']?.toString() ?? '');
      if (lat == null || lng == null) return null;
      final result = LatLng(lat, lng);
      _cache[cacheKey] = result;
      return result;
    } catch (e) {
      ApiLog.info('AddressGeocoder', 'geocode failed for "$query": $e');
      return null;
    }
  }
}

/// Google Geocoding API (India only). Returns null when the key is missing, the request fails or nothing is found.
Future<LatLng?> _googleGeocode(String query, {String? pin}) async {
  if (!GooglePlacesConfig.isSet) return null;
  try {
    // Restrict to India AND the address's pincode when there is one, so a same-named block in another part of the
    // city ("C Block" in Indiranagar) cannot win over the real one.
    final pincode = (pin ?? '').trim();
    final components = RegExp(r'^[0-9]{6}$').hasMatch(pincode) ? 'country:IN|postal_code:$pincode' : 'country:IN';
    final url = Uri.parse(
      'https://maps.googleapis.com/maps/api/geocode/json'
      '?address=${Uri.encodeQueryComponent(query)}'
      '&components=${Uri.encodeQueryComponent(components)}'
      '&key=${GooglePlacesConfig.apiKey}',
    );
    final response = await ApiLog.get(url, tag: 'HTTP/geocode-google');
    if (response.statusCode != 200) return null;
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    if (data['status'] != 'OK') return null;
    final list = (data['results'] as List? ?? []).whereType<Map>().toList();
    if (list.isEmpty) return null;
    final loc = (list.first['geometry'] as Map?)?['location'] as Map?;
    final lat = (loc?['lat'] as num?)?.toDouble();
    final lng = (loc?['lng'] as num?)?.toDouble();
    if (lat == null || lng == null) return null;
    return LatLng(lat, lng);
  } catch (e) {
    ApiLog.info('AddressGeocoder', 'google geocode failed for "$query": $e');
    return null;
  }
}

/// Lat Lng.
class LatLng {
  final double lat;
  final double lng;
  const LatLng(this.lat, this.lng);
}
