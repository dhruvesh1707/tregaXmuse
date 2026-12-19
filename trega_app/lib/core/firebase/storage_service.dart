import 'dart:io';
import 'dart:math';

import 'package:firebase_storage/firebase_storage.dart';
import 'package:image_picker/image_picker.dart';

/// Uploads media to Firebase Storage for Trega.
///
/// Paths (see `storage.rules`):
/// - `listingMedia/{listingId}/{timestamp}_{index}.jpg`, listing photos,
///   publicly readable once the listing is live.
/// - `listingMedia/{listingId}/video_{timestamp}.mp4`, the mandatory
///   product video (compressed to 720p on the seller's phone).
/// - `listingMedia/{listingId}/video_poster_{timestamp}.jpg`, the
///   video's poster frame, shown before playback.
/// - `avatars/{uid}.jpg`, user profile photos.
/// - `disputeEvidence/{orderId}/{timestamp}_{index}.jpg`, delivery-report
///   evidence photos, readable only by the order's buyer, seller and
///   admins.
/// - `supportMedia/{ticketId}/{timestamp}.jpg`, support ticket
///   photos, readable only by the ticket owner and admins. Support
///   photos may come from the gallery; they are not listing photos.
///
/// The legacy REST media upload in `core/api/` is DEPRECATED.
class StorageService {
  StorageService(this._storage);

  final FirebaseStorage _storage;

  /// Uploads listing photos and returns their download URLs, in order.
  ///
  /// Photos upload in parallel, 3 at a time: the uploads are
  /// independent, and uploading one by one made publish time the sum
  /// of every photo. Order is preserved, `Future.wait` keeps result
  /// order within each chunk and chunks run in order. Listing photos
  /// are immutable (timestamped names, never overwritten), so they
  /// carry a 1-year cache header and repeat loads skip the network.
  Future<List<String>> uploadListingImages(
    String listingId,
    List<XFile> images, {
    void Function(double progress)? onProgress,
  }) async {
    const maxConcurrent = 3;
    final urls = <String>[];
    for (var start = 0; start < images.length; start += maxConcurrent) {
      final end = min(start + maxConcurrent, images.length);
      final chunk = await Future.wait([
        for (var i = start; i < end; i++)
          _uploadOneListingImage(listingId, images[i], i),
      ]);
      urls.addAll(chunk);
      onProgress?.call(urls.length / images.length);
    }
    return urls;
  }

  /// Uploads the product video and returns its download URL.
  ///
  /// [onProgress] receives 0..1 from the upload task's snapshot
  /// events, so the sell flow can show a real progress bar instead
  /// of a spinner. The file is immutable (timestamped name), so it
  /// carries the same 1-year cache header as photos.
  Future<String> uploadListingVideo(
    String listingId,
    File video, {
    void Function(double progress)? onProgress,
  }) async {
    final ref = _storage.ref().child(
        'listingMedia/$listingId/video_${DateTime.now().millisecondsSinceEpoch}.mp4',);
    final task = ref.putFile(
      video,
      SettableMetadata(
        contentType: 'video/mp4',
        cacheControl: 'public, max-age=31536000',
      ),
    );
    if (onProgress != null) {
      task.snapshotEvents.listen((snapshot) {
        final total = snapshot.totalBytes;
        if (total > 0) {
          onProgress((snapshot.bytesTransferred / total).clamp(0.0, 1.0));
        }
      });
    }
    await task;
    return ref.getDownloadURL();
  }

  /// Uploads the video poster frame and returns its download URL.
  Future<String> uploadListingVideoPoster(
      String listingId, File poster,) async {
    final ref = _storage.ref().child(
        'listingMedia/$listingId/video_poster_${DateTime.now().millisecondsSinceEpoch}.jpg',);
    await ref.putFile(
      poster,
      SettableMetadata(
        contentType: 'image/jpeg',
        cacheControl: 'public, max-age=31536000',
      ),
    );
    return ref.getDownloadURL();
  }

  /// Uploads one listing photo and returns its download URL.
  Future<String> _uploadOneListingImage(
      String listingId, XFile image, int index,) async {
    final file = File(image.path);
    final ref = _storage.ref().child(
        'listingMedia/$listingId/${DateTime.now().millisecondsSinceEpoch}_$index.jpg',);
    await ref.putFile(
      file,
      SettableMetadata(
        contentType: 'image/jpeg',
        cacheControl: 'public, max-age=31536000',
      ),
    );
    return ref.getDownloadURL();
  }

  /// Uploads a user avatar and returns its download URL.
  Future<String> uploadAvatar(String uid, XFile image) async {
    final file = File(image.path);
    final ref = _storage.ref().child('avatars/$uid.jpg');
    await ref.putFile(file, SettableMetadata(contentType: 'image/jpeg'));
    return ref.getDownloadURL();
  }

  /// Uploads delivery-report evidence photos and returns their download
  /// URLs, in order. Same parallel-3 pattern as listing uploads. No
  /// cache header: evidence is access-controlled and read rarely.
  Future<List<String>> uploadDisputeEvidence(
      String orderId, List<XFile> images,) async {
    const maxConcurrent = 3;
    final urls = <String>[];
    for (var start = 0; start < images.length; start += maxConcurrent) {
      final end = min(start + maxConcurrent, images.length);
      final chunk = await Future.wait([
        for (var i = start; i < end; i++)
          _uploadOneEvidenceImage(orderId, images[i], i),
      ]);
      urls.addAll(chunk);
    }
    return urls;
  }

  /// Uploads one support ticket photo and returns its download
  /// URL. The ticket must already exist (the storage rule checks
  /// ownership through it), so callers create the ticket first,
  /// upload, then send the URL with `replySupportTicket`. No
  /// cache header: support media is access-controlled.
  Future<String> uploadSupportPhoto(String ticketId, XFile image) async {
    final file = File(image.path);
    final ref = _storage.ref().child(
        'supportMedia/$ticketId/${DateTime.now().millisecondsSinceEpoch}.jpg',);
    await ref.putFile(
      file,
      SettableMetadata(contentType: 'image/jpeg'),
    );
    return ref.getDownloadURL();
  }

  /// Uploads one evidence photo and returns its download URL.
  Future<String> _uploadOneEvidenceImage(
      String orderId, XFile image, int index,) async {
    final file = File(image.path);
    final ref = _storage.ref().child(
        'disputeEvidence/$orderId/${DateTime.now().millisecondsSinceEpoch}_$index.jpg',);
    await ref.putFile(
      file,
      SettableMetadata(contentType: 'image/jpeg'),
    );
    return ref.getDownloadURL();
  }
}
