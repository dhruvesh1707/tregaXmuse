import 'firestore_convert.dart';

/// One saved search (`savedSearches/{id}`), created and deleted
/// only through callables (the server enforces the cap of 10).
///
/// When a listing goes live, the server matches it against saved
/// searches and notifies the owners. [query] and [city] are stored
/// lowercase; [categoryId] and [maxPrice] are null when the search
/// does not filter on them.
class SavedSearch {
  final String id;
  final String uid;
  final String query;
  final String? categoryId;
  final double? maxPrice;
  final String? city;
  final DateTime? createdAt;
  final DateTime? lastNotifiedAt;

  const SavedSearch({
    required this.id,
    required this.uid,
    this.query = '',
    this.categoryId,
    this.maxPrice,
    this.city,
    this.createdAt,
    this.lastNotifiedAt,
  });

  factory SavedSearch.fromFirestore(Map<String, dynamic> data, String id) {
    return SavedSearch(
      id: id,
      uid: data['uid'] as String? ?? '',
      query: data['query'] as String? ?? '',
      categoryId: data['categoryId'] as String?,
      maxPrice: (data['maxPrice'] as num?)?.toDouble(),
      city: data['city'] as String?,
      createdAt: data['createdAt'] == null
          ? null
          : firestoreDate(data['createdAt']),
      lastNotifiedAt: data['lastNotifiedAt'] == null
          ? null
          : firestoreDate(data['lastNotifiedAt']),
    );
  }
}
