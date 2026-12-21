import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../core/config/supabase_config.dart';
import '../models/category_model.dart';
import '../models/subcategory_model.dart';
import '../models/product_model.dart';
import '../models/banner_model.dart';
import '../models/cart_item_model.dart';
import '../models/address_model.dart';
import '../models/order_model.dart';
import '../models/delivery_area_model.dart';
import '../models/delivery_partner_model.dart';
import '../models/inventory_models.dart';
import '../models/review_models.dart';
import '../models/tip_models.dart';
import '../models/support_models.dart';
import '../models/order_chat_models.dart';
import '../models/resolution_models.dart';
import '../core/config/delivery_config.dart';
import '../core/utils/db_time.dart';
import '../features/order/widgets/order_timeline.dart';
import '../features/rider/data/test_rider_fixtures.dart';
import 'mock_data_service.dart';

/// Central Supabase service handling client initialization,
/// Phone OTP Auth, and Database CRUD operations (PRD Sections 2, 4.1, 9).
class SupabaseService {
  static final SupabaseService _instance = SupabaseService._internal();
  factory SupabaseService() => _instance;
  SupabaseService._internal();

  bool _isInitialized = false;
  bool get isInitialized => _isInitialized;
  final List<OrderModel> _localOrders = [];
  List<OrderModel> get localOrders => _localOrders;

  final List<DeliveryPartnerModel> _localRiders = [];
  List<DeliveryPartnerModel> get localRiders => _localRiders;

  /// Reactive notifier for real-time order updates across customer & store screens
  final ValueNotifier<List<OrderModel>> ordersNotifier = ValueNotifier<List<OrderModel>>([]);

  /// Reactive notifier for real-time delivery partner status updates
  final ValueNotifier<List<DeliveryPartnerModel>> ridersNotifier = ValueNotifier<List<DeliveryPartnerModel>>([]);

  /// Reactive notifier for real-time category & subcategory updates across customer & admin screens
  final ValueNotifier<int> categoriesNotifier = ValueNotifier<int>(0);

  /// Reactive notifier for real-time inventory updates across customer & admin screens
  final ValueNotifier<int> inventoryNotifier = ValueNotifier<int>(0);

  /// Reactive notifier for real-time geofencing and delivery area updates
  final ValueNotifier<int> serviceabilityNotifier = ValueNotifier<int>(0);

  void notifyServiceabilityChanged() {
    serviceabilityNotifier.value++;
  }

  /// Products a store manager has switched off ("In store" toggle in the
  /// admin Products page). The customer storefront hides these.
  final ValueNotifier<Set<String>> hiddenProductIds = ValueNotifier<Set<String>>({});

  void setProductVisibility(String productId, bool visible) {
    final next = Set<String>.from(hiddenProductIds.value);
    if (visible) {
      next.remove(productId);
    } else {
      next.add(productId);
    }
    hiddenProductIds.value = next;
  }

  bool isProductVisible(String productId) => !hiddenProductIds.value.contains(productId);

  void notifyCategoriesChanged() {
    categoriesNotifier.value++;
  }

  void notifyInventoryChanged() {
    inventoryNotifier.value++;
  }

  void _notifyOrdersChanged() {
    ordersNotifier.value = List<OrderModel>.unmodifiable(_localOrders);
  }

  /// Lookup an order by UUID or order number (#QB-XXXXX)
  /// Latest database copy of each order this session loaded. Holds orders this
  /// browser did not create, such as replacements made by support.
  final Map<String, OrderModel> _knownDbOrders = {};

  OrderModel? latestDatabaseOrder(String orderId) => _knownDbOrders[orderId];

  /// Replacements sent for [orderId], from the orders loaded this session.
  List<OrderModel> replacementsOf(String orderId) =>
      GroupedOrders.from({for (final o in _localOrders) o.id: o, ..._knownDbOrders}.values.toList()).replacementsOf(orderId);

  OrderModel? getOrderById(String orderIdOrNumber) {
    if (_localOrders.isEmpty) {
      _seedSampleOrder('00000000-0000-0000-0000-000000000000');
    }
    final cleanQuery = orderIdOrNumber.replaceAll('#', '').trim();
    final index = _localOrders.indexWhere((o) {
      final cleanNum = o.orderNumber.replaceAll('#', '').trim();
      return o.id == orderIdOrNumber ||
          o.id == cleanQuery ||
          o.orderNumber == orderIdOrNumber ||
          cleanNum == cleanQuery;
    });
    return index != -1 ? _localOrders[index] : null;
  }

  SupabaseClient get client {
    if (!_isInitialized) {
      throw StateError('Supabase is not initialized yet.');
    }
    return Supabase.instance.client;
  }

  /// On the web the customer app, admin panel and rider app share one origin,
  /// so by default they would also share one saved login: signing in to the
  /// admin panel in one tab would turn the rider tab into the admin after a
  /// reload. Each app opened directly (/#/admin, /#/rider) keeps its own login.
  static String _sessionStorageKey() {
    final base = 'sb-${Uri.parse(SupabaseConfig.supabaseUrl).host.split('.').first}-auth-token';
    if (!kIsWeb) return base;
    final entry = '${Uri.base.path}#${Uri.base.fragment}'.toLowerCase();
    if (entry.contains('/rider')) return '$base-rider';
    if (entry.contains('/admin') || entry.contains('/store')) return '$base-admin';
    return base;
  }

  /// Initialize Supabase client
  Future<void> initialize() async {
    if (!SupabaseConfig.isConfigured) {
      _seedSampleOrder('00000000-0000-0000-0000-000000000000');
      debugPrint('[SupabaseService] Supabase credentials not configured. Running in offline/dev mode.');
      return;
    }

    try {
      await Supabase.initialize(
        url: SupabaseConfig.supabaseUrl,
        // ignore: deprecated_member_use
        anonKey: SupabaseConfig.supabaseAnonKey,
        authOptions: FlutterAuthClientOptions(
          localStorage: SharedPreferencesLocalStorage(persistSessionKey: _sessionStorageKey()),
        ),
      );
      _isInitialized = true;
      await _removeSampleOrders();
      debugPrint('[SupabaseService] Supabase successfully connected: ${SupabaseConfig.supabaseUrl}');
      _subscribeInventoryRealtime();
    } catch (e) {
      debugPrint('[SupabaseService] Error initializing Supabase: $e');
      _seedSampleOrder('00000000-0000-0000-0000-000000000000');
    }
  }

  // ==========================================
  // AUTHENTICATION (PRD Section 4.1)
  // ==========================================

  /// Current authenticated user
  User? get currentUser => _isInitialized ? client.auth.currentUser : null;

  /// Stream of authentication state changes
  Stream<AuthState>? get authStateChanges =>
      _isInitialized ? client.auth.onAuthStateChange : null;

  /// Send Phone OTP via Supabase Phone Auth
  Future<void> sendOtp({required String phoneNumber}) async {
    if (!_isInitialized) {
      debugPrint('[SupabaseService] Mock send OTP to $phoneNumber in dev mode');
      return;
    }
    await client.auth.signInWithOtp(phone: phoneNumber);
  }

  /// Verify Phone OTP
  Future<AuthResponse?> verifyOtp({
    required String phoneNumber,
    required String token,
  }) async {
    if (!_isInitialized) {
      debugPrint('[SupabaseService] Mock verify OTP in dev mode');
      return null;
    }
    return await client.auth.verifyOTP(
      phone: phoneNumber,
      token: token,
      type: OtpType.sms,
    );
  }

  /// Logout
  Future<void> signOut() async {
    if (_isInitialized) {
      await client.auth.signOut();
    }
  }

  /// Get Customer Profile from 'profiles' table
  Future<Map<String, dynamic>?> getProfile(String userId) async {
    if (!_isInitialized) return null;
    try {
      final response = await client
          .from('profiles')
          .select()
          .eq('id', userId)
          .maybeSingle();
      return response;
    } catch (e) {
      debugPrint('[SupabaseService] Error fetching profile: $e');
      return null;
    }
  }

  /// Create or Update Customer Profile in 'profiles' table
  Future<void> saveProfile({
    required String userId,
    required String fullName,
    required String phoneNumber,
    String? email,
  }) async {
    if (!_isInitialized) return;
    try {
      await client.from('profiles').upsert(
        {
          'id': userId,
          'full_name': fullName,
          'phone_number': phoneNumber,
          if (email != null && email.isNotEmpty) 'email': email,
          'updated_at': dbTime(DateTime.now()),
        },
        onConflict: 'id',
      );
      debugPrint('[SupabaseService] Profile successfully saved for $userId');
    } catch (e) {
      debugPrint('[SupabaseService] Error saving profile: $e');
      rethrow;
    }
  }

  // ==========================================
  // DYNAMIC CATEGORY & SUBCATEGORY MANAGEMENT (PRD 4.4, 5.4)
  // ==========================================

  static const String _categoriesStorageKey = 'qb_custom_categories_v2';
  static const String _subcategoriesStorageKey = 'qb_custom_subcategories_v2';

  /// Fetch all active categories with their active subcategories
  Future<List<CategoryModel>> getCategories() async {
    final allSubs = await getSubcategories(includeInactive: false);
    final Map<String, List<String>> subsByCat = {};
    for (var s in allSubs) {
      subsByCat.putIfAbsent(s.categoryId, () => []).add(s.name);
    }

    List<CategoryModel> remoteList = [];
    if (_isInitialized) {
      try {
        final response = await client
            .from('categories')
            .select()
            .eq('is_active', true)
            .order('display_order', ascending: true);
        final List<dynamic> data = response as List<dynamic>;
        remoteList = data.map((json) => CategoryModel.fromJson(json as Map<String, dynamic>)).toList();
      } catch (e) {
        debugPrint('[SupabaseService] Remote categories fetch fallback: $e');
      }
    }

    var categories = await _mergeLocalCategories(remoteList, onlyActive: true);

    categories = categories.map((c) {
      final subs = subsByCat[c.id];
      if (subs != null && subs.isNotEmpty) {
        return c.copyWith(subcategories: subs);
      }
      return c;
    }).toList();

    return categories;
  }

  /// Fetch ALL categories (including inactive ones for Admin Panel)
  Future<List<CategoryModel>> getAllCategories() async {
    final allSubs = await getSubcategories(includeInactive: true);
    final Map<String, List<String>> subsByCat = {};
    for (var s in allSubs) {
      subsByCat.putIfAbsent(s.categoryId, () => []).add(s.name);
    }

    List<CategoryModel> remoteList = [];
    if (_isInitialized) {
      try {
        final response = await client
            .from('categories')
            .select()
            .order('display_order', ascending: true);
        final List<dynamic> data = response as List<dynamic>;
        remoteList = data.map((json) => CategoryModel.fromJson(json as Map<String, dynamic>)).toList();
      } catch (e) {
        debugPrint('[SupabaseService] Remote all categories fetch fallback: $e');
      }
    }

    var categories = await _mergeLocalCategories(remoteList, onlyActive: false);

    categories = categories.map((c) {
      final subs = subsByCat[c.id];
      if (subs != null && subs.isNotEmpty) {
        return c.copyWith(subcategories: subs);
      }
      return c;
    }).toList();

    return categories;
  }

  /// Merge remote categories with local storage overrides
  Future<List<CategoryModel>> _mergeLocalCategories(List<CategoryModel> baseList, {required bool onlyActive}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    List<CategoryModel> list = [];
    if (baseList.isNotEmpty) {
      list = List.from(baseList);
    } else {
      list = List.from(MockDataService.categories);
    }

    final rawJson = prefs.getString(_categoriesStorageKey);
    if (rawJson != null && rawJson.isNotEmpty) {
      try {
        final List<dynamic> localList = jsonDecode(rawJson) as List<dynamic>;
        for (var item in localList) {
          final cat = CategoryModel.fromJson(item as Map<String, dynamic>);
          final idx = list.indexWhere((c) => c.id == cat.id || c.slug == cat.slug);
          if (idx != -1) {
            list[idx] = cat;
          } else {
            list.add(cat);
          }
        }
      } catch (e) {
        debugPrint('[SupabaseService] Error parsing local categories: $e');
      }
    }

    if (onlyActive) {
      list = list.where((c) => c.isActive).toList();
    }

    list.sort((a, b) => a.displayOrder.compareTo(b.displayOrder));
    return list;
  }

  Future<void> _saveLocalCategory(CategoryModel category) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    List<Map<String, dynamic>> list = [];
    final rawJson = prefs.getString(_categoriesStorageKey);
    if (rawJson != null && rawJson.isNotEmpty) {
      try {
        list = (jsonDecode(rawJson) as List<dynamic>).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      } catch (_) {}
    }

    final idx = list.indexWhere((e) => e['id'] == category.id || e['slug'] == category.slug);
    if (idx != -1) {
      list[idx] = category.toJson();
    } else {
      list.add(category.toJson());
    }

    await prefs.setString(_categoriesStorageKey, jsonEncode(list));
  }

  Future<void> _deleteLocalCategory(String categoryId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    List<Map<String, dynamic>> list = [];
    final rawJson = prefs.getString(_categoriesStorageKey);
    if (rawJson != null && rawJson.isNotEmpty) {
      try {
        list = (jsonDecode(rawJson) as List<dynamic>).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      } catch (_) {}
    }

    list.removeWhere((e) => e['id'] == categoryId);
    await prefs.setString(_categoriesStorageKey, jsonEncode(list));
  }

  /// Create a new category
  Future<CategoryModel> createCategory({
    required String name,
    required String slug,
    String? imageUrl,
    String? iconName,
    String? colorHex,
    int displayOrder = 0,
    bool isActive = true,
  }) async {
    final newId = 'cat-${DateTime.now().millisecondsSinceEpoch}';
    final category = CategoryModel(
      id: newId,
      name: name,
      slug: slug,
      imageUrl: imageUrl,
      iconName: iconName ?? 'category',
      colorHex: colorHex ?? '#E8F5E9',
      displayOrder: displayOrder,
      isActive: isActive,
      subcategories: const [],
    );

    if (_isInitialized) {
      try {
        await client.from('categories').insert({
          'name': name,
          'slug': slug,
          'image_url': imageUrl,
          'icon_name': iconName ?? 'category',
          'color_hex': colorHex ?? '#E8F5E9',
          'display_order': displayOrder,
          'is_active': isActive,
        });
      } catch (e) {
        debugPrint('[SupabaseService] Note: Category insert into remote DB: $e');
      }
    }

    await _saveLocalCategory(category);
    notifyCategoriesChanged();
    return category;
  }

  /// Update an existing category
  Future<void> updateCategory(CategoryModel category) async {
    if (_isInitialized) {
      try {
        await client.from('categories').update({
          'name': category.name,
          'slug': category.slug,
          'image_url': category.imageUrl,
          'icon_name': category.iconName,
          'color_hex': category.colorHex,
          'display_order': category.displayOrder,
          'is_active': category.isActive,
        }).eq('id', category.id);
      } catch (e) {
        debugPrint('[SupabaseService] Note: Category update in remote DB: $e');
      }
    }

    await _saveLocalCategory(category);
    notifyCategoriesChanged();
  }

  /// Delete a category
  Future<void> deleteCategory(String categoryId) async {
    if (_isInitialized) {
      try {
        await client.from('categories').delete().eq('id', categoryId);
      } catch (e) {
        debugPrint('[SupabaseService] Note: Category delete from remote DB: $e');
      }
    }

    await _deleteLocalCategory(categoryId);
    notifyCategoriesChanged();
  }

  /// Toggle category active status
  Future<void> toggleCategoryStatus(String categoryId, bool isActive) async {
    final all = await getAllCategories();
    final cat = all.where((c) => c.id == categoryId).firstOrNull;
    if (cat != null) {
      await updateCategory(cat.copyWith(isActive: isActive));
    }
  }

  // ==========================================
  // SUBCATEGORY METHODS (PRD 4.4, 5.4)
  // ==========================================

  bool _hasSubcategoriesTable = true;

  /// Fetch subcategories with optional category filtering
  Future<List<SubcategoryModel>> getSubcategories({
    String? categoryId,
    bool includeInactive = false,
  }) async {
    List<SubcategoryModel> remoteList = [];

    if (_isInitialized && _hasSubcategoriesTable) {
      try {
        var query = client.from('subcategories').select();
        if (categoryId != null && categoryId.isNotEmpty) {
          query = query.eq('category_id', categoryId);
        }
        if (!includeInactive) {
          query = query.eq('is_active', true);
        }
        final res = await query.order('display_order', ascending: true);
        final List<dynamic> data = res as List<dynamic>;
        remoteList = data.map((json) => SubcategoryModel.fromJson(json as Map<String, dynamic>)).toList();
      } catch (e) {
        if (e.toString().contains('PGRST205') || e.toString().contains('subcategories')) {
          _hasSubcategoriesTable = false;
        }
        debugPrint('[SupabaseService] Remote subcategories fetch fallback: $e');
      }
    }

    var list = await _mergeLocalSubcategories(remoteList, categoryId: categoryId, onlyActive: !includeInactive);
    return list;
  }

  /// Merge subcategories with local storage overrides
  Future<List<SubcategoryModel>> _mergeLocalSubcategories(
    List<SubcategoryModel> baseList, {
    String? categoryId,
    required bool onlyActive,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    List<SubcategoryModel> list = List.from(baseList);

    // Initial mock seed if list is empty
    if (list.isEmpty) {
      for (var cat in MockDataService.categories) {
        if (categoryId == null || cat.id == categoryId) {
          for (int i = 0; i < cat.subcategories.length; i++) {
            final name = cat.subcategories[i];
            final slug = name.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-');
            list.add(SubcategoryModel(
              id: '${cat.id}-sub-${i + 1}',
              categoryId: cat.id,
              name: name,
              slug: slug,
              displayOrder: i + 1,
              isActive: true,
              createdAt: DateTime.now(),
            ));
          }
        }
      }
    }

    final rawJson = prefs.getString(_subcategoriesStorageKey);
    if (rawJson != null && rawJson.isNotEmpty) {
      try {
        final List<dynamic> localList = jsonDecode(rawJson) as List<dynamic>;
        for (var item in localList) {
          final sub = SubcategoryModel.fromJson(item as Map<String, dynamic>);
          final idx = list.indexWhere((s) => s.id == sub.id || (s.categoryId == sub.categoryId && s.slug == sub.slug));
          if (idx != -1) {
            list[idx] = sub;
          } else {
            list.add(sub);
          }
        }
      } catch (e) {
        debugPrint('[SupabaseService] Error parsing local subcategories: $e');
      }
    }

    if (categoryId != null && categoryId.isNotEmpty) {
      list = list.where((s) => s.categoryId == categoryId).toList();
    }

    if (onlyActive) {
      list = list.where((s) => s.isActive).toList();
    }

    list.sort((a, b) => a.displayOrder.compareTo(b.displayOrder));
    return list;
  }

  Future<void> _saveLocalSubcategory(SubcategoryModel sub) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    List<Map<String, dynamic>> list = [];
    final rawJson = prefs.getString(_subcategoriesStorageKey);
    if (rawJson != null && rawJson.isNotEmpty) {
      try {
        list = (jsonDecode(rawJson) as List<dynamic>).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      } catch (_) {}
    }

    final idx = list.indexWhere((e) => e['id'] == sub.id || (e['category_id'] == sub.categoryId && e['slug'] == sub.slug));
    if (idx != -1) {
      list[idx] = sub.toJson();
    } else {
      list.add(sub.toJson());
    }

    await prefs.setString(_subcategoriesStorageKey, jsonEncode(list));
  }

  Future<void> _deleteLocalSubcategory(String subcategoryId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    List<Map<String, dynamic>> list = [];
    final rawJson = prefs.getString(_subcategoriesStorageKey);
    if (rawJson != null && rawJson.isNotEmpty) {
      try {
        list = (jsonDecode(rawJson) as List<dynamic>).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      } catch (_) {}
    }

    list.removeWhere((e) => e['id'] == subcategoryId);
    await prefs.setString(_subcategoriesStorageKey, jsonEncode(list));
  }

  /// Create a new subcategory
  Future<SubcategoryModel> createSubcategory({
    required String categoryId,
    required String name,
    required String slug,
    String? imageUrl,
    int displayOrder = 0,
    bool isActive = true,
  }) async {
    final newId = 'sub-${DateTime.now().millisecondsSinceEpoch}';
    final sub = SubcategoryModel(
      id: newId,
      categoryId: categoryId,
      name: name,
      slug: slug,
      imageUrl: imageUrl,
      displayOrder: displayOrder,
      isActive: isActive,
      createdAt: DateTime.now(),
    );

    if (_isInitialized) {
      try {
        await client.from('subcategories').insert({
          'category_id': categoryId,
          'name': name,
          'slug': slug,
          'image_url': imageUrl,
          'display_order': displayOrder,
          'is_active': isActive,
        });
      } catch (e) {
        debugPrint('[SupabaseService] Note: Subcategory insert into remote DB: $e');
      }
    }

    await _saveLocalSubcategory(sub);
    notifyCategoriesChanged();
    return sub;
  }

  /// Update an existing subcategory
  Future<void> updateSubcategory(SubcategoryModel subcategory) async {
    if (_isInitialized) {
      try {
        await client.from('subcategories').update({
          'category_id': subcategory.categoryId,
          'name': subcategory.name,
          'slug': subcategory.slug,
          'image_url': subcategory.imageUrl,
          'display_order': subcategory.displayOrder,
          'is_active': subcategory.isActive,
        }).eq('id', subcategory.id);
      } catch (e) {
        debugPrint('[SupabaseService] Note: Subcategory update in remote DB: $e');
      }
    }

    await _saveLocalSubcategory(subcategory);
    notifyCategoriesChanged();
  }

  /// Delete a subcategory
  Future<void> deleteSubcategory(String subcategoryId) async {
    if (_isInitialized) {
      try {
        await client.from('subcategories').delete().eq('id', subcategoryId);
      } catch (e) {
        debugPrint('[SupabaseService] Note: Subcategory delete from remote DB: $e');
      }
    }

    await _deleteLocalSubcategory(subcategoryId);
    notifyCategoriesChanged();
  }

  /// Toggle subcategory active status
  Future<void> toggleSubcategoryStatus(String subcategoryId, bool isActive) async {
    final all = await getSubcategories(includeInactive: true);
    final sub = all.where((s) => s.id == subcategoryId).firstOrNull;
    if (sub != null) {
      await updateSubcategory(sub.copyWith(isActive: isActive));
    }
  }

  /// Upload category or subcategory image to Supabase Storage
  Future<String?> uploadCategoryImage({
    required Uint8List bytes,
    required String fileName,
  }) async {
    if (!_isInitialized) {
      final b64 = base64Encode(bytes);
      return 'data:image/png;base64,$b64';
    }

    try {
      final ext = fileName.split('.').last.toLowerCase();
      final mimeType = ext == 'png' ? 'image/png' : 'image/jpeg';
      final cleanName = fileName.replaceAll(RegExp(r'[^a-zA-Z0-9_\.-]'), '_');
      final storagePath = '${DateTime.now().millisecondsSinceEpoch}_$cleanName';

      await client.storage.from('categories').uploadBinary(
        storagePath,
        bytes,
        fileOptions: FileOptions(upsert: true, contentType: mimeType),
      );

      final publicUrl = client.storage.from('categories').getPublicUrl(storagePath);
      return publicUrl;
    } catch (e) {
      debugPrint('[SupabaseService] Note: Supabase Storage upload fallback to data URI: $e');
      final b64 = base64Encode(bytes);
      return 'data:image/png;base64,$b64';
    }
  }

  /// Fetch promotional banners
  Future<List<BannerModel>> getBanners() async {
    if (!_isInitialized) {
      return MockDataService.banners;
    }

    try {
      final response = await client
          .from('banners')
          .select()
          .eq('is_active', true)
          .order('display_order', ascending: true);

      final List<dynamic> data = response as List<dynamic>;
      if (data.isEmpty) return MockDataService.banners;

      return data.map((json) => BannerModel.fromJson(json as Map<String, dynamic>)).toList();
    } catch (e) {
      debugPrint('[SupabaseService] Error fetching banners, using fallback: $e');
      return MockDataService.banners;
    }
  }

  bool _usingDemoCatalog = false;

  /// True when the product list is the built-in demo catalog because Supabase
  /// returned nothing (offline, or the catalog migration not applied yet).
  bool get usingDemoCatalog => _usingDemoCatalog;

  /// Fetch products with optional category filtering
  Future<List<ProductModel>> getProducts({String? categoryId}) async {
    List<ProductModel> list = [];
    if (_isInitialized) {
      try {
        var query = client
            .from('products')
            .select('*, brands(name), product_variants(*)')
            .eq('is_active', true);

        if (categoryId != null) {
          query = query.eq('category_id', categoryId);
        }

        final response = await query;
        final List<dynamic> data = response as List<dynamic>;
        if (data.isNotEmpty) {
          list = data.map((json) {
            final map = json as Map<String, dynamic>;
            final variantsRaw = map['product_variants'] as List<dynamic>? ?? [];
            map['variants'] = variantsRaw;
            return ProductModel.fromJson(map);
          }).toList();
        }
      } catch (e) {
        debugPrint('[SupabaseService] Error fetching products, using fallback: $e');
      }
    }

    if (list.isEmpty) {
      list = List.from(MockDataService.products);
      if (categoryId != null) {
        list = list.where((p) => p.categoryId == categoryId).toList();
      }
    }

    // Stock values come straight from Supabase. The demo catalog above is only
    // a fallback for when Supabase cannot be reached (offline / dev mode).
    _usingDemoCatalog = list.isNotEmpty && list.first.id.startsWith('prod-');

    // Keep MockDataService in sync
    for (final p in list) {
      final idx = MockDataService.products.indexWhere((m) => m.id == p.id || m.name == p.name);
      if (idx != -1) {
        MockDataService.products[idx] = p;
      }
    }

    return list;
  }

  // ==========================================
  // ADDRESSES (PRD Section 4.2 & 4.8)
  // Centered around 500090, Hyderabad, Telangana
  // ==========================================

  static const String _addressesStorageKey = 'qb_custom_addresses_v2';

  Future<List<AddressModel>> getUserAddresses(String userId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    List<AddressModel> list = [];

    // 1. Try remote Supabase DB if initialized
    if (_isInitialized && _isUuid(userId)) {
      try {
        final response = await client
            .from('user_addresses')
            .select()
            .eq('user_id', userId)
            .order('created_at', ascending: false);

        final List<dynamic> data = response as List<dynamic>;
        if (data.isNotEmpty) {
          list = data.map((json) => AddressModel.fromJson(json as Map<String, dynamic>)).toList();
        }
      } catch (e) {
        debugPrint('[SupabaseService] Error fetching addresses: $e');
      }
    }

    // 2. Default seed addresses centered around 500090 (Telangana)
    if (list.isEmpty) {
      list = [
        AddressModel(
          id: 'addr-500090-home',
          userId: userId,
          type: 'Home',
          flatHouseNumber: 'Flat 301, Sri Sai Residency',
          areaStreet: 'Road No. 1, Pragathi Nagar',
          landmark: 'Near Pragathi Nagar Lake',
          city: 'Hyderabad',
          state: 'Telangana',
          pincode: '500090',
          latitude: 17.5186,
          longitude: 78.3845,
          isDefault: true,
        ),
        AddressModel(
          id: 'addr-500072-work',
          userId: userId,
          type: 'Work',
          flatHouseNumber: 'Office 4B, KPHB 7th Phase',
          areaStreet: 'Main Commercial Road, Kukatpally',
          landmark: 'Beside Forum Sujana Mall',
          city: 'Hyderabad',
          state: 'Telangana',
          pincode: '500072',
          latitude: 17.4933,
          longitude: 78.3995,
          isDefault: false,
        ),
        AddressModel(
          id: 'addr-500034-other',
          userId: userId,
          type: 'Other',
          flatHouseNumber: 'Plot 102, Road No. 12',
          areaStreet: 'Banjara Hills',
          landmark: 'Near City Center Mall',
          city: 'Hyderabad',
          state: 'Telangana',
          pincode: '500034',
          latitude: 17.4156,
          longitude: 78.4350,
          isDefault: false,
        ),
      ];
    }

    // 3. Merge locally persisted user addresses
    final raw = prefs.getString(_addressesStorageKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final List<dynamic> localJson = jsonDecode(raw);
        final localList = localJson.map((e) => AddressModel.fromJson(e as Map<String, dynamic>)).toList();
        for (final item in localList) {
          final idx = list.indexWhere((a) => a.id == item.id);
          if (idx != -1) {
            list[idx] = item;
          } else {
            list.insert(0, item);
          }
        }
      } catch (_) {}
    }

    return list;
  }

  Future<AddressModel> saveAddress(AddressModel address) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    List<Map<String, dynamic>> localList = [];
    final raw = prefs.getString(_addressesStorageKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        localList = (jsonDecode(raw) as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      } catch (_) {}
    }

    final idx = localList.indexWhere((e) => e['id'] == address.id);
    if (idx != -1) {
      localList[idx] = address.toJson();
    } else {
      localList.insert(0, address.toJson());
    }
    await prefs.setString(_addressesStorageKey, jsonEncode(localList));

    if (_isInitialized) {
      try {
        final data = {
          'user_id': address.userId,
          'address_type': address.type,
          'address_line1': address.flatHouseNumber,
          'address_line2': address.areaStreet,
          if (address.landmark != null && address.landmark!.isNotEmpty) 'landmark': address.landmark,
          'city': address.city,
          'state': address.state,
          'pincode': address.pincode,
          if (address.latitude != null) 'latitude': address.latitude,
          if (address.longitude != null) 'longitude': address.longitude,
          'is_default': address.isDefault,
        };

        final response = await client.from('user_addresses').insert(data).select().single();
        return AddressModel.fromJson(response);
      } catch (e) {
        debugPrint('[SupabaseService] Error saving address to remote DB: $e');
      }
    }

    return address;
  }

  // ==========================================
  // GEOFENCING & SERVICEABILITY ENGINE (PRD 4.2 & 5.12)
  // Centered around 500090 (Nizampet, Telangana)
  // ==========================================

  static const String _deliveryAreasStorageKey = 'qb_custom_delivery_areas_v1';
  List<DeliveryAreaModel> _localDeliveryAreas = [];

  /// Fetch all active delivery areas (or all for admin configuration)
  Future<List<DeliveryAreaModel>> getDeliveryAreas({bool onlyActive = true}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();

    List<DeliveryAreaModel> list = [];

    // 1. Try remote Supabase DB if initialized
    if (_isInitialized) {
      try {
        final query = client.from('delivery_areas').select().order('estimated_delivery_mins', ascending: true);
        final response = await query;
        final List<dynamic> data = response as List<dynamic>;
        if (data.isNotEmpty) {
          list = data.map((json) => DeliveryAreaModel.fromJson(json as Map<String, dynamic>)).toList();
        }
      } catch (e) {
        debugPrint('[SupabaseService] Remote delivery areas fallback: $e');
      }
    }

    // 2. Default seed areas centered around 500090 (Nizampet, Telangana)
    if (list.isEmpty) {
      list = List.from(DarkStoreConfig.defaultAreas);
    }

    // 3. Merge locally persisted overrides
    final raw = prefs.getString(_deliveryAreasStorageKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final List<dynamic> localJson = jsonDecode(raw);
        final localList = localJson.map((e) => DeliveryAreaModel.fromJson(e as Map<String, dynamic>)).toList();
        for (final item in localList) {
          final idx = list.indexWhere((a) => a.id == item.id || a.pincode == item.pincode);
          if (idx != -1) {
            list[idx] = item;
          } else {
            list.add(item);
          }
        }
      } catch (_) {}
    }

    _localDeliveryAreas = list;

    if (onlyActive) {
      return list.where((a) => a.isActive).toList();
    }
    return list;
  }

  /// Check serviceability for a given pincode or GPS coordinates against Dark Store 500090
  Future<ServiceabilityResult> checkServiceability({
    String? pincode,
    double? lat,
    double? lng,
    String? addressText,
  }) async {
    final areas = await getDeliveryAreas(onlyActive: true);

    String cleanPincode = (pincode ?? '').trim();
    if (cleanPincode.isEmpty && addressText != null) {
      final pinMatch = RegExp(r'\b(500\d{3}|50\d{4}|\d{6})\b').firstMatch(addressText);
      if (pinMatch != null) {
        cleanPincode = pinMatch.group(0)!;
      }
    }

    // 1. Direct match against active delivery areas by pincode
    if (cleanPincode.isNotEmpty) {
      final matchedArea = areas.where((a) => a.pincode == cleanPincode).firstOrNull;
      if (matchedArea != null) {
        double? distance;
        if (lat != null && lng != null) {
          distance = DarkStoreConfig.calculateDistanceKm(
            DarkStoreConfig.storeLatitude,
            DarkStoreConfig.storeLongitude,
            lat,
            lng,
          );
        } else {
          distance = DarkStoreConfig.calculateDistanceKm(
            DarkStoreConfig.storeLatitude,
            DarkStoreConfig.storeLongitude,
            matchedArea.latitude,
            matchedArea.longitude,
          );
        }
        return ServiceabilityResult.serviceable(matchedArea, distance);
      }
    }

    // 2. Coordinate-based geofence check (Haversine formula within 5.5 km of 500090)
    if (lat != null && lng != null) {
      final distance = DarkStoreConfig.calculateDistanceKm(
        DarkStoreConfig.storeLatitude,
        DarkStoreConfig.storeLongitude,
        lat,
        lng,
      );

      if (distance <= DarkStoreConfig.maxServiceRadiusKm) {
        // Find closest delivery area
        final sorted = List<DeliveryAreaModel>.from(areas);
        sorted.sort((a, b) {
          final distA = DarkStoreConfig.calculateDistanceKm(lat, lng, a.latitude, a.longitude);
          final distB = DarkStoreConfig.calculateDistanceKm(lat, lng, b.latitude, b.longitude);
          return distA.compareTo(distB);
        });

        final closest = sorted.isNotEmpty ? sorted.first : DarkStoreConfig.defaultAreas.first;
        return ServiceabilityResult.serviceable(closest, distance);
      } else {
        return ServiceabilityResult.unserviceable(cleanPincode.isEmpty ? 'Location' : cleanPincode, distance);
      }
    }

    return ServiceabilityResult.unserviceable(cleanPincode.isEmpty ? 'Unknown' : cleanPincode);
  }

  /// Update delivery area parameters (ETA, fee, min order value, active status)
  Future<void> updateDeliveryArea(DeliveryAreaModel area) async {
    final areas = await getDeliveryAreas(onlyActive: false);
    final idx = areas.indexWhere((a) => a.id == area.id || a.pincode == area.pincode);
    if (idx != -1) {
      areas[idx] = area;
    } else {
      areas.add(area);
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    await prefs.setString(_deliveryAreasStorageKey, jsonEncode(areas.map((a) => a.toJson()).toList()));

    if (_isInitialized) {
      try {
        await client.from('delivery_areas').upsert(area.toJson(), onConflict: 'pincode');
      } catch (e) {
        debugPrint('[SupabaseService] Remote delivery area update fallback: $e');
      }
    }

    notifyServiceabilityChanged();
  }

  /// Toggle area serviceability (e.g. pause for rain surge or night curfew)
  Future<void> toggleDeliveryArea(String areaId, bool isActive) async {
    final areas = await getDeliveryAreas(onlyActive: false);
    final area = areas.where((a) => a.id == areaId || a.pincode == areaId).firstOrNull;
    if (area != null) {
      await updateDeliveryArea(area.copyWith(isActive: isActive));
    }
  }

  // ==========================================
  // ORDERS (PRD Sections 4.9 & 4.10)
  // ==========================================

  Future<OrderModel?> createOrder({
    required String userId,
    required AddressModel address,
    required List<CartItemModel> items,
    required double itemTotal,
    required double deliveryFee,
    required double packagingFee,
    required double tipAmount,
    required double couponDiscount,
    required double grandTotal,
    required String paymentMethod,
    String? deliveryInstructions,
  }) async {
    final orderNum = 'QB-${DateTime.now().millisecondsSinceEpoch.toString().substring(7)}';
    final validUserId = _isUuid(userId) ? userId : '00000000-0000-0000-0000-000000000000';
    final otp = '${1000 + (DateTime.now().millisecond * 9) % 9000}';

    if (!_isInitialized) {
      // Offline demo mode: there is no database, so no stock is reserved.
      final mockOrder = OrderModel(
        id: 'mock-order-${DateTime.now().millisecondsSinceEpoch}',
        orderNumber: orderNum,
        userId: validUserId,
        address: address,
        items: items,
        itemTotal: itemTotal,
        discountAmount: couponDiscount,
        deliveryFee: deliveryFee,
        packagingFee: packagingFee,
        tipAmount: tipAmount,
        grandTotal: grandTotal,
        paymentMethod: paymentMethod,
        paymentStatus: paymentMethod == 'cod' ? 'pending' : 'completed',
        status: OrderStatus.placed,
        deliveryOtp: otp,
        deliveryInstructions: deliveryInstructions,
      );
      _localOrders.insert(0, mockOrder);
      await _persistCustomOrders();
      _notifyOrdersChanged();
      return mockOrder;
    }

    final encodedInstructions = _encodeItemsInInstructions(deliveryInstructions, items);
    if (client.auth.currentUser == null) {
      throw const InventoryException('SIGN_IN_REQUIRED', 'Please sign in to place your order.');
    }

    // One database transaction creates the order, its lines and the stock
    // reservations. If any item is short, nothing is saved.
    final Map<String, dynamic> orderRes;
    try {
      final res = await client.rpc('place_order', params: {
        'p_order': {
          'order_number': orderNum,
          'address_id': address.id,
          'item_total': double.parse(itemTotal.toStringAsFixed(2)),
          'discount_amount': couponDiscount,
          'delivery_fee': deliveryFee,
          'taxes': packagingFee,
          'grand_total': grandTotal,
          // Saved as the order's checkout tip (whole rupees, max ₹500, checked by the database).
          if (tipAmount > 0) 'tip_amount': tipAmount.round(),
          'payment_method': paymentMethod,
          'payment_status': paymentMethod == 'cod' ? 'pending' : 'captured',
          'delivery_otp': otp,
          'delivery_instructions': encodedInstructions,
        },
        'p_items': items
            .map((i) => {
                  'variant_id': i.variant.id,
                  if (i.variant.sku != null && i.variant.sku!.isNotEmpty) 'sku': i.variant.sku,
                  'quantity': i.quantity,
                })
            .toList(),
      });
      orderRes = Map<String, dynamic>.from(res as Map);
    } on PostgrestException catch (e) {
      debugPrint('[SupabaseService] place_order refused: ${e.message} ${e.details}');
      throw _inventoryError(e) ?? Exception('Could not place your order. Please try again.');
    }

    final createdOrder = OrderModel.fromJson(orderRes, items: items, address: address);
    _localOrders.insert(0, createdOrder);
    await _persistCustomOrders();
    _notifyOrdersChanged();
    notifyInventoryChanged();
    return createdOrder;
  }

  /// Turns a refusal from a database order / rider rule into a readable error.
  InventoryException? _orderError(PostgrestException e) => _inventoryError(e);

  /// Turns a refusal from the database stock engine into a readable error.
  InventoryException? _inventoryError(PostgrestException e) {
    if (!InventoryException.isInventoryCode(e.message)) return null;
    final details = e.details;
    return InventoryException.fromDatabase(e.message, details?.toString(), hint: e.hint);
  }

  // ==========================================
  // FETCH USER ORDERS (PRD Section 4.10)
  // ==========================================

  bool _isUuid(String str) {
    return RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$').hasMatch(str.trim());
  }

  // Polling readers (Admin board, Rider app) re-load shared storage every
  // second. A read that lands while this device is mid-write would load the
  // *old* copy and clobber the newer in-memory state, so loads are skipped
  // while a write is in flight (memory is newer and is about to be saved).
  int _orderWritesInFlight = 0;

  Future<void> _persistCustomOrders() async {
    _orderWritesInFlight++; // synchronous: callers mutate memory right before this
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      // Built-in demo orders are persisted too: they can be assigned to riders,
      // and rider fields only reach other tabs through this JSON (status alone
      // syncs via the qb_status_* keys). The loader de-duplicates by id.
      final customOrders = _localOrders.map((o) {
        final encodedInstructions = _encodeItemsInInstructions(o.deliveryInstructions, o.items);
        return o.copyWith(deliveryInstructions: encodedInstructions).toJson();
      }).toList();
      await prefs.setString('qb_custom_orders_json', jsonEncode(customOrders));
      for (final o in _localOrders) {
        final cleanNum = o.orderNumber.replaceAll('#', '').trim();
        await prefs.setString('qb_status_${o.id}', o.status.value);
        await prefs.setString('qb_status_${o.orderNumber}', o.status.value);
        await prefs.setString('qb_status_$cleanNum', o.status.value);
        await prefs.setString('qb_status_#$cleanNum', o.status.value);

        if (o.cancellationReason != null) {
          await prefs.setString('qb_cancel_reason_${o.id}', o.cancellationReason!);
          await prefs.setString('qb_cancel_reason_${o.orderNumber}', o.cancellationReason!);
          await prefs.setString('qb_cancel_reason_$cleanNum', o.cancellationReason!);
          await prefs.setString('qb_cancel_reason_#$cleanNum', o.cancellationReason!);
        }
        if (o.cancelledBy != null) {
          await prefs.setString('qb_cancelled_by_${o.id}', o.cancelledBy!);
          await prefs.setString('qb_cancelled_by_${o.orderNumber}', o.cancelledBy!);
          await prefs.setString('qb_cancelled_by_$cleanNum', o.cancelledBy!);
          await prefs.setString('qb_cancelled_by_#$cleanNum', o.cancelledBy!);
        }
        if (o.cancelledAt != null) {
          final cat = o.cancelledAt!.toIso8601String();
          await prefs.setString('qb_cancelled_at_${o.id}', cat);
          await prefs.setString('qb_cancelled_at_${o.orderNumber}', cat);
          await prefs.setString('qb_cancelled_at_$cleanNum', cat);
          await prefs.setString('qb_cancelled_at_#$cleanNum', cat);
        }
        if (o.refundStatus != null) {
          await prefs.setString('qb_refund_status_${o.id}', o.refundStatus!);
          await prefs.setString('qb_refund_status_${o.orderNumber}', o.refundStatus!);
          await prefs.setString('qb_refund_status_$cleanNum', o.refundStatus!);
          await prefs.setString('qb_refund_status_#$cleanNum', o.refundStatus!);
        }
        if (o.paymentStatus.isNotEmpty) {
          await prefs.setString('qb_payment_status_${o.id}', o.paymentStatus);
          await prefs.setString('qb_payment_status_${o.orderNumber}', o.paymentStatus);
          await prefs.setString('qb_payment_status_$cleanNum', o.paymentStatus);
          await prefs.setString('qb_payment_status_#$cleanNum', o.paymentStatus);
        }
      }
    } catch (e) {
      debugPrint('[SupabaseService] Error persisting custom orders: $e');
    } finally {
      _orderWritesInFlight--;
    }
  }

  void _loadCustomOrdersFromPrefs(SharedPreferences prefs) {
    if (_orderWritesInFlight > 0) return; // memory is newer; see _persistCustomOrders
    try {
      final raw = prefs.getString('qb_custom_orders_json');
      if (raw != null && raw.isNotEmpty) {
        final List<dynamic> list = jsonDecode(raw);
        for (final item in list) {
          final map = item as Map<String, dynamic>;
          final (items, cleanInstructions) = _extractItemsAndInstructions(map);
          final mapCopy = Map<String, dynamic>.from(map);
          mapCopy['delivery_instructions'] = cleanInstructions;
          final order = OrderModel.fromJson(mapCopy, items: items);
          if (_isInitialized && _isSampleOrder(order.id)) continue;
          final cleanNum = order.orderNumber.replaceAll('#', '').trim();
          final idx = _localOrders.indexWhere((o) {
            final oClean = o.orderNumber.replaceAll('#', '').trim();
            return o.id == order.id ||
                o.orderNumber == order.orderNumber ||
                oClean == cleanNum;
          });
          if (idx == -1) {
            _localOrders.insert(0, order);
          } else {
            // A rider declined this order in another tab: the persisted copy
            // has no rider and a tombstone marks the un-assignment as intended,
            // so drop the stale rider instead of keeping it via `??` below.
            if (order.riderId == null &&
                _localOrders[idx].riderId != null &&
                prefs.containsKey('$_riderUnassignedKeyPrefix${order.id}')) {
              _localOrders[idx] = _localOrders[idx].copyWith(clearRiderAssignment: true);
            }
            _localOrders[idx] = _localOrders[idx].copyWith(
              status: order.status,
              cancelledBy: order.cancelledBy ?? _localOrders[idx].cancelledBy,
              cancellationReason: order.cancellationReason ?? _localOrders[idx].cancellationReason,
              cancelledAt: order.cancelledAt ?? _localOrders[idx].cancelledAt,
              refundStatus: order.refundStatus ?? _localOrders[idx].refundStatus,
              paymentStatus: order.paymentStatus.isNotEmpty ? order.paymentStatus : _localOrders[idx].paymentStatus,
              riderId: order.riderId ?? _localOrders[idx].riderId,
              riderName: order.riderName ?? _localOrders[idx].riderName,
              riderPhone: order.riderPhone ?? _localOrders[idx].riderPhone,
              riderVehicleNumber: order.riderVehicleNumber ?? _localOrders[idx].riderVehicleNumber,
              deliveryStage: order.deliveryStage ?? _localOrders[idx].deliveryStage,
              assignedAt: order.assignedAt ?? _localOrders[idx].assignedAt,
              pickedUpAt: order.pickedUpAt ?? _localOrders[idx].pickedUpAt,
              deliveredAt: order.deliveredAt ?? _localOrders[idx].deliveredAt,
              otpAttempts: order.otpAttempts > 0 ? order.otpAttempts : _localOrders[idx].otpAttempts,
              otpExpiresAt: order.otpExpiresAt ?? _localOrders[idx].otpExpiresAt,
              items: _localOrders[idx].items.isEmpty && order.items.isNotEmpty ? order.items : _localOrders[idx].items,
            );
          }
        }
      }
    } catch (e) {
      debugPrint('[SupabaseService] Error loading custom orders from prefs: $e');
    }
  }

  OrderModel _syncOrderWithLatestStatus(OrderModel order, SharedPreferences prefs) {
    if (_orderWritesInFlight > 0) return order; // memory is newer; see _persistCustomOrders
    final cleanNum = order.orderNumber.replaceAll('#', '').trim();
    final savedStatus = prefs.getString('qb_status_${order.id}') ??
        prefs.getString('qb_status_${order.orderNumber}') ??
        prefs.getString('qb_status_$cleanNum') ??
        prefs.getString('qb_status_#$cleanNum');
    final reason = prefs.getString('qb_cancel_reason_${order.id}') ??
        prefs.getString('qb_cancel_reason_${order.orderNumber}') ??
        prefs.getString('qb_cancel_reason_$cleanNum') ??
        prefs.getString('qb_cancel_reason_#$cleanNum') ??
        order.cancellationReason;
    final by = prefs.getString('qb_cancelled_by_${order.id}') ??
        prefs.getString('qb_cancelled_by_${order.orderNumber}') ??
        prefs.getString('qb_cancelled_by_$cleanNum') ??
        prefs.getString('qb_cancelled_by_#$cleanNum') ??
        order.cancelledBy;
    final atStr = prefs.getString('qb_cancelled_at_${order.id}') ??
        prefs.getString('qb_cancelled_at_${order.orderNumber}') ??
        prefs.getString('qb_cancelled_at_$cleanNum') ??
        prefs.getString('qb_cancelled_at_#$cleanNum');
    final refund = prefs.getString('qb_refund_status_${order.id}') ??
        prefs.getString('qb_refund_status_${order.orderNumber}') ??
        prefs.getString('qb_refund_status_$cleanNum') ??
        prefs.getString('qb_refund_status_#$cleanNum') ??
        order.refundStatus;
    final payStatus = prefs.getString('qb_payment_status_${order.id}') ??
        prefs.getString('qb_payment_status_${order.orderNumber}') ??
        prefs.getString('qb_payment_status_$cleanNum') ??
        prefs.getString('qb_payment_status_#$cleanNum') ??
        order.paymentStatus;

    final latestStatus = savedStatus != null ? OrderStatusExtension.fromString(savedStatus) : order.status;
    final parsedAt = atStr != null ? parseDbTime(atStr) : order.cancelledAt;

    return order.copyWith(
      status: latestStatus,
      cancellationReason: reason,
      cancelledBy: by,
      cancelledAt: parsedAt,
      refundStatus: refund,
      paymentStatus: payStatus,
    );
  }

  /// Merges database orders into the browser's local order list.
  ///
  /// The database is the source of truth for every order it holds: its status,
  /// delivery stage and rider replace the local copy, and any status this
  /// browser saved earlier for that order is dropped. (Previously the saved
  /// status won, so a delivery completed in another browser or Incognito
  /// window — which has its own storage — never showed up here.) Saved
  /// overrides still apply to browser-only orders (offline/demo mode).
  List<OrderModel> _mergeDatabaseOrders(List<OrderModel> dbOrders, SharedPreferences? prefs) {
    bool same(OrderModel a, OrderModel b) =>
        a.id == b.id || a.orderNumber.replaceAll('#', '').trim() == b.orderNumber.replaceAll('#', '').trim();

    bool differs(OrderModel a, OrderModel b) =>
        a.status != b.status ||
        a.deliveryStage != b.deliveryStage ||
        a.riderId != b.riderId ||
        a.pickedUpAt != b.pickedUpAt ||
        a.deliveredAt != b.deliveredAt ||
        a.paymentStatus != b.paymentStatus ||
        a.replacementFor != b.replacementFor ||
        a.originalOrderNumber != b.originalOrderNumber;

    final writing = _orderWritesInFlight > 0;
    var changed = false;
    final merged = <OrderModel>[];
    for (final local in _localOrders) {
      if (dbOrders.any((o) => same(o, local))) continue;
      merged.add(prefs != null ? _syncOrderWithLatestStatus(local, prefs) : local);
    }
    for (final o in dbOrders) {
      _knownDbOrders[o.id] = o;
      final i = _localOrders.indexWhere((l) => same(o, l));
      final local = i == -1 ? null : _localOrders[i];
      // Keep the local item list only when the database row came without items.
      final fresh = local != null && o.items.isEmpty && local.items.isNotEmpty ? o.copyWith(items: local.items) : o;
      if (local != null && !writing && differs(local, fresh)) {
        _localOrders[i] = fresh;
        if (prefs != null) _forgetSavedOrderState(prefs, fresh);
        changed = true;
      }
      merged.add(fresh);
    }
    if (changed) {
      // Overwrite this browser's saved copy too; otherwise the next poll
      // reloads the old status from storage (e.g. "waiting for rider to
      // accept" after the rider already picked the order up elsewhere).
      unawaited(_persistCustomOrders());
      _notifyOrdersChanged();
    }
    merged.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return merged;
  }

  void _forgetSavedOrderState(SharedPreferences prefs, OrderModel o) {
    final clean = o.orderNumber.replaceAll('#', '').trim();
    for (final prefix in const ['qb_status_', 'qb_cancel_reason_', 'qb_cancelled_by_', 'qb_cancelled_at_',
        'qb_refund_status_', 'qb_payment_status_']) {
      for (final k in {o.id, o.orderNumber, clean, '#$clean'}) {
        if (prefs.containsKey('$prefix$k')) prefs.remove('$prefix$k');
      }
    }
  }

  Future<List<OrderModel>> getUserOrders(String userId) async {
    if (_localOrders.isEmpty) {
      _seedSampleOrder(userId);
    }

    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
      await prefs.reload(); // CRITICAL FOR FLUTTER WEB: Forces reload from window.localStorage!
      _loadCustomOrdersFromPrefs(prefs);
    } catch (_) {}

    // 1. Sync local orders with shared storage (for immediate cross-tab updates)
    if (prefs != null) {
      for (int i = 0; i < _localOrders.length; i++) {
        _localOrders[i] = _syncOrderWithLatestStatus(_localOrders[i], prefs);
      }
    }

    if (!_isInitialized) {
      return List<OrderModel>.from(_localOrders);
    }

    final isUuid = RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$').hasMatch(userId);
    if (!isUuid) {
      return List<OrderModel>.from(_localOrders);
    }

    try {
      final response = await client
          .from('orders')
          .select('*, order_items(*)')
          .eq('user_id', userId)
          .order('created_at', ascending: false);

      final List<dynamic> data = response as List<dynamic>;
      if (data.isEmpty) {
        return List<OrderModel>.from(_localOrders);
      }

      final dbOrders = data.map((json) {
        final map = json as Map<String, dynamic>;
        final (items, cleanInstructions) = _extractItemsAndInstructions(map);
        final mapCopy = Map<String, dynamic>.from(map);
        mapCopy['delivery_instructions'] = cleanInstructions;
        return OrderModel.fromJson(mapCopy, items: items);
      }).toList();

      return _mergeDatabaseOrders(dbOrders, prefs);
    } catch (e) {
      debugPrint('[SupabaseService] Error fetching orders: $e');
      return List<OrderModel>.from(_localOrders);
    }
  }

  String _encodeItemsInInstructions(String? note, List<CartItemModel> items) {
    final cleanNote = (note ?? '').trim();
    if (items.isEmpty) return cleanNote;

    try {
      final itemsList = items.map((i) => {
        'product_id': i.product.id,
        'product_name': i.product.name,
        'brand': i.product.brand,
        'category_id': i.product.categoryId,
        'image_url': i.product.imageUrl,
        'variant_id': i.variant.id,
        'variant_unit': i.variant.unit,
        'unit_price': i.variant.sellingPrice,
        'quantity': i.quantity,
        'total_price': i.totalPrice,
      }).toList();

      final payload = jsonEncode(itemsList);
      if (cleanNote.isEmpty) {
        return '[QB_ITEMS_PAYLOAD]$payload[/QB_ITEMS_PAYLOAD]';
      }
      return '$cleanNote\n[QB_ITEMS_PAYLOAD]$payload[/QB_ITEMS_PAYLOAD]';
    } catch (e) {
      debugPrint('[SupabaseService] Error encoding items payload: $e');
      return cleanNote;
    }
  }

  (String, List<CartItemModel>) _decodeItemsFromInstructions(String? raw) {
    if (raw == null || raw.trim().isEmpty) return ('', []);

    final regex = RegExp(r'\[QB_ITEMS_PAYLOAD\](.*?)\[/QB_ITEMS_PAYLOAD\]', dotAll: true);
    final match = regex.firstMatch(raw);
    final cleanNote = raw.replaceAll(regex, '').trim();

    if (match == null) return (cleanNote, []);

    try {
      final jsonStr = match.group(1);
      if (jsonStr == null || jsonStr.isEmpty) return (cleanNote, []);

      final List<dynamic> list = jsonDecode(jsonStr);
      final items = list.map((itemJson) {
        final iMap = itemJson as Map<String, dynamic>;
        final productName = iMap['product_name'] as String? ?? 'Item';
        final variantUnit = iMap['variant_unit'] as String? ?? '1 unit';
        final unitPrice = (iMap['unit_price'] as num?)?.toDouble() ?? 50.0;
        final quantity = (iMap['quantity'] as num?)?.toInt() ?? 1;
        final imgUrl = iMap['image_url'] as String? ?? 'https://images.unsplash.com/photo-1542838132-92c53300491e?w=500';
        final prodId = iMap['product_id'] as String? ?? 'p-item';
        final varId = iMap['variant_id'] as String? ?? 'v-item';

        final matchedProduct = MockDataService.products.firstWhere(
          (p) => p.name.toLowerCase() == productName.toLowerCase() || p.id == prodId,
          orElse: () => ProductModel(
            id: prodId,
            name: productName,
            brand: iMap['brand'] as String? ?? 'Quick Basket',
            description: productName,
            categoryId: iMap['category_id'] as String? ?? 'cat-1',
            imageUrl: imgUrl,
            variants: [
              ProductVariant(
                id: varId,
                productId: prodId,
                unit: variantUnit,
                mrp: unitPrice,
                sellingPrice: unitPrice,
                stockQuantity: 100,
              ),
            ],
          ),
        );

        final matchedVariant = matchedProduct.variants.firstWhere(
          (v) => v.unit == variantUnit,
          orElse: () => matchedProduct.defaultVariant,
        );

        return CartItemModel(
          product: matchedProduct,
          variant: matchedVariant,
          quantity: quantity,
        );
      }).toList();

      return (cleanNote, items);
    } catch (e) {
      debugPrint('[SupabaseService] Error decoding items payload: $e');
      return (cleanNote, []);
    }
  }

  List<CartItemModel> _generateFallbackItemsForValue(double totalValue) {
    final products = MockDataService.products;
    if (products.isEmpty) return [];

    final list = <CartItemModel>[];
    double remaining = totalValue > 0 ? totalValue : 50.0;

    for (final prod in products) {
      if (remaining <= 0) break;
      final v = prod.defaultVariant;
      if (v.sellingPrice <= remaining || list.isEmpty) {
        final qty = (remaining / v.sellingPrice).clamp(1, 2).toInt();
        list.add(CartItemModel(product: prod, variant: v, quantity: qty));
        remaining -= (v.sellingPrice * qty);
      }
    }
    return list;
  }

  (List<CartItemModel>, String?) _extractItemsAndInstructions(Map<String, dynamic> map) {
    final rawItems = map['order_items'] as List<dynamic>? ?? [];
    List<CartItemModel> items = [];

    if (rawItems.isNotEmpty) {
      items = rawItems.map((itemJson) {
        final iMap = itemJson as Map<String, dynamic>;
        final productName = iMap['product_name'] as String? ?? 'Item';
        final variantUnit = iMap['variant_unit'] as String? ?? '1 unit';
        final unitPrice = (iMap['unit_price'] as num?)?.toDouble() ?? 50.0;
        final quantity = (iMap['quantity'] as num?)?.toInt() ?? 1;

        final matchedProduct = MockDataService.products.firstWhere(
          (p) => p.name.toLowerCase() == productName.toLowerCase(),
          orElse: () {
            final prodId = 'p-${iMap['variant_id'] ?? 'default'}';
            return ProductModel(
              id: prodId,
              name: productName,
              brand: 'Quick Basket',
              description: productName,
              categoryId: 'c1',
              imageUrl: 'https://images.unsplash.com/photo-1542838132-92c53300491e?w=500',
              variants: [
                ProductVariant(
                  id: iMap['variant_id'] as String? ?? 'v1',
                  productId: prodId,
                  unit: variantUnit,
                  mrp: unitPrice,
                  sellingPrice: unitPrice,
                  stockQuantity: 100,
                ),
              ],
            );
          },
        );

        final matchedVariant = matchedProduct.variants.firstWhere(
          (v) => v.unit == variantUnit,
          orElse: () => matchedProduct.defaultVariant,
        );

        return CartItemModel(
          product: matchedProduct,
          variant: matchedVariant,
          quantity: quantity,
        );
      }).toList();
    }

    // Check payload in instructions
    final rawInstructions = map['delivery_instructions'] as String?;
    final (cleanInstructions, decodedItems) = _decodeItemsFromInstructions(rawInstructions);

    if (items.isEmpty && decodedItems.isNotEmpty) {
      items = decodedItems;
    }

    if (items.isEmpty) {
      final val = (map['item_total'] as num?)?.toDouble() ?? (map['grand_total'] as num?)?.toDouble() ?? 50.0;
      items = _generateFallbackItemsForValue(val);
    }

    return (items, cleanInstructions.isEmpty ? null : cleanInstructions);
  }

  static bool _isSampleOrder(Object? id) => id.toString().startsWith('sample-order-');

  /// The sample orders do not exist in the database, so with a live database
  /// they are removed, including copies saved in this browser earlier.
  Future<void> _removeSampleOrders() async {
    final before = _localOrders.length;
    _localOrders.removeWhere((o) => _isSampleOrder(o.id));
    if (_localOrders.length != before) _notifyOrdersChanged();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final raw = prefs.getString('qb_custom_orders_json');
      if (raw == null || raw.isEmpty) return;
      final saved = jsonDecode(raw) as List<dynamic>;
      final real = saved.where((o) => !_isSampleOrder((o as Map)['id'])).toList();
      if (real.length != saved.length) await prefs.setString('qb_custom_orders_json', jsonEncode(real));
    } catch (e) {
      debugPrint('[SupabaseService] Error removing sample orders: $e');
    }
  }

  /// Offline demo mode only.
  void _seedSampleOrder(String userId) {
    if (_isInitialized || _localOrders.isNotEmpty) return;
    try {
      final products = MockDataService.products;
      if (products.isEmpty) return;

      final p1 = products[0];
      final p2 = products.length > 1 ? products[1] : p1;
      final p3 = products.length > 2 ? products[2] : p1;

      final deliveredItems = [
        CartItemModel(product: p1, variant: p1.defaultVariant, quantity: 2),
        CartItemModel(product: p2, variant: p2.defaultVariant, quantity: 1),
        CartItemModel(product: p3, variant: p3.defaultVariant, quantity: 1),
      ];

      final deliveredItemTotal = deliveredItems.fold(0.0, (sum, i) => sum + i.totalPrice);

      // 1. Seed sample delivered order (for testing 1-click Reorder and Receipt)
      _localOrders.add(
        OrderModel(
          id: 'sample-order-delivered',
          orderNumber: '#QB-92014',
          userId: userId,
          items: deliveredItems,
          itemTotal: deliveredItemTotal,
          deliveryFee: 0.0,
          packagingFee: 5.0,
          grandTotal: deliveredItemTotal + 5.0,
          status: OrderStatus.delivered,
          paymentMethod: 'upi',
          paymentStatus: 'completed',
          createdAt: DateTime.now().subtract(const Duration(hours: 3)),
        ),
      );

      // 2. Seed sample active order (for testing Live 12-min Tracking & Stepper)
      final activeItems = [
        CartItemModel(product: p1, variant: p1.defaultVariant, quantity: 1),
      ];
      final activeItemTotal = p1.defaultVariant.sellingPrice;

      _localOrders.insert(
        0,
        OrderModel(
          id: 'sample-order-active',
          orderNumber: '#QB-93108',
          userId: userId,
          items: activeItems,
          itemTotal: activeItemTotal,
          deliveryFee: 0.0,
          packagingFee: 5.0,
          grandTotal: activeItemTotal + 5.0,
          status: OrderStatus.outForDelivery,
          paymentMethod: 'cod',
          paymentStatus: 'pending',
          createdAt: DateTime.now().subtract(const Duration(minutes: 5)),
          deliveryOtp: '4892',
          estimatedDeliveryMinutes: 7,
        ),
      );
      _notifyOrdersChanged();
    } catch (e) {
      debugPrint('[SupabaseService] _seedSampleOrder error: $e');
    }
  }

  // ==========================================
  // STORE MANAGER & ADMIN ROLE METHODS (PRD Section 5 & 6)
  // ==========================================

  /// Get role for a specific user from 'user_roles' table
  Future<String> getUserRole(String userId) async {
    if (!_isInitialized) return 'customer';
    try {
      final response = await client.from('user_roles').select('role').eq('user_id', userId);
      final roles = (response as List<dynamic>).map((r) => (r as Map)['role'] as String).toSet();
      // Every account also has the default 'customer' role; report the
      // strongest staff role when there is one.
      for (final role in const ['super_admin', 'store_manager', 'inventory_manager', 'delivery_manager',
                                'order_picker', 'customer_support', 'delivery_partner']) {
        if (roles.contains(role)) return role;
      }
      return 'customer';
    } catch (e) {
      debugPrint('[SupabaseService] Error checking user role: $e');
      return 'customer';
    }
  }

  Future<Map<String, dynamic>> signInStaff({
    required String email,
    required String password,
  }) async {
    // Staff accounts are real Supabase Auth users with a staff role in
    // user_roles (granted with grant_staff_role() from the SQL editor).
    // No credentials are stored in the app.
    if (!_isInitialized) {
      throw Exception('Cannot reach Supabase. Staff sign-in needs a connection.');
    }

    try {
      final authRes = await client.auth.signInWithPassword(
        email: email.trim(),
        password: password,
      );

      final user = authRes.user;
      if (user == null) {
        throw Exception('Invalid staff credentials.');
      }

      final role = await getUserRole(user.id);
      if (role != 'store_manager' && role != 'super_admin') {
        await client.auth.signOut();
        throw Exception('Access Denied: This account ($role) does not have Store Manager permissions.');
      }

      return {
        'id': user.id,
        'email': user.email ?? email,
        'role': role,
        'name': user.userMetadata?['name'] ?? user.userMetadata?['full_name'] ?? 'Store Manager',
      };
    } catch (e) {
      rethrow;
    }
  }

  /// Fetch all store orders for the Store Manager Dashboard
  Future<List<OrderModel>> getAllStoreOrders() async {
    if (_localOrders.isEmpty) {
      _seedSampleOrder('00000000-0000-0000-0000-000000000000');
    }

    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
      await prefs.reload(); // Reload fresh storage state from other browser tabs
      _loadCustomOrdersFromPrefs(prefs);
    } catch (_) {}

    if (prefs != null) {
      for (int i = 0; i < _localOrders.length; i++) {
        _localOrders[i] = _syncOrderWithLatestStatus(_localOrders[i], prefs);
      }
    }

    if (!_isInitialized) {
      return List<OrderModel>.from(_localOrders);
    }

    try {
      final response = await client
          .from('orders')
          .select('*, order_items(*)')
          .order('created_at', ascending: false)
          .limit(50);

      final List<dynamic> data = response as List<dynamic>;
      if (data.isEmpty) {
        return List<OrderModel>.from(_localOrders);
      }

      final dbOrders = data.map((json) {
        final map = json as Map<String, dynamic>;
        final (items, cleanInstructions) = _extractItemsAndInstructions(map);
        final mapCopy = Map<String, dynamic>.from(map);
        mapCopy['delivery_instructions'] = cleanInstructions;
        return OrderModel.fromJson(mapCopy, items: items);
      }).toList();

      return _mergeDatabaseOrders(dbOrders, prefs);
    } catch (e) {
      debugPrint('[SupabaseService] Error getting store orders: $e');
      return List<OrderModel>.from(_localOrders);
    }
  }

  /// Update order status from Store Manager Dashboard (PRD Section 6.2)
  Future<bool> updateOrderStatus(
    String orderId,
    OrderStatus newStatus, {
    String? cancellationReason,
    String? cancelledBy,
    DateTime? cancelledAt,
    String? refundStatus,
    String? paymentStatus,
  }) async {
    final cleanId = orderId.replaceAll('#', '').trim();
    final index = _localOrders.indexWhere((o) {
      final cleanNum = o.orderNumber.replaceAll('#', '').trim();
      return o.id == orderId ||
          o.id == cleanId ||
          o.orderNumber == orderId ||
          cleanNum == cleanId;
    });

    final isCancelled = newStatus == OrderStatus.cancelled;
    final effectiveCancelledAt = isCancelled ? (cancelledAt ?? DateTime.now()) : null;
    lastOrderStatusError = null;

    // 0. Write to the database first. Stock moves with the status there; if
    //    the stock engine refuses (e.g. undoing a cancel after the stock was
    //    sold), the order is left exactly as it was.
    if (_isInitialized) {
      final accepted = await _writeOrderStatusToDb(
        cleanId,
        newStatus,
        isCancelled: isCancelled,
        cancellationReason: cancellationReason,
        cancelledBy: cancelledBy,
        cancelledAt: effectiveCancelledAt,
        refundStatus: refundStatus,
        paymentStatus: paymentStatus,
      );
      if (!accepted) return false;
    }

    // 1. Persist status to cross-tab shared storage so any immediate reads see the new status
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      await prefs.setString('qb_status_$orderId', newStatus.value);
      await prefs.setString('qb_status_$cleanId', newStatus.value);
      await prefs.setString('qb_status_#$cleanId', newStatus.value);

      if (cancellationReason != null) {
        await prefs.setString('qb_cancel_reason_$orderId', cancellationReason);
        await prefs.setString('qb_cancel_reason_$cleanId', cancellationReason);
        await prefs.setString('qb_cancel_reason_#$cleanId', cancellationReason);
      }
      if (cancelledBy != null) {
        await prefs.setString('qb_cancelled_by_$orderId', cancelledBy);
        await prefs.setString('qb_cancelled_by_$cleanId', cancelledBy);
        await prefs.setString('qb_cancelled_by_#$cleanId', cancelledBy);
      }
      if (effectiveCancelledAt != null) {
        final cat = effectiveCancelledAt.toIso8601String();
        await prefs.setString('qb_cancelled_at_$orderId', cat);
        await prefs.setString('qb_cancelled_at_$cleanId', cat);
        await prefs.setString('qb_cancelled_at_#$cleanId', cat);
      }
      if (refundStatus != null) {
        await prefs.setString('qb_refund_status_$orderId', refundStatus);
        await prefs.setString('qb_refund_status_$cleanId', refundStatus);
        await prefs.setString('qb_refund_status_#$cleanId', refundStatus);
      }
      if (paymentStatus != null) {
        await prefs.setString('qb_payment_status_$orderId', paymentStatus);
        await prefs.setString('qb_payment_status_$cleanId', paymentStatus);
        await prefs.setString('qb_payment_status_#$cleanId', paymentStatus);
      }

      if (index == -1) {
        _loadCustomOrdersFromPrefs(prefs);
      }
      final targetIdx = index != -1
          ? index
          : _localOrders.indexWhere((o) {
              final cleanNum = o.orderNumber.replaceAll('#', '').trim();
              return o.id == orderId ||
                  o.id == cleanId ||
                  o.orderNumber == orderId ||
                  cleanNum == cleanId;
            });
      if (targetIdx != -1) {
        final o = _localOrders[targetIdx];
        final cleanNum = o.orderNumber.replaceAll('#', '').trim();
        await prefs.setString('qb_status_${o.id}', newStatus.value);
        await prefs.setString('qb_status_${o.orderNumber}', newStatus.value);
        await prefs.setString('qb_status_$cleanNum', newStatus.value);
        await prefs.setString('qb_status_#$cleanNum', newStatus.value);

        if (cancellationReason != null) {
          await prefs.setString('qb_cancel_reason_${o.id}', cancellationReason);
          await prefs.setString('qb_cancel_reason_${o.orderNumber}', cancellationReason);
          await prefs.setString('qb_cancel_reason_$cleanNum', cancellationReason);
          await prefs.setString('qb_cancel_reason_#$cleanNum', cancellationReason);
        }
        if (cancelledBy != null) {
          await prefs.setString('qb_cancelled_by_${o.id}', cancelledBy);
          await prefs.setString('qb_cancelled_by_${o.orderNumber}', cancelledBy);
          await prefs.setString('qb_cancelled_by_$cleanNum', cancelledBy);
          await prefs.setString('qb_cancelled_by_#$cleanNum', cancelledBy);
        }
        if (effectiveCancelledAt != null) {
          final cat = effectiveCancelledAt.toIso8601String();
          await prefs.setString('qb_cancelled_at_${o.id}', cat);
          await prefs.setString('qb_cancelled_at_${o.orderNumber}', cat);
          await prefs.setString('qb_cancelled_at_$cleanNum', cat);
          await prefs.setString('qb_cancelled_at_#$cleanNum', cat);
        }
        if (refundStatus != null) {
          await prefs.setString('qb_refund_status_${o.id}', refundStatus);
          await prefs.setString('qb_refund_status_${o.orderNumber}', refundStatus);
          await prefs.setString('qb_refund_status_$cleanNum', refundStatus);
          await prefs.setString('qb_refund_status_#$cleanNum', refundStatus);
        }
        if (paymentStatus != null) {
          await prefs.setString('qb_payment_status_${o.id}', paymentStatus);
          await prefs.setString('qb_payment_status_${o.orderNumber}', paymentStatus);
          await prefs.setString('qb_payment_status_$cleanNum', paymentStatus);
          await prefs.setString('qb_payment_status_#$cleanNum', paymentStatus);
        }

        _localOrders[targetIdx] = o.copyWith(
          status: newStatus,
          cancellationReason: cancellationReason ?? o.cancellationReason,
          cancelledBy: cancelledBy ?? o.cancelledBy,
          cancelledAt: effectiveCancelledAt ?? o.cancelledAt,
          refundStatus: refundStatus ?? o.refundStatus,
          paymentStatus: paymentStatus ?? o.paymentStatus,
        );
        await _persistCustomOrders();
      }
    } catch (e) {
      debugPrint('[SupabaseService] Error saving status to shared storage: $e');
    }

    // 2. Update local memory and notify listeners
    _notifyOrdersChanged();
    return true;
  }

  /// Why the last updateOrderStatus() returned false (shown to staff).
  String? lastOrderStatusError;

  Future<bool> _writeOrderStatusToDb(
    String cleanId,
    OrderStatus newStatus, {
    required bool isCancelled,
    String? cancellationReason,
    String? cancelledBy,
    DateTime? cancelledAt,
    String? refundStatus,
    String? paymentStatus,
  }) async {
    // A customer cancelling their own order goes through the database rule
    // (own order, placed/confirmed, within 60 s).
    if (isCancelled && cancelledBy == 'customer') {
      try {
        await client.rpc('cancel_my_order', params: {
          'p_order_id': cleanId,
          'p_reason': cancellationReason,
        });
        notifyInventoryChanged();
        return true;
      } on PostgrestException catch (e) {
        final err = _orderError(e);
        lastOrderStatusError = err?.message ?? 'Could not cancel this order.';
        debugPrint('[SupabaseService] cancel_my_order refused: ${e.message}');
        return false;
      } catch (e) {
        lastOrderStatusError = 'Could not reach the server. Please try again.';
        return false;
      }
    }

    final updateData = <String, dynamic>{
      // The app's "packing" stage is stored as the database's "packed".
      'order_status': newStatus == OrderStatus.packing ? 'packed' : newStatus.value,
    };
    if (isCancelled) {
      if (cancelledBy != null) updateData['cancelled_by'] = cancelledBy;
      if (cancellationReason != null) updateData['cancellation_reason'] = cancellationReason;
      updateData['cancelled_at'] = dbTime(cancelledAt ?? DateTime.now());
    }
    if (paymentStatus != null) updateData['payment_status'] = paymentStatus;
    if (refundStatus != null) updateData['refund_status'] = refundStatus;

    try {
      if (_isUuid(cleanId)) {
        await client.from('orders').update(updateData).eq('id', cleanId);
      } else {
        await client.from('orders').update(updateData).or('order_number.eq.$cleanId,order_number.eq.#$cleanId');
      }
    } on PostgrestException catch (e) {
      final err = _orderError(e);
      if (err != null) {
        lastOrderStatusError = err.message;
        debugPrint('[SupabaseService] Status change refused by the database: ${err.message}');
        return false;
      }
      debugPrint('[SupabaseService] Error updating order status in DB: $e');
      return true;
    } catch (e) {
      debugPrint('[SupabaseService] Error updating order status in DB: $e');
      return true;
    }

    // Status history is recorded by the database (qb_log_order_status).
    if (isCancelled || newStatus == OrderStatus.placed || newStatus == OrderStatus.outForDelivery ||
        newStatus == OrderStatus.delivered || paymentStatus == 'failed') {
      notifyInventoryChanged();
    }
    return true;
  }

  /// When each status of a database order was really reached. Null if it could
  /// not be loaded (offline, or an order kept only in this browser).
  Future<Map<OrderStatus, DateTime>?> getOrderStatusTimes(String orderId) async {
    if (!_isInitialized || !_isUuid(orderId)) return null;
    try {
      final rows = await client
          .from('order_status_history')
          .select('new_status, created_at')
          .eq('order_id', orderId)
          .order('created_at') as List<dynamic>;
      return statusTimesFromHistory([
        for (final r in rows)
          if (parseDbTime((r as Map)['created_at']) case final at?) ('${r['new_status']}', at),
      ]);
    } catch (e) {
      debugPrint('[SupabaseService] Error loading status times: $e');
      return null;
    }
  }

  /// Get the latest order status across browser tabs (via shared storage) and DB
  Future<OrderStatus?> getLatestOrderStatus(String orderIdOrNumber) async {
    final cleanId = orderIdOrNumber.replaceAll('#', '').trim();

    // 0. Online, the database is the source of truth. (A delivery completed in
    //    another browser or Incognito window only exists there, never in this
    //    browser's saved storage.)
    if (_isInitialized) {
      try {
        final query = client.from('orders').select('*, order_items(*)');
        final res = _isUuid(cleanId)
            ? await query.eq('id', cleanId).maybeSingle().timeout(const Duration(seconds: 3))
            : await query.or('order_number.eq.$cleanId,order_number.eq.#$cleanId').maybeSingle().timeout(const Duration(seconds: 3));
        if (res != null && res['order_status'] != null) {
          final map = Map<String, dynamic>.from(res);
          final (items, cleanInstructions) = _extractItemsAndInstructions(map);
          map['delivery_instructions'] = cleanInstructions;
          final db = OrderModel.fromJson(map, items: items);
          SharedPreferences? prefs;
          try {
            prefs = await SharedPreferences.getInstance();
          } catch (_) {}
          _mergeDatabaseOrders([db], prefs); // updates the local copy and notifies screens if it changed
          return db.status;
        }
      } catch (_) {
        // Fall back to this browser's copy below.
      }
    }

    // 1. Check shared storage across browser tabs with reload() for live updates
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload(); // Crucial for Flutter Web: Reloads memory cache from localStorage!
      final savedVal = prefs.getString('qb_status_$orderIdOrNumber') ??
          prefs.getString('qb_status_$cleanId') ??
          prefs.getString('qb_status_#$cleanId');
      final savedReason = prefs.getString('qb_cancel_reason_$orderIdOrNumber') ??
          prefs.getString('qb_cancel_reason_$cleanId') ??
          prefs.getString('qb_cancel_reason_#$cleanId');
      if (savedVal != null) {
        final parsed = OrderStatusExtension.fromString(savedVal);
        final localIdx = _localOrders.indexWhere((o) {
          final cleanNum = o.orderNumber.replaceAll('#', '').trim();
          return o.id == orderIdOrNumber ||
              o.id == cleanId ||
              o.orderNumber == orderIdOrNumber ||
              cleanNum == cleanId;
        });
        if (localIdx != -1) {
          final current = _localOrders[localIdx];
          if (current.status != parsed || (savedReason != null && current.cancellationReason != savedReason)) {
            _localOrders[localIdx] = current.copyWith(
              status: parsed,
              cancellationReason: savedReason ?? current.cancellationReason,
            );
            _notifyOrdersChanged();
          }
        }
        return parsed;
      }
    } catch (_) {}

    // 2. Check local memory
    final localIdx = _localOrders.indexWhere((o) {
      final cleanNum = o.orderNumber.replaceAll('#', '').trim();
      return o.id == orderIdOrNumber ||
          o.id == cleanId ||
          o.orderNumber == orderIdOrNumber ||
          cleanNum == cleanId;
    });
    if (localIdx != -1) {
      return _localOrders[localIdx].status;
    }

    // 3. Check Supabase DB
    if (_isInitialized) {
      try {
        final query = client.from('orders').select('order_status');
        final res = _isUuid(cleanId)
            ? await query.eq('id', cleanId).maybeSingle().timeout(const Duration(seconds: 2))
            : await query.or('order_number.eq.$cleanId,order_number.eq.#$cleanId').maybeSingle().timeout(const Duration(seconds: 2));
        if (res != null && res['order_status'] != null) {
          final parsed = OrderStatusExtension.fromString(res['order_status'] as String);
          return parsed;
        }
      } catch (_) {}
    }

    return null;
  }

  // ==========================================
  // INVENTORY (database-enforced; see
  // supabase/migrations/20261127000000_database_enforced_inventory.sql)
  // ==========================================

  RealtimeChannel? _inventoryChannel;

  /// Every open screen refreshes when stock changes anywhere: another
  /// customer's order, a rider pickup, or an admin adjustment.
  void _subscribeInventoryRealtime() {
    try {
      _inventoryChannel?.unsubscribe();
      _inventoryChannel = client
          .channel('qb-inventory')
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'product_variants',
            callback: (_) => notifyInventoryChanged(),
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: 'products',
            callback: (_) => notifyInventoryChanged(),
          )
          .subscribe();
    } catch (e) {
      debugPrint('[SupabaseService] Inventory realtime unavailable: $e');
    }
  }

  /// Change physical stock through the database (staff only).
  ///
  /// [type]: received | returned | damaged | correction.
  /// [quantity]: packs of [variantId] for per-pack products; base units
  /// (g / ml / pc) of the pool for shared products ([productId]); packs of the
  /// order line for a return of [orderItemId].
  Future<Map<String, dynamic>> adjustStock({
    required String type,
    required int quantity,
    String? variantId,
    String? productId,
    String? note,
    String? orderItemId,
  }) async {
    if (!_isInitialized) {
      throw const InventoryException('OFFLINE', 'Stock can only be changed while connected to Supabase.');
    }
    try {
      final res = await client.rpc('adjust_stock', params: {
        'p_type': type,
        'p_quantity': quantity,
        'p_variant_id': variantId,
        'p_product_id': productId,
        'p_note': note,
        'p_order_item_id': orderItemId,
      });
      notifyInventoryChanged();
      return Map<String, dynamic>.from(res as Map);
    } on PostgrestException catch (e) {
      throw _inventoryError(e) ?? InventoryException('ERROR', e.message);
    }
  }

  /// Stock history for one variant (per-pack products) or one product's
  /// shared pool, newest first. Staff only (RLS).
  Future<List<InventoryMovement>> getInventoryMovements({
    String? variantId,
    String? productId,
    int limit = 20,
  }) async {
    if (!_isInitialized || (variantId == null && productId == null)) return [];
    try {
      var query = client.from('inventory_movements').select('*, orders(order_number)');
      query = variantId != null ? query.eq('variant_id', variantId) : query.eq('product_id', productId!);
      final res = await query.order('created_at', ascending: false).limit(limit);
      return (res as List<dynamic>)
          .map((j) => InventoryMovement.fromJson(Map<String, dynamic>.from(j as Map)))
          .toList();
    } catch (e) {
      debugPrint('[SupabaseService] Error loading stock history: $e');
      return [];
    }
  }

  /// For "returned to shelf": the picked-up line of [orderNumber] for this
  /// product that still has items to return (after a cancel post-pickup or a
  /// customer return). Returns null when there is nothing returnable.
  Future<({String itemId, int returnable, String unit})?> findReturnableOrderItem({
    required String orderNumber,
    required String productId,
    String? variantId,
  }) async {
    if (!_isInitialized) return null;
    final number = orderNumber.replaceAll('#', '').trim().toUpperCase();
    try {
      final res = await client
          .from('order_items')
          .select('id, variant_id, product_id, variant_unit, quantity, returned_quantity, orders!inner(order_number)')
          .eq('orders.order_number', number)
          .eq('stock_status', 'fulfilled');
      for (final raw in res as List<dynamic>) {
        final r = Map<String, dynamic>.from(raw as Map);
        final matches = variantId != null ? r['variant_id'] == variantId : r['product_id'] == productId;
        final left = (r['quantity'] as num).toInt() - ((r['returned_quantity'] as num?)?.toInt() ?? 0);
        if (matches && left > 0) {
          return (itemId: r['id'] as String, returnable: left, unit: r['variant_unit'] as String? ?? 'pack');
        }
      }
    } catch (e) {
      debugPrint('[SupabaseService] Error finding returnable item: $e');
    }
    return null;
  }

  // ==========================================
  // RATINGS & REVIEWS (Phase 1; rules enforced in
  // supabase/migrations/20261202000000_ratings_reviews.sql)
  // ==========================================

  /// Fires when reviews change anywhere (Admin Reviews page, ratings).
  final ValueNotifier<int> reviewsNotifier = ValueNotifier<int>(0);
  RealtimeChannel? _reviewsChannel;

  void _subscribeReviewsRealtime() {
    if (!_isInitialized || _reviewsChannel != null) return;
    try {
      _reviewsChannel = client
          .channel('qb-reviews')
          .onPostgresChanges(event: PostgresChangeEvent.all, schema: 'public', table: 'rider_reviews',
              callback: (_) => reviewsNotifier.value++)
          .onPostgresChanges(event: PostgresChangeEvent.all, schema: 'public', table: 'product_reviews',
              callback: (_) => reviewsNotifier.value++)
          .subscribe();
    } catch (e) {
      debugPrint('[SupabaseService] Reviews realtime unavailable: $e');
    }
  }

  /// Ratings only exist for orders stored in Supabase (not offline demo orders).
  bool canRateOrder(OrderModel order) =>
      _isInitialized && _isUuid(order.id) && order.status == OrderStatus.delivered;

  /// What the signed-in customer has rated for [orderId] and what they can
  /// still add or edit. Null when unavailable (offline, not their order).
  Future<OrderReviewState?> getOrderReview(String orderId) async {
    if (!_isInitialized || !_isUuid(orderId)) return null;
    try {
      final res = await client.rpc('my_order_review', params: {'p_order_id': orderId});
      return OrderReviewState.fromJson(Map<String, dynamic>.from(res as Map));
    } catch (e) {
      debugPrint('[SupabaseService] Error loading order review: $e');
      return null;
    }
  }

  /// Submits (or, within 24 hours, edits) the customer's ratings for an order.
  /// [rider] is {rating, tags, comment}; [products] is a list of
  /// {variant_id, rating, comment}. Throws [InventoryException] with a
  /// readable message when the database refuses.
  Future<OrderReviewState> submitOrderReview({
    required String orderId,
    Map<String, dynamic>? rider,
    List<Map<String, dynamic>>? products,
  }) async {
    if (!_isInitialized) {
      throw const InventoryException('OFFLINE', 'Ratings need a connection to Quick Basket.');
    }
    try {
      final res = await client.rpc('submit_order_review', params: {
        'p_order_id': orderId,
        'p_rider': rider,
        'p_products': (products == null || products.isEmpty) ? null : products,
      });
      notifyInventoryChanged(); // product ratings changed
      reviewsNotifier.value++;
      return OrderReviewState.fromJson(Map<String, dynamic>.from(res as Map));
    } on PostgrestException catch (e) {
      throw _orderError(e) ?? InventoryException('ERROR', e.message);
    }
  }

  /// Visible reviews for a product, newest first (no customer identity).
  Future<List<PublicProductReview>> getProductReviews(String productId, {int limit = 10}) async {
    if (!_isInitialized || !_isUuid(productId)) return [];
    try {
      final res = await client
          .from('public_product_reviews')
          .select()
          .eq('product_id', productId)
          .order('created_at', ascending: false)
          .limit(limit);
      return (res as List<dynamic>)
          .map((j) => PublicProductReview.fromJson(Map<String, dynamic>.from(j as Map)))
          .toList();
    } catch (e) {
      debugPrint('[SupabaseService] Error loading product reviews: $e');
      return [];
    }
  }

  /// The signed-in rider's own feedback summary (no comments, no customers).
  Future<RiderFeedback?> getMyRiderFeedback() async {
    if (!_isInitialized) return null;
    try {
      final res = await client.rpc('my_rider_feedback');
      return RiderFeedback.fromJson(Map<String, dynamic>.from(res as Map));
    } catch (e) {
      debugPrint('[SupabaseService] Error loading rider feedback: $e');
      return null;
    }
  }

  // ==========================================
  // TIPS & RIDER EARNINGS (Phase 2)
  // Payments go through Edge Functions only; the Razorpay secret never
  // reaches the app, and only the server marks a tip paid.
  // ==========================================

  /// Tip state for one of the signed-in customer's delivered orders.
  Future<OrderTipState?> getOrderTip(String orderId) async {
    if (!_isInitialized || !_isUuid(orderId)) return null;
    try {
      final res = await client.rpc('my_order_tip', params: {'p_order_id': orderId});
      return OrderTipState.fromJson(Map<String, dynamic>.from(res as Map));
    } catch (e) {
      debugPrint('[SupabaseService] Error loading order tip: $e');
      return null;
    }
  }

  InventoryException _tipError(Object e) {
    if (e is FunctionException) {
      final d = e.details;
      final code = d is Map ? '${d['code'] ?? 'ERROR'}' : 'ERROR';
      final msg = d is Map ? '${d['message'] ?? ''}' : '';
      return InventoryException(code, switch (code) {
        'PAYMENTS_NOT_CONFIGURED' => 'Online tipping is not set up yet.',
        'LIVE_MODE_DISABLED' => 'Online tipping is in test mode only.',
        'SIGN_IN_REQUIRED' => 'Please sign in to add a tip.',
        'GATEWAY_ERROR' => msg.isNotEmpty ? msg : 'The payment service did not respond. Please try again.',
        _ => msg.isNotEmpty ? msg : 'Something went wrong with the tip. Please try again.',
      });
    }
    return InventoryException('ERROR', 'Could not reach Quick Basket. Check your connection. ($e)');
  }

  /// Opens a tip payment on the server (Razorpay order). Throws
  /// [InventoryException] with a readable message when refused.
  Future<TipPaymentSession> createTipOrder({required String orderId, required int amountRupees}) async {
    if (!_isInitialized) throw const InventoryException('OFFLINE', 'Tipping needs a connection to Quick Basket.');
    try {
      final res = await client.functions.invoke('create_tip_order', body: {'order_id': orderId, 'amount': amountRupees});
      return TipPaymentSession.fromJson(Map<String, dynamic>.from(res.data as Map));
    } catch (e) {
      throw _tipError(e);
    }
  }

  /// Asks the server to verify a tip payment with Razorpay. Pass the Checkout
  /// response after success; pass only [razorpayOrderId] to re-check after a
  /// failure, cancel or pending payment. Returns the tip status the server
  /// decided: paid | pending | failed | created | refund_required.
  Future<String> verifyTipPayment({required String razorpayOrderId, String? paymentId, String? signature}) async {
    if (!_isInitialized) throw const InventoryException('OFFLINE', 'Tipping needs a connection to Quick Basket.');
    try {
      final res = await client.functions.invoke('verify_tip_payment', body: {
        'razorpay_order_id': razorpayOrderId,
        if (paymentId != null && paymentId.isNotEmpty) 'razorpay_payment_id': paymentId,
        if (signature != null && signature.isNotEmpty) 'razorpay_signature': signature,
      });
      return '${(res.data as Map)['status'] ?? 'pending'}';
    } catch (e) {
      throw _tipError(e);
    }
  }

  /// The signed-in rider's tip earnings from the ledger (real and test money
  /// kept apart; payouts are not implemented).
  Future<RiderEarningsLedger?> getMyRiderEarnings() async {
    if (!_isInitialized) return null;
    try {
      final res = await client.rpc('my_rider_earnings');
      return RiderEarningsLedger.fromJson(Map<String, dynamic>.from(res as Map));
    } catch (e) {
      debugPrint('[SupabaseService] Error loading rider earnings: $e');
      return null;
    }
  }

  /// All reviews for the Admin Reviews page (staff only), newest first.
  Future<List<AdminReview>> getAdminReviews({int limit = 300}) async {
    if (!_isInitialized) return [];
    _subscribeReviewsRealtime();
    try {
      final res = await client.from('admin_reviews').select().order('created_at', ascending: false).limit(limit);
      return (res as List<dynamic>).map((j) => AdminReview.fromJson(Map<String, dynamic>.from(j as Map))).toList();
    } catch (e) {
      debugPrint('[SupabaseService] Error loading admin reviews: $e');
      return [];
    }
  }

  /// Hide (with a reason) or restore a review. Staff only; hidden reviews do
  /// not count toward ratings.
  Future<void> setReviewHidden({
    required String kind,
    required String reviewId,
    required bool hidden,
    String? reason,
  }) async {
    try {
      await client.rpc('set_review_hidden', params: {
        'p_kind': kind,
        'p_review_id': reviewId,
        'p_hidden': hidden,
        'p_reason': reason,
      });
      reviewsNotifier.value++;
      notifyInventoryChanged();
    } on PostgrestException catch (e) {
      throw _orderError(e) ?? InventoryException('ERROR', e.message);
    }
  }

  // ==========================================
  // SUPPORT TICKETS & CHAT (Phase 3; rules enforced in
  // supabase/migrations/20261205000000_support_chat.sql)
  // ==========================================

  /// Fires when any ticket or message the signed-in user can see changes
  /// (Realtime applies the same row-level security as the database).
  final ValueNotifier<int> supportNotifier = ValueNotifier<int>(0);
  RealtimeChannel? _supportChannel;

  /// True when [orderId] is an order stored in Supabase (not one kept only
  /// in this browser), so a support ticket can be linked to it.
  bool isDatabaseOrder(String orderId) => _isInitialized && _isUuid(orderId.replaceAll('#', '').trim());

  /// Support needs a Supabase connection and a signed-in account.
  bool get supportAvailable => _isInitialized && client.auth.currentUser != null;

  void _subscribeSupportRealtime() {
    if (!_isInitialized || _supportChannel != null) return;
    try {
      _supportChannel = client
          .channel('qb-support')
          .onPostgresChanges(event: PostgresChangeEvent.insert, schema: 'public', table: 'support_messages',
              callback: (_) => supportNotifier.value++)
          .onPostgresChanges(event: PostgresChangeEvent.all, schema: 'public', table: 'support_tickets',
              callback: (_) => supportNotifier.value++)
          .subscribe();
    } catch (e) {
      debugPrint('[SupabaseService] Support realtime unavailable: $e');
    }
  }

  InventoryException _supportError(Object e) {
    if (e is PostgrestException) {
      final mapped = _orderError(e);
      if (mapped != null) return mapped;
      if (e.code == 'PGRST202' || e.message.contains('Could not find the function')) {
        return const InventoryException('NOT_READY', 'Support chat is not set up on the server yet.');
      }
      return InventoryException('ERROR', e.message);
    }
    if (e is StorageException) {
      return InventoryException('UPLOAD_FAILED', 'The photo could not be uploaded (${e.message}). Use a JPG or PNG under 5 MB.');
    }
    if (e is InventoryException) return e;
    return InventoryException('ERROR', 'Could not reach Quick Basket. Check your connection. ($e)');
  }

  void _requireSupport() {
    if (!_isInitialized) throw const InventoryException('OFFLINE', 'Support needs a connection to Quick Basket.');
    if (client.auth.currentUser == null) {
      throw const InventoryException('NOT_SIGNED_IN', 'Please sign in to contact support.');
    }
  }

  /// Uploads a photo into the signed-in user's own folder of the private
  /// support bucket and returns its path (to attach to a ticket / message).
  Future<String> uploadSupportPhoto(Uint8List bytes, String fileName) async {
    _requireSupport();
    if (bytes.length > 5 * 1024 * 1024) {
      throw const InventoryException('UPLOAD_FAILED', 'The photo is larger than 5 MB.');
    }
    final ext = fileName.contains('.') ? fileName.split('.').last.toLowerCase() : 'jpg';
    final type = switch (ext) {
      'png' => 'image/png',
      'webp' => 'image/webp',
      'gif' => 'image/gif',
      _ => 'image/jpeg',
    };
    final safeExt = type.split('/').last == 'jpeg' ? 'jpg' : type.split('/').last;
    final path = '${client.auth.currentUser!.id}/${DateTime.now().millisecondsSinceEpoch}.$safeExt';
    try {
      await client.storage
          .from('support-attachments')
          .uploadBinary(path, bytes, fileOptions: FileOptions(contentType: type, upsert: false));
      return path;
    } catch (e) {
      throw _supportError(e);
    }
  }

  final Map<String, (String, DateTime)> _supportPhotoUrls = {};

  /// Short-lived link to a support photo (the bucket is private).
  Future<String?> supportPhotoUrl(String path) async {
    if (!_isInitialized) return null;
    final cached = _supportPhotoUrls[path];
    if (cached != null && cached.$2.isAfter(DateTime.now())) return cached.$1;
    try {
      final url = await client.storage.from('support-attachments').createSignedUrl(path, 600);
      _supportPhotoUrls[path] = (url, DateTime.now().add(const Duration(minutes: 9)));
      return url;
    } catch (e) {
      debugPrint('[SupabaseService] Support photo unavailable: $e');
      return null;
    }
  }

  /// Raise a ticket. Throws [InventoryException] with a readable message.
  Future<SupportTicketCreated> createSupportTicket({
    required String category,
    required String message,
    String? orderId,
    String? attachmentPath,
  }) async {
    _requireSupport();
    _subscribeSupportRealtime();
    final cleanOrder = orderId?.replaceAll('#', '').trim();
    try {
      final res = await client.rpc('create_support_ticket', params: {
        'p_category': category,
        'p_message': message.trim(),
        'p_order_id': cleanOrder != null && _isUuid(cleanOrder) ? cleanOrder : null,
        'p_attachment_path': attachmentPath,
      });
      supportNotifier.value++;
      return SupportTicketCreated.fromJson(Map<String, dynamic>.from(res as Map));
    } catch (e) {
      throw _supportError(e);
    }
  }

  /// Tickets raised by the signed-in customer or rider (empty when offline).
  Future<List<SupportTicket>> getMySupportTickets() async {
    if (!supportAvailable) return [];
    _subscribeSupportRealtime();
    try {
      final res = await client.rpc('my_support_tickets');
      return (res as List).map((j) => SupportTicket.fromJson(Map<String, dynamic>.from(j as Map))).toList();
    } catch (e) {
      debugPrint('[SupabaseService] Error loading support tickets: $e');
      return [];
    }
  }

  /// Total unread support replies for the signed-in customer or rider.
  Future<int> getSupportUnreadCount() async {
    final list = await getMySupportTickets();
    return list.fold<int>(0, (t, x) => t + x.unread);
  }

  /// A ticket and its conversation.
  Future<SupportThread> getSupportThread(String ticketId) async {
    _requireSupport();
    _subscribeSupportRealtime();
    try {
      final res = await client.rpc('support_ticket_thread', params: {'p_ticket_id': ticketId});
      return SupportThread.fromJson(Map<String, dynamic>.from(res as Map));
    } catch (e) {
      throw _supportError(e);
    }
  }

  Future<SupportMessage> sendSupportMessage({
    required String ticketId,
    String? body,
    String? attachmentPath,
    bool internalNote = false,
    bool asStaff = false,
  }) async {
    _requireSupport();
    try {
      final res = await client.rpc('send_support_message', params: {
        'p_ticket_id': ticketId,
        'p_body': (body ?? '').trim().isEmpty ? null : body!.trim(),
        'p_attachment_path': attachmentPath,
        'p_internal': internalNote,
        // Admin panel: always reply as Support (needs 20261205000100_support_staff_reply.sql).
        if (asStaff) 'p_as_staff': true,
      });
      supportNotifier.value++;
      return SupportMessage.fromJson({...Map<String, dynamic>.from(res as Map), 'mine': true});
    } catch (e) {
      throw _supportError(e);
    }
  }

  Future<void> markSupportTicketRead(String ticketId) async {
    if (!supportAvailable) return;
    try {
      await client.rpc('mark_support_ticket_read', params: {'p_ticket_id': ticketId});
    } catch (e) {
      debugPrint('[SupabaseService] Error marking ticket read: $e');
    }
  }

  /// Staff queue (every ticket, unread counts for the signed-in staff member).
  Future<List<SupportTicket>> getAdminSupportQueue() async {
    _requireSupport();
    _subscribeSupportRealtime();
    try {
      final res = await client.rpc('admin_support_queue');
      return (res as List).map((j) => SupportTicket.fromJson(Map<String, dynamic>.from(j as Map))).toList();
    } catch (e) {
      throw _supportError(e);
    }
  }

  /// Staff: change status / priority, take or release a ticket.
  Future<void> updateSupportTicket(String ticketId, {String? status, String? priority, bool? assignToMe}) async {
    _requireSupport();
    try {
      await client.rpc('update_support_ticket', params: {
        'p_ticket_id': ticketId,
        'p_status': status,
        'p_priority': priority,
        'p_assign_to_me': assignToMe,
      });
      supportNotifier.value++;
    } catch (e) {
      throw _supportError(e);
    }
  }

  // ==========================================
  // TICKET RESOLUTIONS: replacement and refund (staff; rules enforced in
  // supabase/migrations/20261210000000_ticket_resolutions.sql)
  // ==========================================

  InventoryException _resolutionError(Object e) {
    if (e is PostgrestException && (e.code == 'PGRST202' || e.message.contains('Could not find the function'))) {
      return const InventoryException('NOT_READY', 'Replacements and refunds are not set up on the server yet.');
    }
    return _supportError(e);
  }

  Future<ResolutionOptions> getResolutionOptions(String ticketId) async {
    _requireSupport();
    try {
      final res = await client.rpc('ticket_resolution_options', params: {'p_ticket_id': ticketId});
      return ResolutionOptions.fromJson(Map<String, dynamic>.from(res as Map));
    } catch (e) {
      throw _resolutionError(e);
    }
  }

  /// Sends a free replacement or approves a refund. Returns the replacement
  /// order number (replacement) or null.
  Future<String?> resolveSupportTicket({
    required String ticketId,
    required String kind,
    required List<ResolutionPick> items,
    String? note,
  }) async {
    _requireSupport();
    try {
      final res = await client.rpc('resolve_support_ticket', params: {
        'p_ticket_id': ticketId,
        'p_kind': kind,
        'p_items': [for (final i in items) i.toJson()],
        'p_note': (note ?? '').trim().isEmpty ? null : note!.trim(),
      });
      supportNotifier.value++;
      if (kind == 'replacement') {
        // The new order shows on the orders board.
        _notifyOrdersChanged();
      }
      return (res as Map)['replacement_order_number']?.toString();
    } catch (e) {
      throw _resolutionError(e);
    }
  }

  /// The signed-in customer's refunds, by order id. Empty until loaded.
  final ValueNotifier<Map<String, List<OrderRefund>>> orderRefundsNotifier = ValueNotifier(const {});
  DateTime? _refundsLoadedAt;
  String? _refundsUserId;

  /// Reloads the customer's refunds, at most every 10 seconds unless [force].
  Future<void> refreshOrderRefunds({bool force = false}) async {
    final uid = _isInitialized ? client.auth.currentUser?.id : null;
    if (uid != _refundsUserId) {
      // Another account (or signed out): never show the previous one's refunds.
      _refundsUserId = uid;
      _refundsLoadedAt = null;
      orderRefundsNotifier.value = const {};
    }
    if (uid == null) return;
    final now = DateTime.now();
    if (!force && _refundsLoadedAt != null && now.difference(_refundsLoadedAt!) < const Duration(seconds: 10)) return;
    _refundsLoadedAt = now;
    try {
      final res = await client.rpc('my_order_refunds') as List<dynamic>;
      if (uid != _refundsUserId) return;
      final byOrder = <String, List<OrderRefund>>{};
      for (final r in res) {
        final refund = OrderRefund.fromJson(Map<String, dynamic>.from(r as Map));
        byOrder.putIfAbsent(refund.orderId, () => []).add(refund);
      }
      orderRefundsNotifier.value = byOrder;
    } catch (e) {
      debugPrint('[SupabaseService] Error loading refunds: $e');
    }
  }

  Future<void> markRefundPaid({required String resolutionId, required String method, String? reference}) async {
    _requireSupport();
    try {
      await client.rpc('mark_refund_paid', params: {
        'p_resolution_id': resolutionId,
        'p_method': method,
        'p_reference': (reference ?? '').trim().isEmpty ? null : reference!.trim(),
      });
      supportNotifier.value++;
    } catch (e) {
      throw _resolutionError(e);
    }
  }

  Future<void> cancelTicketResolution({required String resolutionId, required String reason}) async {
    _requireSupport();
    try {
      await client.rpc('cancel_ticket_resolution', params: {'p_resolution_id': resolutionId, 'p_reason': reason.trim()});
      supportNotifier.value++;
    } catch (e) {
      throw _resolutionError(e);
    }
  }

  // ==========================================
  // RIDER <-> CUSTOMER CHAT (Phase 4; rules enforced in
  // supabase/migrations/20261208000000_order_chat.sql)
  // ==========================================

  /// Fires when a chat message the signed-in user can see arrives (Realtime
  /// applies row-level security, so only the customer, the assigned rider and
  /// staff receive an order's messages).
  final ValueNotifier<int> orderChatNotifier = ValueNotifier<int>(0);
  RealtimeChannel? _orderChatChannel;

  void _subscribeOrderChatRealtime() {
    if (!_isInitialized || _orderChatChannel != null) return;
    try {
      _orderChatChannel = client
          .channel('qb-order-chat')
          .onPostgresChanges(event: PostgresChangeEvent.insert, schema: 'public', table: 'order_chat_messages',
              callback: (_) => orderChatNotifier.value++)
          .subscribe();
    } catch (e) {
      debugPrint('[SupabaseService] Order chat realtime unavailable: $e');
    }
  }

  InventoryException _orderChatError(Object e) {
    if (e is PostgrestException && (e.code == 'PGRST202' || e.message.contains('Could not find the function'))) {
      return const InventoryException('NOT_READY', 'Chat is not set up on the server yet.');
    }
    final err = _supportError(e);
    if (err.code == 'NOT_SIGNED_IN') return const InventoryException('NOT_SIGNED_IN', 'Please sign in to chat.');
    return err;
  }

  /// Chat for one order. Only orders stored in Supabase have a chat.
  Future<OrderChat> getOrderChat(String orderId) async {
    _requireSupport();
    final id = orderId.replaceAll('#', '').trim();
    if (!_isUuid(id)) {
      throw const InventoryException('NOT_READY', 'Chat is only available for orders placed online.');
    }
    _subscribeOrderChatRealtime();
    try {
      final res = await client.rpc('order_chat', params: {'p_order_id': id});
      return OrderChat.fromJson(Map<String, dynamic>.from(res as Map));
    } catch (e) {
      throw _orderChatError(e);
    }
  }

  Future<OrderChatMessage> sendOrderChat(String orderId, String body) async {
    _requireSupport();
    try {
      final res = await client.rpc('send_order_chat', params: {
        'p_order_id': orderId.replaceAll('#', '').trim(),
        'p_body': body.trim(),
      });
      orderChatNotifier.value++;
      return OrderChatMessage.fromJson(Map<String, dynamic>.from(res as Map));
    } catch (e) {
      throw _orderChatError(e);
    }
  }

  Future<void> markOrderChatRead(String orderId) async {
    if (!supportAvailable) return;
    try {
      await client.rpc('mark_order_chat_read', params: {'p_order_id': orderId.replaceAll('#', '').trim()});
    } catch (e) {
      debugPrint('[SupabaseService] Error marking chat read: $e');
    }
  }

  /// Active deliveries with unread chat messages for the signed-in customer
  /// or rider. Empty when signed out or the chat migration isn't applied.
  Future<List<OrderChatUnread>> getMyOrderChatUnread() async {
    if (!supportAvailable) return const [];
    _subscribeOrderChatRealtime();
    try {
      final res = await client.rpc('my_order_chat_unread');
      return [for (final j in (res as List)) OrderChatUnread.fromJson(Map<String, dynamic>.from(j as Map))];
    } catch (e) {
      debugPrint('[SupabaseService] Chat unread unavailable: $e');
      return const [];
    }
  }

  /// Change a variant's low-stock threshold (staff only).
  Future<void> setReorderLevel({String? variantId, String? productId, required int level}) async {
    if (!_isInitialized) return;
    if (variantId != null) {
      await client.from('product_variants').update({'reorder_level': level}).eq('id', variantId);
    } else if (productId != null) {
      await client.from('products').update({'shared_reorder_level': level}).eq('id', productId);
    }
    notifyInventoryChanged();
  }

  /// Cancel an order within cancellation window and auto-restore stock
  Future<bool> cancelOrder(
    String orderId, {
    String reason = 'Cancelled by customer',
    String cancelledBy = 'customer',
  }) async {
    final cleanId = orderId.replaceAll('#', '').trim();
    final order = getOrderById(orderId) ?? getOrderById(cleanId) ?? getOrderById('#$cleanId');
    if (order == null) return false;
    if (order.status == OrderStatus.delivered || order.status == OrderStatus.cancelled) {
      return false;
    }

    final isCod = order.isCod;
    final refundStatus = isCod ? 'none' : 'initiated';
    final paymentStatus = isCod ? 'pending' : 'refunded';

    // Stock is released by the database when the status changes. False (with
    // lastOrderStatusError set) when the database refuses, e.g. the customer's
    // 60-second window has passed.
    return updateOrderStatus(
      orderId,
      OrderStatus.cancelled,
      cancellationReason: reason,
      cancelledBy: cancelledBy,
      cancelledAt: DateTime.now(),
      refundStatus: refundStatus,
      paymentStatus: paymentStatus,
    );
  }

  /// Create a new product and add it to inventory (PRD Section 6).
  ///
  /// With Supabase: inserts the product and its variant (staff only), then
  /// records the opening stock through adjust_stock so it appears in history.
  Future<ProductModel?> createProduct({
    required String name,
    required String brand,
    required String categoryId,
    required String description,
    required String imageUrl,
    required double mrp,
    required double sellingPrice,
    required String unit,
    required int stockQuantity,
    String? sku,
  }) async {
    final effectiveImage = imageUrl.isEmpty ? 'https://images.unsplash.com/photo-1542838132-92c53300491e?w=500' : imageUrl;
    final (packSize, baseUnit) = StockUnits.parse(unit);

    if (!_isInitialized) {
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final newProduct = ProductModel(
        id: 'prod-$stamp',
        name: name,
        brand: brand,
        categoryId: categoryId,
        description: description,
        imageUrl: effectiveImage,
        variants: [
          ProductVariant(
            id: 'var-$stamp',
            productId: 'prod-$stamp',
            unit: unit,
            mrp: mrp,
            sellingPrice: sellingPrice,
            stockQuantity: stockQuantity,
            sku: sku,
            packSize: packSize,
            baseUnit: baseUnit,
          ),
        ],
        isFeatured: true,
        rating: 5.0,
        reviewCount: 1,
      );
      MockDataService.products.insert(0, newProduct);
      return newProduct;
    }

    final brandId = await _ensureBrand(brand);
    final slug = '${_slugify(name)}-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';
    final prod = await client
        .from('products')
        .insert({
          'name': name,
          'slug': slug,
          'brand_id': brandId,
          'category_id': categoryId,
          'description': description,
          'image_url': effectiveImage,
          'is_featured': true,
          'rating': 5.0,
          'review_count': 0,
        })
        .select()
        .single();
    final variant = await client
        .from('product_variants')
        .insert({
          'product_id': prod['id'],
          'unit': unit,
          'mrp': mrp,
          'selling_price': sellingPrice,
          'pack_size': packSize,
          'base_unit': baseUnit,
          if (sku != null && sku.isNotEmpty) 'sku': sku,
        })
        .select()
        .single();
    if (stockQuantity > 0) {
      await adjustStock(
        type: 'received',
        quantity: stockQuantity,
        variantId: variant['id'] as String,
        note: 'Opening stock for new product',
      );
    }
    final fresh = await getProducts();
    return fresh.firstWhere((p) => p.id == prod['id'], orElse: () => ProductModel.fromJson({
          ...Map<String, dynamic>.from(prod),
          'brand': brand,
          'variants': [variant],
        }));
  }

  /// Save edits from the admin product form to Supabase. Shelf stock changes
  /// go through adjust_stock as a count correction, so they are in history.
  Future<void> updateProductDetails({
    required ProductModel product,
    required String name,
    required String brand,
    required String categoryId,
    required String description,
    required String imageUrl,
    required String unit,
    required double mrp,
    required double sellingPrice,
    String? sku,
    int? shelfStock,
  }) async {
    if (!_isInitialized || !_isUuid(product.id)) return;
    final brandId = await _ensureBrand(brand);
    await client.from('products').update({
      'name': name,
      'brand_id': brandId,
      'category_id': categoryId,
      'description': description,
      if (imageUrl.isNotEmpty) 'image_url': imageUrl,
      'updated_at': dbTime(DateTime.now()),
    }).eq('id', product.id);

    if (product.variants.isEmpty) return;
    final v = product.variants.first;
    await client.from('product_variants').update({
      'unit': unit,
      'mrp': mrp,
      'selling_price': sellingPrice,
      'sku': (sku == null || sku.isEmpty) ? v.sku : sku,
      'updated_at': dbTime(DateTime.now()),
    }).eq('id', v.id);

    if (shelfStock != null && !product.isSharedStock && shelfStock != v.shelfQuantity) {
      await adjustStock(
        type: 'correction',
        quantity: shelfStock,
        variantId: v.id,
        note: 'Updated from the product form',
      );
    }
    notifyInventoryChanged();
  }

  Future<String?> _ensureBrand(String brand) async {
    final name = brand.trim().isEmpty ? 'Quick Basket' : brand.trim();
    final slug = _slugify(name);
    try {
      final existing = await client.from('brands').select('id').eq('slug', slug).maybeSingle();
      if (existing != null) return existing['id'] as String;
      final created = await client.from('brands').insert({'name': name, 'slug': slug}).select('id').single();
      return created['id'] as String;
    } catch (e) {
      debugPrint('[SupabaseService] Brand lookup failed: $e');
      return null;
    }
  }

  String _slugify(String s) => s
      .toLowerCase()
      .replaceAll('&', 'and')
      .replaceAll("'", '')
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-|-$'), '');

  // ==========================================
  // DELIVERY PARTNER (RIDER) METHODS
  // ==========================================

  void _notifyRidersChanged() {
    ridersNotifier.value = List.unmodifiable(_localRiders);
  }

  int _riderWritesInFlight = 0;
  int _riderWriteEpoch = 0;
  bool _testRidersSeeded = false;

  Future<void> _persistCustomRiders() async {
    _riderWritesInFlight++; // synchronous: callers mutate memory right before this
    _riderWriteEpoch++;
    try {
      final prefs = await SharedPreferences.getInstance();
      // Merge riders another tab registered since we last read storage, so a
      // write from this tab (e.g. a rider going online) never drops them.
      await prefs.reload();
      final existingRaw = prefs.getString('qb_delivery_partners_json');
      if (existingRaw != null && existingRaw.isNotEmpty) {
        for (final item in jsonDecode(existingRaw) as List<dynamic>) {
          final stored = DeliveryPartnerModel.fromJson(item as Map<String, dynamic>);
          if (!_localRiders.any((r) => r.id == stored.id)) _localRiders.add(stored);
        }
      }
      final ridersJson = _localRiders.map((r) => r.toJson()).toList();
      await prefs.setString('qb_delivery_partners_json', jsonEncode(ridersJson));
      for (final r in _localRiders) {
        await prefs.setString('qb_rider_status_${r.id}', r.status.value);
        if (r.activeOrderId != null) {
          await prefs.setString('qb_rider_active_order_${r.id}', r.activeOrderId!);
        } else {
          await prefs.remove('qb_rider_active_order_${r.id}');
        }
      }
    } catch (e) {
      debugPrint('[SupabaseService] Error persisting custom riders: $e');
    } finally {
      _riderWritesInFlight--;
    }
  }

  Future<void> _loadCustomRidersFromPrefs() async {
    final epoch = _riderWriteEpoch;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload(); // pick up status / assignment changes from other tabs
      // Skip if this device wrote (or is writing) since the read began: the
      // storage copy we just read may be older than memory.
      if (_riderWritesInFlight > 0 || epoch != _riderWriteEpoch) return;
      final raw = prefs.getString('qb_delivery_partners_json');
      if (raw != null && raw.isNotEmpty) {
        final List<dynamic> list = jsonDecode(raw);
        for (final item in list) {
          final map = item as Map<String, dynamic>;
          final rider = DeliveryPartnerModel.fromJson(map);
          final savedStatus = prefs.getString('qb_rider_status_${rider.id}');
          final savedActiveOrder = prefs.getString('qb_rider_active_order_${rider.id}');
          final effective = rider.copyWith(
            status: savedStatus != null ? DeliveryPartnerStatusExtension.fromString(savedStatus) : rider.status,
            activeOrderId: savedActiveOrder ?? rider.activeOrderId,
          );
          final idx = _localRiders.indexWhere((r) => r.id == effective.id);
          if (idx == -1) {
            _localRiders.add(effective);
          } else {
            _localRiders[idx] = effective;
          }
        }
      }
    } catch (e) {
      debugPrint('[SupabaseService] Error loading custom riders from prefs: $e');
    }
  }

  /// Fetch all delivery partners
  Future<List<DeliveryPartnerModel>> getDeliveryPartners() async {
    // Seed the built-in test riders once, even if a partner was registered
    // before the first fetch (previously skipped whenever the list was non-empty).
    if (!_testRidersSeeded) {
      _testRidersSeeded = true;
      for (final t in TestRiderFixtures.defaultTestRiders) {
        if (!_localRiders.any((r) => r.id == t.id)) _localRiders.add(t);
      }
    }
    // Always re-read shared storage so Admin ↔ Rider tabs see each other's
    // status toggles and assignments (previously only read once per tab).
    await _loadCustomRidersFromPrefs();

    if (!_isInitialized) {
      return List<DeliveryPartnerModel>.from(_localRiders);
    }

    // Online, only real database partners count: an order assigned to a
    // browser-only rider (e.g. the built-in test riders) never reaches the
    // database, so that rider could never see or deliver it.
    try {
      final response = await client
          .from('delivery_partners')
          .select()
          .order('name');
      final data = response as List<dynamic>;
      _localRiders.removeWhere((r) => !_isUuid(r.id));
      for (final json in data) {
        final partner = DeliveryPartnerModel.fromJson(json as Map<String, dynamic>);
        final idx = _localRiders.indexWhere((r) => r.id == partner.id);
        if (idx == -1) {
          _localRiders.add(partner);
        } else {
          _localRiders[idx] = partner;
        }
      }
      await _persistCustomRiders();
      return List<DeliveryPartnerModel>.from(_localRiders.where((r) => _isUuid(r.id)));
    } catch (e) {
      debugPrint('[SupabaseService] Error fetching delivery partners from DB: $e');
      return List<DeliveryPartnerModel>.from(_localRiders.where((r) => _isUuid(r.id)));
    }
  }

  /// Get available online delivery partners for assignment
  Future<List<DeliveryPartnerModel>> getAvailableRiders() async {
    final all = await getDeliveryPartners();
    return all.where((r) => r.isAvailableForAssignment).toList();
  }

  /// Create or add a new delivery partner (New riders strictly default to Offline)
  Future<DeliveryPartnerModel> addDeliveryPartner({
    required String name,
    required String phone,
    required String vehicleNumber,
    String vehicleType = 'bike',
    DeliveryPartnerStatus status = DeliveryPartnerStatus.offline, // Default to offline!
  }) async {
    if (_isInitialized) {
      // Online: the database creates the id (delivery_partners.id is a UUID;
      // the old "rider-<timestamp>" ids were always rejected, silently, so
      // partners were never saved). Errors are reported to the dialog.
      try {
        final row = await client
            .from('delivery_partners')
            .insert({
              'name': name,
              'phone': phone,
              'vehicle_number': vehicleNumber,
              'vehicle_type': vehicleType,
              'status': status.value,
              'current_lat': DeliveryConfig.defaultStoreLatitude,
              'current_lng': DeliveryConfig.defaultStoreLongitude,
            })
            .select()
            .single();
        final saved = DeliveryPartnerModel.fromJson(Map<String, dynamic>.from(row));
        _localRiders.add(saved);
        await _persistCustomRiders();
        _notifyRidersChanged();
        return saved;
      } on PostgrestException catch (e) {
        debugPrint('[SupabaseService] Error adding delivery partner to DB: ${e.code} ${e.message}');
        if (e.code == '23505') {
          throw const InventoryException('DUPLICATE_PHONE', 'A delivery partner with this phone number is already registered.');
        }
        if (e.code == '42501' || e.message.contains('row-level security')) {
          throw const InventoryException('NOT_AUTHORISED', 'Only signed-in store staff can register delivery partners.');
        }
        throw InventoryException('ERROR', 'Could not register the delivery partner: ${e.message}');
      }
    }

    // Offline demo mode: keep the partner on this device only.
    // Millisecond timestamps collide when two partners are added back to back
    // (duplicate IDs → duplicate list entries); suffix until unique.
    final base = 'rider-${DateTime.now().millisecondsSinceEpoch}';
    var newId = base;
    for (var n = 2; _localRiders.any((r) => r.id == newId); n++) {
      newId = '$base-$n';
    }
    final rider = DeliveryPartnerModel(
      id: newId,
      name: name,
      phone: phone,
      vehicleNumber: vehicleNumber,
      vehicleType: vehicleType,
      status: status, // Defaults to offline
      currentLatitude: DeliveryConfig.defaultStoreLatitude,
      currentLongitude: DeliveryConfig.defaultStoreLongitude,
      rating: 5.0,
      totalDeliveries: 0,
    );

    _localRiders.add(rider);
    await _persistCustomRiders();
    _notifyRidersChanged();
    return rider;
  }

  /// Update a delivery partner's status (e.g. toggle online/offline)
  Future<bool> updateDeliveryPartnerStatus(String riderId, DeliveryPartnerStatus newStatus) async {
    final idx = _localRiders.indexWhere((r) => r.id == riderId);
    if (idx != -1) {
      _localRiders[idx] = _localRiders[idx].copyWith(status: newStatus);
      await _persistCustomRiders();
      _notifyRidersChanged();
    }

    if (_isInitialized) {
      try {
        if (_isUuid(riderId)) {
          await client.rpc('set_rider_status', params: {'p_rider_id': riderId, 'p_status': newStatus.value});
        }
      } catch (e) {
        debugPrint('[SupabaseService] Error updating delivery partner status in DB: $e');
      }
    }
    return true;
  }

  /// Why the last [assignRiderToOrder] returned false.
  String? lastAssignError;

  /// Assign an order to a delivery partner. Returns false (with
  /// [lastAssignError] set) and changes nothing when the database does not
  /// save it: the rider app only sees what the database has.
  Future<bool> assignRiderToOrder({
    required String orderId,
    required String riderId,
  }) async {
    lastAssignError = null;
    final riders = await getDeliveryPartners();
    final rider = riders.firstWhere(
      (r) => r.id == riderId,
      orElse: () => DeliveryPartnerModel(
        id: riderId,
        name: 'Delivery Partner',
        phone: '+91 98765 43210',
        vehicleNumber: 'TS 08 AB 1234',
        status: DeliveryPartnerStatus.offline,
      ),
    );

    final cleanId = orderId.replaceAll('#', '').trim();
    bool matches(OrderModel o) {
      final cleanNum = o.orderNumber.replaceAll('#', '').trim();
      return o.id == orderId || o.id == cleanId || o.orderNumber == orderId || cleanNum == cleanId;
    }

    var orderIdx = _localOrders.indexWhere(matches);
    if (orderIdx == -1) {
      // The Admin board also lists orders that only exist in the database
      // (placed in another browser/session). Track them locally so the
      // assignment reaches the rider app instead of silently doing nothing.
      final all = await getAllStoreOrders();
      final dbOnly = all.where(matches).toList();
      if (dbOnly.isNotEmpty) {
        _localOrders.insert(0, dbOnly.first);
        orderIdx = 0;
      }
    }
    if (orderIdx == -1) {
      debugPrint('[SupabaseService] assignRiderToOrder: order $orderId not found');
      lastAssignError = 'This order was not found. Refresh and try again.';
      return false;
    }

    final now = DateTime.now();

    // 0. Save to the database first; if it refuses, nothing changes here.
    String? dbOrderId;
    if (_isInitialized) {
      dbOrderId = await _writeAssignmentToDb(cleanId, rider, now);
      if (dbOrderId == null) return false;
      // The list may have been refreshed while waiting for the database.
      orderIdx = _localOrders.indexWhere(matches);
    }

    // 1. Update order locally
    String? previousRiderId;
    if (orderIdx != -1) {
      final current = _localOrders[orderIdx];
      previousRiderId = current.riderId;
      _localOrders[orderIdx] = current.copyWith(
        status: OrderStatus.partnerAssigned,
        riderId: rider.id,
        riderName: rider.name,
        // Phase 5: never kept on the order (customers read their orders).
        riderVehicleNumber: rider.vehicleNumber,
        deliveryStage: 'assigned',
        assignedAt: now,
      );
      await _setRiderUnassignedMarker(_localOrders[orderIdx].id, present: false);
      await _persistCustomOrders();
      _notifyOrdersChanged();
    }

    // Reassignment: free the previous rider, otherwise they stay "busy" forever.
    if (previousRiderId != null && previousRiderId != rider.id) {
      await releaseRider(previousRiderId, note: 'order reassigned to ${rider.name}');
    }

    // 2. Mark rider as busy on active order
    final rIdx = _localRiders.indexWhere((r) => r.id == rider.id);
    if (rIdx != -1) {
      _localRiders[rIdx] = _localRiders[rIdx].copyWith(
        status: DeliveryPartnerStatus.busy,
        activeOrderId: orderId,
      );
      await _persistCustomRiders();
      _notifyRidersChanged();
    }

    if (dbOrderId != null) {
      try {
        await client.from('delivery_partners').update({
          'status': 'busy',
          'active_order_id': dbOrderId,
          'updated_at': dbTime(now),
        }).eq('id', rider.id);
      } catch (e) {
        // The order itself is saved, so the rider still receives it.
        debugPrint('[SupabaseService] Error marking rider busy in DB: $e');
      }
    }
    return true;
  }

  /// Saves the assignment on the order row. Returns the order's database id,
  /// or null with [lastAssignError] set when it was not saved.
  Future<String?> _writeAssignmentToDb(String cleanId, DeliveryPartnerModel rider, DateTime now) async {
    if (!_isUuid(rider.id)) {
      lastAssignError = 'Could not assign: ${rider.name} is not registered in the database.';
      return null;
    }
    try {
      final update = client.from('orders').update({
        'order_status': 'partner_assigned',
        'rider_id': rider.id,
        'rider_name': rider.name,
        // The rider's real number is never stored on the order: customers
        // can read their order, and calls go through masking / support.
        'rider_phone': null,
        'rider_vehicle': rider.vehicleNumber,
        'delivery_stage': 'assigned',
        'assigned_at': dbTime(now),
        'updated_at': dbTime(now),
      });
      final rows = await (_isUuid(cleanId)
              ? update.eq('id', cleanId)
              : update.or('order_number.eq.$cleanId,order_number.eq.#$cleanId'))
          .select('id');
      // An update that matches no row is not an error for the database.
      if (rows.isEmpty) {
        lastAssignError = 'Could not assign the rider: this order is not in the database, or your account cannot change it.';
        return null;
      }
      return rows.first['id'] as String;
    } on PostgrestException catch (e) {
      debugPrint('[SupabaseService] Assignment refused: ${e.message} ${e.details}');
      lastAssignError = _orderError(e)?.message ?? 'Could not assign the rider. The database did not accept it.';
    } catch (e) {
      debugPrint('[SupabaseService] Error assigning rider in DB: $e');
      lastAssignError = 'Could not assign the rider: the server could not be reached. Please try again.';
    }
    return null;
  }

  /// Update rider delivery stage (e.g. accepted, reached_store, picked_up, out_for_delivery)
  Future<bool> updateRiderDeliveryStage(String orderId, String stage) async {
    final cleanId = orderId.replaceAll('#', '').trim();
    final orderIdx = _localOrders.indexWhere((o) {
      final cleanNum = o.orderNumber.replaceAll('#', '').trim();
      return o.id == orderId || o.id == cleanId || o.orderNumber == orderId || cleanNum == cleanId;
    });

    final now = DateTime.now();
    final isOutForDelivery = stage == 'picked_up' || stage == 'out_for_delivery';

    if (orderIdx != -1) {
      final current = _localOrders[orderIdx];
      _localOrders[orderIdx] = current.copyWith(
        status: isOutForDelivery ? OrderStatus.outForDelivery : current.status,
        deliveryStage: stage,
        pickedUpAt: stage == 'picked_up' ? now : current.pickedUpAt,
      );
      await _persistCustomOrders();
      _notifyOrdersChanged();
    }

    if (_isInitialized) {
      // Only the assigned rider (or staff) may move the delivery forward; the
      // database checks it and deducts shelf stock at pickup.
      try {
        if (_isUuid(cleanId)) {
          await client.rpc('set_delivery_stage', params: {'p_order_id': cleanId, 'p_stage': stage});
          if (isOutForDelivery) notifyInventoryChanged();
        }
      } catch (e) {
        debugPrint('[SupabaseService] Error updating delivery stage in DB: $e');
      }
    }
    return true;
  }

  /// Reject an order assignment by a delivery partner.
  /// Reverts order back to packing stage and frees the rider to accept other orders.
  /// [reason] (optional) is recorded in the order history for the store team.
  Future<bool> rejectOrderAssignment(String orderId, String riderId, {String? reason, bool countAsRejection = true}) async {
    final cleanId = orderId.replaceAll('#', '').trim();
    final orderIdx = _localOrders.indexWhere((o) {
      final cleanNum = o.orderNumber.replaceAll('#', '').trim();
      return o.id == orderId || o.id == cleanId || o.orderNumber == orderId || cleanNum == cleanId;
    });

    // 1. Reset order assignment
    if (orderIdx != -1) {
      final current = _localOrders[orderIdx];
      _localOrders[orderIdx] = OrderModel(
        id: current.id,
        orderNumber: current.orderNumber,
        userId: current.userId,
        storeId: current.storeId,
        address: current.address,
        items: current.items,
        itemTotal: current.itemTotal,
        discountAmount: current.discountAmount,
        deliveryFee: current.deliveryFee,
        packagingFee: current.packagingFee,
        tipAmount: current.tipAmount,
        grandTotal: current.grandTotal,
        paymentMethod: current.paymentMethod,
        paymentStatus: current.paymentStatus,
        status: OrderStatus.packing,
        deliveryOtp: current.deliveryOtp,
        deliveryInstructions: current.deliveryInstructions,
        cancellationReason: current.cancellationReason,
        cancelledBy: current.cancelledBy,
        cancelledAt: current.cancelledAt,
        refundStatus: current.refundStatus,
        createdAt: current.createdAt,
        estimatedDeliveryMinutes: current.estimatedDeliveryMinutes,
        riderId: null,
        riderName: null,
        riderPhone: null,
        riderVehicleNumber: null,
        deliveryStage: null,
        assignedAt: null,
        pickedUpAt: null,
        deliveredAt: null,
        otpAttempts: current.otpAttempts,
        otpExpiresAt: current.otpExpiresAt,
        replacementFor: current.replacementFor,
        originalOrderNumber: current.originalOrderNumber,
      );
      await _setRiderUnassignedMarker(current.id, present: true);
      await _persistCustomOrders();
      _notifyOrdersChanged();
    }

    // 2. Free rider (clearActiveOrder: `activeOrderId: null` alone is a no-op in copyWith)
    final rIdx = _localRiders.indexWhere((r) => r.id == riderId);
    if (rIdx != -1) {
      _localRiders[rIdx] = _localRiders[rIdx].copyWith(
        status: DeliveryPartnerStatus.online,
        clearActiveOrder: true,
      );
      await _persistCustomRiders();
      _notifyRidersChanged();
    }
    if (countAsRejection) await _incrementRiderRejections(riderId);

    if (_isInitialized) {
      // The assigned rider (declining) or staff (unassigning); the database
      // returns the order to the packed queue and frees the rider.
      try {
        if (_isUuid(cleanId)) {
          await client.rpc('release_order_assignment', params: {
            'p_order_id': cleanId,
            'p_reason': countAsRejection
                ? 'Delivery request declined by rider${reason != null ? ' ($reason)' : ''}'
                : (reason ?? 'Rider unassigned by store'),
          });
        }
      } catch (e) {
        debugPrint('[SupabaseService] Error declining order assignment in DB: $e');
      }
    }
    return true;
  }

  /// Secure Doorstep OTP Verification
  /// Conforms to Requirement #3:
  /// - Enforces maximum 3 attempts
  /// - Concurrency/lockout protection
  /// - Validates OTP expiry
  /// - Marks order delivered and logs delivered_at on success
  Future<Map<String, dynamic>> verifyDoorstepOtp({
    required String orderId,
    required String enteredOtp,
    required String riderId,
  }) async {
    final cleanId = orderId.replaceAll('#', '').trim();

    if (_isInitialized) {
      try {
        final res = await client.rpc('verify_doorstep_otp', params: {
          'p_order_id': cleanId,
          'p_entered_otp': enteredOtp.trim(),
          'p_rider_id': riderId,
        });
        if (res is Map<String, dynamic>) {
          if (res['success'] == true) {
            await updateOrderStatus(orderId, OrderStatus.delivered);
            // The RPC already released the rider in the DB; mirror it locally
            // so this device's state matches without waiting for a refetch.
            await _completeDeliveryLocally(orderId, riderId);
          }
          return res;
        }
      } catch (e) {
        debugPrint('[SupabaseService] verify_doorstep_otp RPC call failed, falling back to secure local validator: $e');
      }
    }

    // Secure local verification fallback (same business logic as backend RPC)
    final order = getOrderById(orderId) ?? getOrderById(cleanId) ?? getOrderById('#$cleanId');
    if (order == null) {
      return {'success': false, 'error': 'Order not found'};
    }

    // 1. Verify rider assignment
    if (order.riderId != null && order.riderId != riderId) {
      return {'success': false, 'error': 'You are not assigned to this delivery'};
    }

    // 2. Check if already delivered or cancelled
    if (order.status == OrderStatus.delivered) {
      return {'success': false, 'error': 'Order has already been delivered'};
    }
    if (order.status == OrderStatus.cancelled) {
      return {'success': false, 'error': 'Order was cancelled and cannot be delivered'};
    }

    // 3. Check attempts lockout (Max 3 attempts)
    if (order.otpAttempts >= DeliveryConfig.maxOtpAttempts) {
      return {
        'success': false,
        'locked': true,
        'remaining_attempts': 0,
        'error': 'Maximum OTP verification attempts exceeded. Order is locked. Please contact store support.',
      };
    }

    // 4. Validate OTP expiry
    if (order.otpExpiresAt != null && DateTime.now().isAfter(order.otpExpiresAt!)) {
      return {
        'success': false,
        'expired': true,
        'error': 'Delivery OTP has expired. Please ask the customer to request support.',
      };
    }

    // 5. Compare entered OTP against order.deliveryOtp
    if (order.deliveryOtp.trim() != enteredOtp.trim()) {
      final newAttempts = order.otpAttempts + 1;
      final remaining = (DeliveryConfig.maxOtpAttempts - newAttempts).clamp(0, DeliveryConfig.maxOtpAttempts);

      final orderIdx = _localOrders.indexWhere((o) => o.id == order.id || o.orderNumber == order.orderNumber);
      if (orderIdx != -1) {
        _localOrders[orderIdx] = _localOrders[orderIdx].copyWith(otpAttempts: newAttempts);
        await _persistCustomOrders();
        _notifyOrdersChanged();
      }

      return {
        'success': false,
        'remaining_attempts': remaining,
        'locked': remaining <= 0,
        'error': remaining > 0
            ? 'Incorrect OTP. $remaining attempt(s) remaining.'
            : 'Maximum OTP verification attempts exceeded. Order is locked.',
      };
    }

    // 6. OTP Correct! Transition order to delivered
    await updateOrderStatus(order.id, OrderStatus.delivered);
    // 7. Mark delivered locally, release the rider & count the delivery
    await _completeDeliveryLocally(order.id, riderId);

    return {
      'success': true,
      'message': 'Delivery verified and marked as delivered successfully.',
    };
  }

  // ==========================================
  // DELIVERY PARTNER APP SUPPORT
  // ==========================================

  static const String _riderUnassignedKeyPrefix = 'qb_rider_unassigned_';
  static const String _riderRejectionsKeyPrefix = 'qb_rider_rejections_';

  /// Tombstone marking that an order's rider was deliberately removed, so other
  /// tabs clear their copy instead of keeping the stale rider (see loader).
  Future<void> _setRiderUnassignedMarker(String orderId, {required bool present}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (present) {
        await prefs.setString('$_riderUnassignedKeyPrefix$orderId', DateTime.now().toIso8601String());
      } else {
        await prefs.remove('$_riderUnassignedKeyPrefix$orderId');
      }
    } catch (e) {
      debugPrint('[SupabaseService] Error updating rider un-assignment marker: $e');
    }
  }

  Future<void> _incrementRiderRejections(String riderId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = '$_riderRejectionsKeyPrefix$riderId';
      await prefs.setInt(key, (prefs.getInt(key) ?? 0) + 1);
    } catch (_) {}
  }

  /// Number of delivery requests this rider has declined (acceptance rate).
  Future<int> getRiderRejectionCount(String riderId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getInt('$_riderRejectionsKeyPrefix$riderId') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// Marks the order delivered locally and frees the rider (+1 delivery).
  Future<void> _completeDeliveryLocally(String orderId, String riderId) async {
    final cleanId = orderId.replaceAll('#', '').trim();
    final orderIdx = _localOrders.indexWhere((o) {
      final cleanNum = o.orderNumber.replaceAll('#', '').trim();
      return o.id == orderId || o.id == cleanId || o.orderNumber == orderId || cleanNum == cleanId;
    });
    if (orderIdx != -1) {
      _localOrders[orderIdx] = _localOrders[orderIdx].copyWith(
        status: OrderStatus.delivered,
        deliveryStage: 'delivered',
        deliveredAt: DateTime.now(),
      );
      await _persistCustomOrders();
      _notifyOrdersChanged();
    }

    final rIdx = _localRiders.indexWhere((r) => r.id == riderId);
    if (rIdx != -1) {
      _localRiders[rIdx] = _localRiders[rIdx].copyWith(
        totalDeliveries: _localRiders[rIdx].totalDeliveries + 1,
        status: DeliveryPartnerStatus.online, // Free for new orders
        clearActiveOrder: true,
      );
      await _persistCustomRiders();
      _notifyRidersChanged();
    }
  }

  /// Frees a rider whose active order ended outside the rider app
  /// (e.g. cancelled by the customer or store). Does not count a delivery.
  Future<void> releaseRider(String riderId, {String? note}) async {
    final rIdx = _localRiders.indexWhere((r) => r.id == riderId);
    if (rIdx != -1) {
      final current = _localRiders[rIdx];
      _localRiders[rIdx] = current.copyWith(
        status: current.isOffline ? DeliveryPartnerStatus.offline : DeliveryPartnerStatus.online,
        clearActiveOrder: true,
      );
      await _persistCustomRiders();
      _notifyRidersChanged();
    }
    if (_isInitialized && _isUuid(riderId)) {
      try {
        await client.rpc('set_rider_status', params: {
          'p_rider_id': riderId,
          'p_status': 'online',
          'p_clear_active_order': true,
        });
      } catch (e) {
        debugPrint('[SupabaseService] Error releasing rider in DB: $e');
      }
    }
    if (note != null) debugPrint('[SupabaseService] Rider $riderId released: $note');
  }

  /// Before sign-in: whether [phone] belongs to a registered partner, and
  /// their first name for the greeting. Nothing else is revealed.
  Future<({bool registered, String? firstName})> riderLookup(String phone) async {
    final res = await client.rpc('rider_lookup', params: {'p_phone': phone});
    final m = Map<String, dynamic>.from(res as Map);
    return (registered: m['registered'] == true, firstName: m['first_name'] as String?);
  }

  /// After phone OTP sign-in: links this login to the partner record with the
  /// same verified number and returns it.
  Future<DeliveryPartnerModel> linkRiderAccount() async {
    try {
      final res = await client.rpc('link_rider_account');
      final rider = DeliveryPartnerModel.fromJson(Map<String, dynamic>.from(res as Map));
      final idx = _localRiders.indexWhere((r) => r.id == rider.id);
      if (idx == -1) {
        _localRiders.add(rider);
      } else {
        _localRiders[idx] = rider;
      }
      return rider;
    } on PostgrestException catch (e) {
      throw _orderError(e) ?? InventoryException('ERROR', e.message);
    }
  }

  /// Finds a registered delivery partner by mobile number (formatting-insensitive,
  /// compares the last 10 digits).
  Future<DeliveryPartnerModel?> findDeliveryPartnerByPhone(String phone) async {
    String digits(String s) {
      final d = s.replaceAll(RegExp(r'\D'), '');
      return d.length > 10 ? d.substring(d.length - 10) : d;
    }

    final wanted = digits(phone);
    if (wanted.length != 10) return null;
    final all = await getDeliveryPartners();
    for (final r in all) {
      if (digits(r.phone) == wanted) return r;
    }
    return null;
  }

  /// Store unassigns the rider (Admin Panel). Returns the order to packing and
  /// frees the rider without counting it against their acceptance rate.
  Future<bool> unassignRider(String orderId, {String reason = 'Unassigned by store'}) async {
    final order = getOrderById(orderId);
    final riderId = order?.riderId;
    if (order == null || riderId == null) return false;
    return rejectOrderAssignment(order.id, riderId, reason: reason, countAsRejection: false);
  }

  /// Rider records a problem with a delivery (customer unreachable, wrong
  /// address, …). The order is flagged `issue_reported` for the store team,
  /// who decide whether to reassign or cancel it from the Admin Panel.
  Future<bool> reportDeliveryIssue({
    required String orderId,
    required String riderId,
    required String reason,
    String? note,
    String? category,
  }) async {
    lastIssueTicketNumber = null;
    final cleanId = orderId.replaceAll('#', '').trim();
    final orderIdx = _localOrders.indexWhere((o) {
      final cleanNum = o.orderNumber.replaceAll('#', '').trim();
      return o.id == orderId || o.id == cleanId || o.orderNumber == orderId || cleanNum == cleanId;
    });
    if (orderIdx != -1) {
      if (_localOrders[orderIdx].riderId != riderId) return false;
      _localOrders[orderIdx] = _localOrders[orderIdx].copyWith(deliveryStage: 'issue_reported');
      await _persistCustomOrders();
      _notifyOrdersChanged();
    }

    final message = 'Rider reported issue: $reason${(note ?? '').trim().isNotEmpty ? ' — ${note!.trim()}' : ''}';
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('qb_rider_issue_$cleanId', message);
    } catch (_) {}

    if (_isInitialized && _isUuid(cleanId)) {
      // Phase 3: flag the order and open a support ticket in one step.
      var flagged = false;
      if (category != null) {
        try {
          final res = await client.rpc('report_delivery_issue', params: {
            'p_order_id': cleanId,
            'p_category': category,
            'p_note': (note ?? '').trim().isEmpty ? null : note!.trim(),
          });
          lastIssueTicketNumber = (res as Map)['ticket_number']?.toString();
          flagged = true;
          supportNotifier.value++;
        } catch (e) {
          // Support migration not applied yet: fall back to flagging only.
          debugPrint('[SupabaseService] report_delivery_issue unavailable, flagging only: $e');
        }
      }
      if (!flagged) {
        try {
          await client.rpc('set_delivery_stage', params: {
            'p_order_id': cleanId,
            'p_stage': 'issue_reported',
            'p_note': message,
          });
        } catch (e) {
          debugPrint('[SupabaseService] Error reporting delivery issue in DB: $e');
        }
      }
    }
    return true;
  }

  /// Ticket number opened by the last [reportDeliveryIssue], if any.
  String? lastIssueTicketNumber;

  /// The issue text a rider reported for [orderId], if any.
  Future<String?> getReportedIssue(String orderId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString('qb_rider_issue_${orderId.replaceAll('#', '').trim()}');
    } catch (_) {
      return null;
    }
  }

  /// Orders assigned to [riderId], sanitised for the rider (no delivery OTP).
  ///
  /// Local orders are re-read from shared storage (cross-tab sync). Database
  /// orders are read through `rider_orders_view`, which excludes the
  /// `delivery_otp` column — the rider app never selects from `orders` directly.
  Future<List<OrderModel>> getRiderOrders(String riderId) async {
    if (_localOrders.isEmpty) {
      _seedSampleOrder('00000000-0000-0000-0000-000000000000');
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      _loadCustomOrdersFromPrefs(prefs);
      for (int i = 0; i < _localOrders.length; i++) {
        _localOrders[i] = _syncOrderWithLatestStatus(_localOrders[i], prefs);
      }
    } catch (_) {}

    final result = <OrderModel>[
      for (final o in _localOrders)
        if (o.riderId == riderId) o.toRiderView(),
    ];

    if (_isInitialized && _isUuid(riderId)) {
      try {
        final rows = await client
            .from('rider_orders_view')
            .select()
            .eq('rider_id', riderId)
            .order('created_at', ascending: false)
            .limit(100) as List<dynamic>;
        final ids = rows.map((r) => (r as Map<String, dynamic>)['id'] as String).toList();
        final itemsByOrder = <String, List<dynamic>>{};
        if (ids.isNotEmpty) {
          final items = await client.from('order_items').select().inFilter('order_id', ids) as List<dynamic>;
          for (final it in items) {
            final m = it as Map<String, dynamic>;
            itemsByOrder.putIfAbsent(m['order_id'] as String, () => []).add(m);
          }
        }
        for (final row in rows) {
          final map = Map<String, dynamic>.from(row as Map<String, dynamic>);
          map['order_items'] = itemsByOrder[map['id']] ?? const [];
          final (items, cleanInstructions) = _extractItemsAndInstructions(map);
          map['delivery_instructions'] = cleanInstructions;
          final dbOrder = OrderModel.fromJson(map, items: items).toRiderView();
          if (!result.any((o) => o.id == dbOrder.id || o.orderNumber == dbOrder.orderNumber)) {
            result.add(dbOrder);
          }
        }
      } catch (e) {
        debugPrint('[SupabaseService] Error fetching rider orders view: $e');
      }
    }

    result.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return result;
  }

  /// Add or update an order in memory (useful for testing and deterministic local state)
  void seedOrder(OrderModel order) {
    _localOrders.removeWhere((o) => o.id == order.id || o.orderNumber == order.orderNumber);
    _localOrders.insert(0, order);
    _notifyOrdersChanged();
  }
}
