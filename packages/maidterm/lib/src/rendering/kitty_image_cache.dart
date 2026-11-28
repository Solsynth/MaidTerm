import 'dart:typed_data';
import 'dart:ui';

import 'package:libghostty/libghostty.dart';
import 'package:meta/meta.dart';

/// Async decoder cache that maps Kitty image ids to drawable [Image]s.
///
/// PNG payloads are already decoded to RGBA by libghostty via the
/// decoder installed with [LibGhostty.setPngDecoder], so only RGB and
/// RGBA formats reach this cache; anything else is stored as
/// [KittyImageUnsupported] so subsequent paints do not retry.
///
/// Re-transmissions under the same id are detected by a
/// `(width, height)` fingerprint, which catches resize-style
/// replacements. Byte-level overwrites that keep the same dimensions
/// continue to serve the previously decoded image.
class KittyImageCache {
  final VoidCallback _onImageReady;
  final Map<int, KittyImageCacheEntry> _entries = {};
  final Map<int, int> _generations = {};

  /// [onImageReady] fires when a pending decode completes; typically
  /// wired to a render box's `markNeedsPaint`.
  KittyImageCache({required this._onImageReady});

  /// Releases every cached entry. Call before discarding the cache.
  void dispose() {
    for (final entry in _entries.values) {
      if (entry is KittyImageReady) entry.image.dispose();
    }
    _entries.clear();
    _generations.clear();
  }

  /// Releases any cached entries whose id is not in [live].
  void evict(Set<int> live) {
    _entries.removeWhere((id, entry) {
      if (live.contains(id)) return false;
      if (entry is KittyImageReady) entry.image.dispose();
      _generations.remove(id);
      return true;
    });
  }

  /// Returns the entry for [image], starting a decode on first lookup
  /// or when the image's generation stamp has changed. Never blocks.
  KittyImageCacheEntry lookup(KittyImage image) {
    final generation = image.generation;
    final existing = _entries[image.id];
    if (existing != null && _generations[image.id] == generation) {
      return existing;
    }
    if (existing is KittyImageReady) existing.image.dispose();
    _entries[image.id] = KittyImagePending();
    _generations[image.id] = generation;
    _beginDecode(image);
    return _entries[image.id]!;
  }

  /// Returns the cached entry for [imageId], or null if none. Unlike
  /// [lookup], does not start a decode so it is safe to call from paint.
  KittyImageCacheEntry? lookupById(int imageId) => _entries[imageId];

  /// Inserts a pre-decoded [image] under [imageId].
  @visibleForTesting
  void putReady(int imageId, Image image) {
    final existing = _entries[imageId];
    if (existing is KittyImageReady) existing.image.dispose();
    _entries[imageId] = KittyImageReady(image);
    _generations[imageId] = 0;
  }

  void _beginDecode(KittyImage image) {
    final imageId = image.id;
    final generation = _generations[imageId];
    final rgba = _ensureRgba(image);
    if (rgba == null) {
      _entries[imageId] = KittyImageUnsupported();
      return;
    }
    decodeImageFromPixels(
      rgba,
      image.width,
      image.height,
      PixelFormat.rgba8888,
      (decoded) {
        if (_generations[imageId] != generation ||
            _entries[imageId] is! KittyImagePending) {
          decoded.dispose();
          return;
        }
        _entries[imageId] = KittyImageReady(decoded);
        _onImageReady();
      },
    );
  }

  Uint8List? _ensureRgba(KittyImage image) {
    if (image.compression != .none) return null;
    final pixelCount = image.width * image.height;
    final channels = switch (image.format) {
      KittyImageFormat.rgba => 4,
      KittyImageFormat.rgb => 3,
      KittyImageFormat.png ||
      KittyImageFormat.grayAlpha ||
      KittyImageFormat.gray => 0,
    };
    if (channels == 0) return null;

    final src = Uint8List(pixelCount * channels);
    final copied = image.copyPixelDataInto(src);
    if (copied < src.length) return null;
    if (channels == 4) return src;

    final out = Uint8List(pixelCount * 4);
    for (var i = 0; i < pixelCount; i++) {
      out[i * 4 + 0] = src[i * 3 + 0];
      out[i * 4 + 1] = src[i * 3 + 1];
      out[i * 4 + 2] = src[i * 3 + 2];
      out[i * 4 + 3] = 0xff;
    }
    return out;
  }
}

/// Result of a cache lookup for a decoded image.
sealed class KittyImageCacheEntry {}

/// A decode is in flight. A later repaint will see a [KittyImageReady].
final class KittyImagePending extends KittyImageCacheEntry {}

/// The image is decoded and ready to draw.
final class KittyImageReady extends KittyImageCacheEntry {
  final Image image;

  KittyImageReady(this.image);
}

/// The image was rejected due to an unsupported format or compression.
final class KittyImageUnsupported extends KittyImageCacheEntry {}
