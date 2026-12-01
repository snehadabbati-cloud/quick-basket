/// Product Variant Model conforming to PRD Section 4.6
///
/// Stock values come from Supabase and are only ever changed there (see
/// supabase/migrations/20261127000000_database_enforced_inventory.sql).
/// Nothing in the app computes or writes stock.
class ProductVariant {
  final String id;
  final String productId;
  final String unit; // e.g. "500 ml", "1 kg", "Pack of 2"
  final double mrp;
  final double sellingPrice;

  /// Packs a customer can buy right now (on shelf − reserved). For products
  /// with a shared pool this is how many of THIS pack size the pool can fill.
  final int stockQuantity;
  final String? sku;

  /// Packs physically on the shelf (variant-mode products only).
  final int shelfQuantity;

  /// Packs held for placed orders that have not left the store yet.
  final int reservedQuantity;

  /// Size of one pack in [baseUnit]: 2 kg pack = 2000 (g), 1 L = 1000 (ml).
  final int packSize;

  /// 'g', 'ml' or 'pc'.
  final String baseUnit;

  /// Low-stock alert threshold in packs.
  final int reorderLevel;

  const ProductVariant({
    required this.id,
    required this.productId,
    required this.unit,
    required this.mrp,
    required this.sellingPrice,
    required this.stockQuantity,
    this.sku,
    int? shelfQuantity,
    this.reservedQuantity = 0,
    this.packSize = 1,
    this.baseUnit = 'pc',
    this.reorderLevel = 15,
  }) : shelfQuantity = shelfQuantity ?? stockQuantity;

  int get discountPercentage {
    if (mrp <= sellingPrice || mrp <= 0) return 0;
    return (((mrp - sellingPrice) / mrp) * 100).round();
  }

  bool get isOutOfStock => stockQuantity <= 0;

  factory ProductVariant.fromJson(Map<String, dynamic> json) {
    final shelf = (json['stock_quantity'] as num?)?.toInt() ?? 0;
    final reserved = (json['reserved_quantity'] as num?)?.toInt() ?? 0;
    return ProductVariant(
      id: json['id'] as String,
      productId: json['product_id'] as String,
      unit: json['unit'] as String,
      mrp: (json['mrp'] as num).toDouble(),
      sellingPrice: (json['selling_price'] as num).toDouble(),
      stockQuantity: (shelf - reserved).clamp(0, 1 << 31),
      sku: json['sku'] as String?,
      shelfQuantity: shelf,
      reservedQuantity: reserved,
      packSize: (json['pack_size'] as num?)?.toInt() ?? 1,
      baseUnit: json['base_unit'] as String? ?? 'pc',
      reorderLevel: (json['reorder_level'] as num?)?.toInt() ?? 15,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'product_id': productId,
      'unit': unit,
      'mrp': mrp,
      'selling_price': sellingPrice,
      'stock_quantity': shelfQuantity,
      'reserved_quantity': reservedQuantity,
      'sku': sku,
      'pack_size': packSize,
      'base_unit': baseUnit,
      'reorder_level': reorderLevel,
    };
  }

  ProductVariant copyWith({
    String? id,
    String? productId,
    String? unit,
    double? mrp,
    double? sellingPrice,
    int? stockQuantity,
    String? sku,
    int? shelfQuantity,
    int? reservedQuantity,
    int? packSize,
    String? baseUnit,
    int? reorderLevel,
  }) {
    return ProductVariant(
      id: id ?? this.id,
      productId: productId ?? this.productId,
      unit: unit ?? this.unit,
      mrp: mrp ?? this.mrp,
      sellingPrice: sellingPrice ?? this.sellingPrice,
      stockQuantity: stockQuantity ?? this.stockQuantity,
      sku: sku ?? this.sku,
      shelfQuantity: shelfQuantity ?? (stockQuantity != null && this.shelfQuantity == this.stockQuantity ? stockQuantity : this.shelfQuantity),
      reservedQuantity: reservedQuantity ?? this.reservedQuantity,
      packSize: packSize ?? this.packSize,
      baseUnit: baseUnit ?? this.baseUnit,
      reorderLevel: reorderLevel ?? this.reorderLevel,
    );
  }
}

/// Product Model conforming to PRD Section 4.5 & 4.6
class ProductModel {
  final String id;
  final String name;
  final String brand;
  final String categoryId;
  final String? subcategoryId;
  final String description;
  final String imageUrl;
  final List<String> additionalImages;
  final List<ProductVariant> variants;
  final bool isFeatured;
  final bool isBestSeller;
  final double rating;
  final int reviewCount;

  /// 'variant': each pack size has its own stock (milk 500 ml vs 1 L).
  /// 'shared' : loose produce; all pack sizes draw from one pool (onions).
  final String inventoryMode;

  /// Unit of the shared pool: 'g', 'ml' or 'pc' (shared mode only).
  final String? stockBaseUnit;

  /// Shared pool on the shelf / held for orders, in [stockBaseUnit].
  final int sharedStock;
  final int sharedReserved;
  final int sharedReorderLevel;

  const ProductModel({
    required this.id,
    required this.name,
    required this.brand,
    required this.categoryId,
    this.subcategoryId,
    required this.description,
    required this.imageUrl,
    this.additionalImages = const [],
    this.variants = const [],
    this.isFeatured = false,
    this.isBestSeller = false,
    this.rating = 4.5,
    this.reviewCount = 0,
    this.inventoryMode = 'variant',
    this.stockBaseUnit,
    this.sharedStock = 0,
    this.sharedReserved = 0,
    this.sharedReorderLevel = 0,
  });

  bool get isSharedStock => inventoryMode == 'shared';

  /// "4.6 (12)", or "New" before the first review.
  String get ratingLabel => reviewCount > 0 ? '${rating.toStringAsFixed(1)} ($reviewCount)' : 'New';

  /// Shared pool available to sell, in [stockBaseUnit].
  int get sharedAvailable => (sharedStock - sharedReserved).clamp(0, 1 << 31);

  ProductVariant get defaultVariant => variants.isNotEmpty
      ? variants.first
      : ProductVariant(
          id: '$id-default',
          productId: id,
          unit: '1 unit',
          mrp: 0.0,
          sellingPrice: 0.0,
          stockQuantity: 0,
        );

  factory ProductModel.fromJson(Map<String, dynamic> json) {
    final mode = json['inventory_mode'] as String? ?? 'variant';
    final sharedStock = (json['shared_stock'] as num?)?.toInt() ?? 0;
    final sharedReserved = (json['shared_reserved'] as num?)?.toInt() ?? 0;
    final brandJoin = json['brands'];
    final brand = json['brand'] as String? ??
        (brandJoin is Map ? brandJoin['name'] as String? : null) ??
        'Quick Basket';

    var variants = (json['variants'] as List<dynamic>?)
            ?.map((v) => ProductVariant.fromJson(v as Map<String, dynamic>))
            .toList() ??
        <ProductVariant>[];
    if (mode == 'shared') {
      // One physical pool: each pack size can sell as many packs as fit in it.
      final available = (sharedStock - sharedReserved).clamp(0, 1 << 31);
      variants = variants
          .map((v) => v.copyWith(
                stockQuantity: available ~/ v.packSize,
                shelfQuantity: sharedStock ~/ v.packSize,
                reservedQuantity: 0,
              ))
          .toList();
    }
    // Keep the catalog order (VAR-9-1 before VAR-9-2) so the default
    // variant customers see does not change.
    variants.sort((a, b) {
      final bySku = (a.sku ?? '').compareTo(b.sku ?? '');
      return bySku != 0 ? bySku : a.id.compareTo(b.id);
    });

    return ProductModel(
      id: json['id'] as String,
      name: json['name'] as String,
      brand: brand,
      categoryId: json['category_id'] as String,
      subcategoryId: json['subcategory_id'] as String?,
      description: json['description'] as String? ?? '',
      imageUrl: json['image_url'] as String? ?? '',
      additionalImages: (json['additional_images'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .toList() ??
          const [],
      variants: variants,
      isFeatured: json['is_featured'] as bool? ?? false,
      isBestSeller: json['is_best_seller'] as bool? ?? false,
      // Real ratings from reviews; no reviews yet = no rating ("New").
      rating: (json['rating'] as num?)?.toDouble() ?? (json.containsKey('review_count') ? 0.0 : 4.5),
      reviewCount: (json['review_count'] as num?)?.toInt() ?? 0,
      inventoryMode: mode,
      stockBaseUnit: json['stock_base_unit'] as String?,
      sharedStock: sharedStock,
      sharedReserved: sharedReserved,
      sharedReorderLevel: (json['shared_reorder_level'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'brand': brand,
      'category_id': categoryId,
      'subcategory_id': subcategoryId,
      'description': description,
      'image_url': imageUrl,
      'additional_images': additionalImages,
      'variants': variants.map((v) => v.toJson()).toList(),
      'is_featured': isFeatured,
      'is_best_seller': isBestSeller,
      'rating': rating,
      'review_count': reviewCount,
      'inventory_mode': inventoryMode,
      'stock_base_unit': stockBaseUnit,
      'shared_stock': sharedStock,
      'shared_reserved': sharedReserved,
      'shared_reorder_level': sharedReorderLevel,
    };
  }

  ProductModel copyWith({
    String? id,
    String? name,
    String? brand,
    String? categoryId,
    String? subcategoryId,
    String? description,
    String? imageUrl,
    List<String>? additionalImages,
    List<ProductVariant>? variants,
    bool? isFeatured,
    bool? isBestSeller,
    double? rating,
    int? reviewCount,
    String? inventoryMode,
    String? stockBaseUnit,
    int? sharedStock,
    int? sharedReserved,
    int? sharedReorderLevel,
  }) {
    return ProductModel(
      id: id ?? this.id,
      name: name ?? this.name,
      brand: brand ?? this.brand,
      categoryId: categoryId ?? this.categoryId,
      subcategoryId: subcategoryId ?? this.subcategoryId,
      description: description ?? this.description,
      imageUrl: imageUrl ?? this.imageUrl,
      additionalImages: additionalImages ?? this.additionalImages,
      variants: variants ?? this.variants,
      isFeatured: isFeatured ?? this.isFeatured,
      isBestSeller: isBestSeller ?? this.isBestSeller,
      rating: rating ?? this.rating,
      reviewCount: reviewCount ?? this.reviewCount,
      inventoryMode: inventoryMode ?? this.inventoryMode,
      stockBaseUnit: stockBaseUnit ?? this.stockBaseUnit,
      sharedStock: sharedStock ?? this.sharedStock,
      sharedReserved: sharedReserved ?? this.sharedReserved,
      sharedReorderLevel: sharedReorderLevel ?? this.sharedReorderLevel,
    );
  }
}
