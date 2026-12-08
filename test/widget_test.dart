import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:quick_basket/main.dart';
import 'package:quick_basket/core/constants/app_strings.dart';
import 'package:quick_basket/features/home/screens/home_screen.dart';
import 'package:quick_basket/features/order/screens/order_tracking_screen.dart';
import 'package:quick_basket/features/admin/pages/admin_overview_page.dart';
import 'package:quick_basket/features/admin/screens/admin_categories_screen.dart';
import 'package:quick_basket/features/admin/screens/admin_dashboard_screen.dart';
import 'package:quick_basket/features/admin/pages/admin_delivery_partners_page.dart';
import 'package:quick_basket/features/admin/widgets/add_delivery_partner_dialog.dart';
import 'package:quick_basket/features/admin/widgets/assign_rider_dialog.dart';
import 'package:quick_basket/features/admin/widgets/admin_sidebar.dart';
import 'package:quick_basket/features/rider/controllers/rider_session.dart';
import 'package:quick_basket/features/rider/screens/delivery_flow_screens.dart';
import 'package:quick_basket/features/rider/screens/rider_shell.dart';
import 'package:quick_basket/services/supabase_service.dart';
import 'package:quick_basket/models/order_model.dart';
import 'package:quick_basket/models/cart_item_model.dart';
import 'package:quick_basket/models/inventory_models.dart';
import 'package:quick_basket/models/product_model.dart';
import 'package:quick_basket/models/review_models.dart';
import 'package:quick_basket/features/order/widgets/rate_order_sheet.dart';
import 'package:quick_basket/features/rider/screens/profile_screens.dart';
import 'package:quick_basket/models/address_model.dart';
import 'package:quick_basket/models/delivery_area_model.dart';
import 'package:quick_basket/models/delivery_partner_model.dart';
import 'package:quick_basket/core/config/delivery_config.dart';
import 'package:quick_basket/shared_widgets/product_card.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    RiderSession().resetForTest();
  });

  void useSize(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() => tester.view.resetPhysicalSize());
  }

  testWidgets('Mobile storefront smoke test with bottom navigation', (WidgetTester tester) async {
    useSize(tester, const Size(390, 844));

    await tester.pumpWidget(const QuickBasketApp(useGoogleFonts: false));
    await tester.pump();

    // Home list renders with real height
    final listViews = find.byType(ListView);
    expect(listViews, findsWidgets);
    expect(tester.getSize(listViews.first).height, greaterThan(100.0));

    // Header + sections from the approved design (Nizampet 500090 dark store ETA)
    expect(find.text('11 minutes'), findsOneWidget);
    expect(find.text(AppStrings.exploreCategories), findsOneWidget);

    // Scroll to reveal product rails
    await tester.drag(find.byType(ListView).first, const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(find.text(AppStrings.dealsAndDiscounts), findsOneWidget);

    // Profile tab shows the guest login card
    await tester.tap(find.text(AppStrings.navProfile));
    await tester.pumpAndSettle();
    expect(find.text('Login or Sign Up'), findsOneWidget);
    expect(find.text('Login with Mobile Number'), findsOneWidget);

    // Categories tab shows grouped categories
    await tester.tap(find.text(AppStrings.navCategories));
    await tester.pumpAndSettle();
    expect(find.text('All Categories'), findsOneWidget);

    // Cart tab empty state
    await tester.tap(find.text(AppStrings.navCart));
    await tester.pumpAndSettle();
    expect(find.text('Your cart is empty'), findsOneWidget);

    // Orders tab
    await tester.tap(find.text(AppStrings.navOrders));
    await tester.pumpAndSettle();
    expect(find.text('My Orders'), findsOneWidget);

    // Back to Home
    await tester.tap(find.text(AppStrings.navHome));
    await tester.pumpAndSettle();
    expect(find.text(AppStrings.exploreCategories), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Desktop storefront uses header navigation and adds to cart', (WidgetTester tester) async {
    useSize(tester, const Size(1440, 900));

    await tester.pumpWidget(const QuickBasketApp(useGoogleFonts: false));
    await tester.pump();

    // Desktop header (no bottom navigation)
    expect(find.text('Delivery in 11 minutes'), findsWidgets);
    expect(find.text('Account'), findsOneWidget);
    expect(find.text('My cart'), findsOneWidget);

    // Add the first product to the cart; header cart button updates
    await tester.ensureVisible(find.text('ADD').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('ADD').first);
    await tester.pumpAndSettle();
    expect(find.text('1 item'), findsOneWidget);

    // Cart button opens the desktop checkout
    await tester.tap(find.text('1 item'));
    await tester.pumpAndSettle();
    expect(find.text('Checkout'), findsOneWidget);
    expect(find.text('Delivery address'), findsOneWidget);
    expect(find.text('Payment method'), findsOneWidget);

    // Account opens profile
    await tester.tap(find.text('Account'));
    await tester.pumpAndSettle();
    expect(find.text('Login or Sign Up'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Admin Login Screen smoke test', (WidgetTester tester) async {
    useSize(tester, const Size(1200, 800));

    await tester.pumpWidget(const QuickBasketApp(useGoogleFonts: false));
    await tester.pump();

    final BuildContext context = tester.element(find.byType(HomeScreen));
    Navigator.pushNamed(context, '/admin');
    await tester.pumpAndSettle();

    expect(find.text('STORE STAFF PORTAL'), findsOneWidget);
    expect(find.text('Sign in to dashboard'), findsOneWidget);
    // Staff sign in with a real Supabase Auth account; no built-in
    // credentials or demo shortcut ship in the app.
    expect(find.text('Use demo manager account'), findsNothing);
    expect(find.textContaining('admin123'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Real-time order status tracking reacts to SupabaseService update', (WidgetTester tester) async {
    useSize(tester, const Size(390, 844));

    // 1. Ensure sample orders are seeded
    await SupabaseService().getUserOrders('test-user');
    await SupabaseService().updateOrderStatus('#QB-93108', OrderStatus.outForDelivery);
    final activeOrder = SupabaseService().getOrderById('#QB-93108');
    expect(activeOrder, isNotNull);

    // 2. Pump OrderTrackingScreen
    await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(order: activeOrder!)));
    await tester.pump();

    // Verify initial status
    expect(find.text('Order #QB-93108'), findsOneWidget);
    expect(find.text('Delivery OTP'), findsOneWidget);

    // 3. Simulate Store Manager updating order status to Delivered
    await SupabaseService().updateOrderStatus('#QB-93108', OrderStatus.delivered);
    await tester.pump(const Duration(milliseconds: 200));

    // 4. Tracking screen reacts: delivered headline, OTP card removed
    expect(find.text('Delivered — enjoy!'), findsOneWidget);
    expect(find.text('Delivery OTP'), findsNothing);

    // 5. Clean up timers by unmounting widget
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Customer Orders tab updates in real-time when admin marks order delivered', (WidgetTester tester) async {
    useSize(tester, const Size(390, 844));

    // 1. Seed orders so #QB-93108 is outForDelivery
    await SupabaseService().updateOrderStatus('#QB-93108', OrderStatus.outForDelivery);

    await tester.pumpWidget(const QuickBasketApp(useGoogleFonts: false));
    await tester.pump();

    // 2. Tap Orders tab
    await tester.tap(find.text(AppStrings.navOrders));
    await tester.pumpAndSettle();

    // 3. Active order shows a Track order action
    expect(find.text('Track order'), findsOneWidget);

    // 4. Admin marks order delivered (across tabs / backend)
    await SupabaseService().updateOrderStatus('#QB-93108', OrderStatus.delivered);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    // 5. Track action disappears; card shows Delivered + Reorder
    expect(find.text('Track order'), findsNothing);
    expect(find.text('Delivered'), findsWidgets);
    expect(find.text('Reorder'), findsWidgets);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Admin Live Orders board gives clear feedback and supports undo', (WidgetTester tester) async {
    useSize(tester, const Size(1440, 1000));

    await SupabaseService().getAllStoreOrders();
    await SupabaseService().updateOrderStatus('#QB-93108', OrderStatus.placed);

    await tester.pumpWidget(MaterialApp(
      home: AdminDashboardScreen(
        managerData: const {'name': 'Store Manager', 'email': 'manager@quickbasket.com'},
      ),
    ));
    await tester.pumpAndSettle();

    // Open the Live Orders board from the sidebar
    await tester.tap(find.text('Live Orders').first);
    await tester.pumpAndSettle();
    expect(find.text('New orders'), findsOneWidget);

    // Accept the new order
    await tester.tap(find.text('Accept order').first);
    await tester.pumpAndSettle();

    // Clear feedback: banner, highlighted card, next-step hint
    expect(find.text('Order #QB-93108 accepted'), findsOneWidget);
    expect(find.text('Just accepted'), findsOneWidget);
    expect(SupabaseService().getOrderById('#QB-93108')!.status, OrderStatus.confirmed);

    // Undo returns the order to New orders
    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(SupabaseService().getOrderById('#QB-93108')!.status, OrderStatus.placed);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Dynamic Category & Subcategory CRUD and Admin Categories Screen test', (WidgetTester tester) async {
    useSize(tester, const Size(1200, 800));

    // 1. Create a dynamic category via SupabaseService
    final newCategory = await SupabaseService().createCategory(
      name: 'Gourmet Organic',
      slug: 'gourmet-organic',
      iconName: 'eco',
      colorHex: '#E8F5E9',
      displayOrder: 99,
      isActive: true,
    );
    expect(newCategory.name, 'Gourmet Organic');

    // 2. Fetch categories and verify the new category is present
    final categories = await SupabaseService().getCategories();
    expect(categories.any((c) => c.name == 'Gourmet Organic'), isTrue);

    // 3. Create a dynamic subcategory assigned under Gourmet Organic
    final newSubcategory = await SupabaseService().createSubcategory(
      categoryId: newCategory.id,
      name: 'Organic Honey',
      slug: 'organic-honey',
      displayOrder: 1,
      isActive: true,
    );
    expect(newSubcategory.name, 'Organic Honey');
    expect(newSubcategory.categoryId, newCategory.id);

    // 4. Verify subcategories for this category
    final subs = await SupabaseService().getSubcategories(categoryId: newCategory.id);
    expect(subs.any((s) => s.name == 'Organic Honey'), isTrue);

    // 5. Toggle subcategory status to inactive
    await SupabaseService().toggleSubcategoryStatus(newSubcategory.id, false);
    final activeSubs = await SupabaseService().getSubcategories(categoryId: newCategory.id, includeInactive: false);
    expect(activeSubs.any((s) => s.name == 'Organic Honey'), isFalse);

    // 6. Toggle category status to inactive
    await SupabaseService().toggleCategoryStatus(newCategory.id, false);
    final activeCategories = await SupabaseService().getCategories();
    expect(activeCategories.any((c) => c.name == 'Gourmet Organic'), isFalse);

    // 7. Pump AdminCategoriesScreen and verify the master-detail UI renders
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: AdminCategoriesScreen(embedded: true))));
    await tester.pumpAndSettle();

    expect(find.text('Categories & Subcategories'), findsOneWidget);
    expect(find.text('Add Category'), findsOneWidget);
    expect(find.text('Add Subcategory'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Live stock capping and out-of-stock badges enforce limits correctly', (WidgetTester tester) async {
    useSize(tester, const Size(1440, 900));

    await tester.pumpWidget(const QuickBasketApp(useGoogleFonts: false));
    await tester.pump();

    // Verify out-of-stock indicators exist for prod-4 (Fresh Hydroponic Spinach, stock 0)
    expect(find.text('OUT OF STOCK'), findsWidgets);
    expect(find.text('Sold out'), findsWidgets);

    // Verify low-stock indicator exists for prod-7 (Cold Pressed Tender Coconut Water, stock 2)
    expect(find.text('Only 2 left'), findsWidgets);

    // Add low-stock product (prod-7) to cart
    final coconutAddFinder = find.ancestor(
      of: find.text('Cold Pressed Tender Coconut Water'),
      matching: find.byType(ProductCard),
    );
    expect(coconutAddFinder, findsWidgets);

    // Tap ADD on Cold Pressed Tender Coconut Water
    final addBtn = find.descendant(of: coconutAddFinder.first, matching: find.text('ADD'));
    await tester.ensureVisible(addBtn);
    await tester.pumpAndSettle();
    await tester.tap(addBtn);
    await tester.pumpAndSettle();

    // Now quantity is 1. Tap '+' to reach max stock (2)
    final plusBtn = find.descendant(of: coconutAddFinder.first, matching: find.byIcon(Icons.add_rounded));
    await tester.tap(plusBtn);
    await tester.pumpAndSettle();

    // Quantity should be 2
    expect(find.descendant(of: coconutAddFinder.first, matching: find.text('2')), findsOneWidget);

    // Tap '+' again when max stock (2) is reached
    await tester.tap(plusBtn);
    await tester.pumpAndSettle();

    // Quantity must stay 2 (capped) and notification must be shown
    expect(find.descendant(of: coconutAddFinder.first, matching: find.text('2')), findsOneWidget);
    expect(find.text('Only 2 units available for Cold Pressed Tender Coconut Water'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  test('Inventory values are read from the database: available = shelf - reserved', () {
    final v = ProductVariant.fromJson({
      'id': 'v1', 'product_id': 'p1', 'unit': '1 Litre', 'mrp': 60, 'selling_price': 54,
      'stock_quantity': 30, 'reserved_quantity': 3, 'pack_size': 1000, 'base_unit': 'ml', 'reorder_level': 15, 'sku': 'VAR-1-2',
    });
    expect(v.shelfQuantity, 30);
    expect(v.reservedQuantity, 3);
    expect(v.stockQuantity, 27, reason: 'customers can buy shelf minus reserved');
    expect(v.isOutOfStock, isFalse);

    final allReserved = ProductVariant.fromJson({
      'id': 'v2', 'product_id': 'p1', 'unit': '200 ml', 'mrp': 55, 'selling_price': 49,
      'stock_quantity': 5, 'reserved_quantity': 5,
    });
    expect(allReserved.stockQuantity, 0);
    expect(allReserved.isOutOfStock, isTrue, reason: 'stock held for orders cannot be sold again');
  });

  test('Shared pool: 1 kg and 2 kg onion packs sell from one physical stock', () {
    final onions = ProductModel.fromJson({
      'id': 'p9', 'name': 'Fresh Red Onions', 'category_id': 'c1', 'image_url': '',
      'brands': {'name': 'Farm Fresh'},
      'inventory_mode': 'shared', 'stock_base_unit': 'g',
      'shared_stock': 40000, 'shared_reserved': 1000, 'shared_reorder_level': 15000,
      'variants': [
        {'id': 'b', 'product_id': 'p9', 'unit': '2 kg', 'mrp': 90, 'selling_price': 65, 'stock_quantity': 0, 'pack_size': 2000, 'base_unit': 'g', 'sku': 'VAR-9-2'},
        {'id': 'a', 'product_id': 'p9', 'unit': '1 kg', 'mrp': 45, 'selling_price': 34, 'stock_quantity': 0, 'pack_size': 1000, 'base_unit': 'g', 'sku': 'VAR-9-1'},
      ],
    });
    expect(onions.brand, 'Farm Fresh');
    expect(onions.isSharedStock, isTrue);
    expect(onions.sharedAvailable, 39000);
    expect(onions.defaultVariant.unit, '1 kg', reason: 'catalog order is kept');
    expect(onions.variants.firstWhere((v) => v.unit == '1 kg').stockQuantity, 39);
    expect(onions.variants.firstWhere((v) => v.unit == '2 kg').stockQuantity, 19);
  });

  test('Database refusals become clear messages', () {
    final short = InventoryException.fromDatabase(
      'INSUFFICIENT_STOCK',
      '[{"name":"Cold Pressed Tender Coconut Water","unit":"200 ml","requested":3,"available":1}]',
    );
    expect(short.message, 'Only 1 left of Cold Pressed Tender Coconut Water (200 ml)');
    expect(short.shortItems.single['requested'], 3);
    expect(InventoryException.fromDatabase('INSUFFICIENT_STOCK', '[{"name":"Spinach","available":0}]').message,
        'Spinach is out of stock');
    expect(InventoryException.fromDatabase('BELOW_RESERVED', '{"reserved":4,"unit":"pack"}').message,
        contains('reserved for placed orders'));
    expect(InventoryException.isInventoryCode('INSUFFICIENT_STOCK'), isTrue);
    expect(InventoryException.isInventoryCode('duplicate key'), isFalse);
  });

  test('Order-security refusals from the database become clear messages', () {
    expect(InventoryException.isInventoryCode('CANCEL_WINDOW_CLOSED'), isTrue);
    expect(InventoryException.fromDatabase('CANCEL_WINDOW_CLOSED', null).message, contains('60-second window'));
    expect(InventoryException.fromDatabase('NOT_YOUR_ORDER', null).message, 'This order belongs to a different account.');
    expect(InventoryException.fromDatabase('SIGN_IN_REQUIRED', null).message, 'Please sign in to continue.');
    expect(InventoryException.fromDatabase('NOT_ASSIGNED_TO_YOU', null).message, 'This order is not assigned to you.');
    expect(InventoryException.fromDatabase('NOT_A_RIDER', 'This number is not registered as a Quick Basket delivery partner.').message,
        contains('not registered'));
    expect(InventoryException.fromDatabase('RIDER_ALREADY_LINKED', null).message, contains('another login'));
    // Rider-facing errors print the readable message, not a code.
    expect(const InventoryException('NOT_ASSIGNED_TO_YOU', 'This order is not assigned to you.').toString(),
        'This order is not assigned to you.');
  });

  test('Ratings: real counts, "New" before the first review', () {
    final unrated = ProductModel.fromJson({
      'id': 'p1', 'name': 'Milk', 'category_id': 'c', 'image_url': '', 'rating': null, 'review_count': 0, 'variants': [],
    });
    expect(unrated.ratingLabel, 'New');
    final rated = ProductModel.fromJson({
      'id': 'p2', 'name': 'Milk', 'category_id': 'c', 'image_url': '', 'rating': 4.5, 'review_count': 12, 'variants': [],
    });
    expect(rated.ratingLabel, '4.5 (12)');

    final newRider = DeliveryPartnerModel.fromJson({'id': 'r1', 'name': 'Kiran', 'phone': '1', 'rating': null, 'rating_count': 0});
    expect(newRider.hasRating, isFalse);
    expect(newRider.ratingLabel, 'New');
    final ratedRider = DeliveryPartnerModel.fromJson({'id': 'r2', 'name': 'Kiran', 'phone': '1', 'rating': 4.7, 'rating_count': 9});
    expect(ratedRider.ratingLabel, '4.7');
    // Offline demo riders keep their sample rating.
    expect(DeliveryPartnerModel(id: 'x', name: 'Demo', phone: '1', vehicleNumber: 'v', rating: 4.9).ratingLabel, '4.9');
  });

  test('Review state and rider feedback are read from the database response', () {
    final s = OrderReviewState.fromJson({
      'order_id': 'o1', 'can_review': true, 'has_rider': true, 'rider_name': 'Kiran',
      'rider': {'rating': 2, 'tags': ['late'], 'comment': 'x', 'editable': true, 'created_at': '2026-12-01T10:00:00Z',
                'editable_until': '2026-12-02T10:00:00Z'},
      'products': [{'variant_id': 'v1', 'rating': 5, 'editable': false}],
    });
    expect(s.rider!.rating, 2);
    expect(s.productReview('v1')!.rating, 5);
    expect(s.productReview('v2'), isNull);
    expect(s.canSubmitOrEdit, isTrue);

    final fb = RiderFeedback.fromJson({
      'rating': 4.5, 'rating_count': 2, 'stars': {'1': 0, '2': 0, '3': 0, '4': 1, '5': 1},
      'tags': {'on_time': 2}, 'recent': [{'rating': 5, 'tags': ['on_time'], 'date': '2026-12-01'}],
    });
    expect(fb.stars[5], 1);
    expect(fb.tags['on_time'], 2);
    expect(fb.recent.single.rating, 5);
    expect(RiderReviewTags.label('careful_handling'), 'Handled with care');
    expect(InventoryException.fromDatabase('REVIEW_LOCKED', null).message, contains('24 hours'));
    expect(InventoryException.fromDatabase('REVIEW_WINDOW_CLOSED', null).message, contains('7 days'));
  });

  testWidgets('Rate order sheet: stars reveal matching feedback tags and ratings are required', (WidgetTester tester) async {
    useSize(tester, const Size(430, 900));
    final products = await SupabaseService().getProducts();
    final milk = products.firstWhere((p) => p.id == 'prod-1');
    final order = OrderModel(
      id: 'rate-1',
      orderNumber: 'QB-RATE1',
      userId: 'u',
      items: [CartItemModel(product: milk, variant: milk.defaultVariant, quantity: 1)],
      itemTotal: 28,
      grandTotal: 33,
      paymentMethod: 'cod',
      status: OrderStatus.delivered,
      riderName: 'Kiran Das',
    );
    const state = OrderReviewState(orderId: 'rate-1', canReview: true, hasRider: true, riderName: 'Kiran Das');
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (ctx) {
      return ElevatedButton(onPressed: () => RateOrderSheet.show(ctx, order: order, state: state), child: const Text('open'));
    }))));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('Delivery by Kiran Das'), findsOneWidget);
    expect(find.text('Fresh Cow Milk'), findsOneWidget);
    expect(find.text('Polite'), findsNothing, reason: 'tags appear after choosing stars');

    await tester.tap(find.text('Submit ratings'));
    await tester.pump();
    expect(find.text('Tap the stars to rate the delivery or a product.'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('5 stars').first);
    await tester.pump();
    expect(find.text('Polite'), findsOneWidget);
    expect(find.text('Rude'), findsNothing);

    await tester.tap(find.bySemanticsLabel('2 stars').first);
    await tester.pump();
    expect(find.text('Late'), findsOneWidget);
    expect(find.text('Polite'), findsNothing);
    expect(find.textContaining('not to the delivery partner'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Rider feedback screen shows "No ratings yet" without data', (WidgetTester tester) async {
    useSize(tester, const Size(390, 844));
    await tester.pumpWidget(const MaterialApp(home: RiderFeedbackScreen()));
    await tester.pumpAndSettle();
    expect(find.text('No ratings yet'), findsOneWidget);
    expect(find.textContaining('names and written comments are not shown'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  test('Units convert to base units the same way as the catalog migration', () {
    expect(StockUnits.parse('2 kg'), (2000, 'g'));
    expect(StockUnits.parse('1 Litre'), (1000, 'ml'));
    expect(StockUnits.parse('500 g (3-4 pcs)'), (500, 'g'));
    expect(StockUnits.parse('Pack of 6 Cans'), (6, 'pc'));
    expect(StockUnits.parse('Pack of 4 x 75 g'), (300, 'g'));
    expect(StockUnits.parse('1.2 kg'), (1200, 'g'));
    expect(StockUnits.base(80000, 'g'), '80 kg');
    expect(StockUnits.base(1500, 'ml'), '1.5 L');
    expect(StockUnits.base(250, 'g'), '250 g');
    expect(StockUnits.packs(1), '1 pack');
  });

  testWidgets('Customer cancellation within 60s works; the app never edits stock itself', (WidgetTester tester) async {
    useSize(tester, const Size(1440, 900));

    final products = await SupabaseService().getProducts();
    final coconut = products.firstWhere((p) => p.id == 'prod-7');
    final stockBefore = coconut.defaultVariant.stockQuantity;

    final cartItem = CartItemModel(product: coconut, variant: coconut.defaultVariant, quantity: 1);
    final order = await SupabaseService().createOrder(
      userId: 'test-user-inventory',
      address: AddressModel(
        id: 'addr-inv-1',
        userId: 'test-user-inventory',
        type: 'Home',
        flatHouseNumber: '101',
        areaStreet: 'MG Road',
        city: 'Bengaluru',
        pincode: '560001',
      ),
      items: [cartItem],
      itemTotal: 49.0,
      deliveryFee: 0.0,
      packagingFee: 5.0,
      tipAmount: 0.0,
      couponDiscount: 0.0,
      grandTotal: 54.0,
      paymentMethod: 'upi',
    );
    expect(order, isNotNull);

    // Stock is reserved by the database (place_order); with no database the
    // app must not invent stock changes of its own.
    final afterOrder = (await SupabaseService().getProducts()).firstWhere((p) => p.id == 'prod-7');
    expect(afterOrder.defaultVariant.stockQuantity, stockBefore);

    await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(order: order!)));
    await tester.pumpAndSettle();

    expect(find.text('Cancel'), findsWidgets);
    await tester.tap(find.text('Cancel').first);
    await tester.pumpAndSettle();
    expect(find.text('Cancel Order?'), findsOneWidget);
    await tester.tap(find.text('Yes, cancel order'));
    await tester.pumpAndSettle();

    expect(find.textContaining('You cancelled this order'), findsWidgets);
    expect(find.text('This order was cancelled by you'), findsOneWidget);

    final afterCancel = (await SupabaseService().getProducts()).firstWhere((p) => p.id == 'prod-7');
    expect(afterCancel.defaultVariant.stockQuantity, stockBefore);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  test('Geofencing Engine: Dark store 500090 hub and surrounding Telangana zones', () async {
    // 1. Dark store location is centered on Nizampet, Telangana 500090
    expect(DarkStoreConfig.hubPincode, '500090');
    expect(DarkStoreConfig.hubCity, 'Hyderabad');
    expect(DarkStoreConfig.hubState, 'Telangana');
    expect(DarkStoreConfig.maxDeliveryRadiusKm, 5.5);

    // 2. Primary hub pincode 500090 is deliverable with 11 mins ETA
    expect(DarkStoreConfig.isPincodeDeliverable('500090'), isTrue);
    expect(DarkStoreConfig.getEstimatedMinutesForPincode('500090'), 11);

    // 3. Surrounding Telangana pincodes are deliverable
    final surrounding = ['500072', '500085', '500049', '500055'];
    for (final pin in surrounding) {
      expect(DarkStoreConfig.isPincodeDeliverable(pin), isTrue, reason: 'Pincode $pin should be deliverable');
    }

    // 4. Distant or out-of-zone pincodes are strictly unserviceable
    final unserviceable = ['500034', '500001', '560001', '110001'];
    for (final pin in unserviceable) {
      expect(DarkStoreConfig.isPincodeDeliverable(pin), isFalse, reason: 'Pincode $pin should be outside delivery zone');
    }

    // 5. Haversine distance verification: 500090 coordinates within < 0.1km, 500034 Banjara Hills > 10km
    final distHub = DarkStoreConfig.calculateDistanceKm(
      DarkStoreConfig.hubLatitude,
      DarkStoreConfig.hubLongitude,
      17.5186,
      78.3845,
    );
    expect(distHub, lessThan(0.1));

    final distBanjara = DarkStoreConfig.calculateDistanceKm(
      DarkStoreConfig.hubLatitude,
      DarkStoreConfig.hubLongitude,
      17.4156,
      78.4350,
    );
    expect(distBanjara, greaterThan(10.0));
  });

  test('SupabaseService: checkServiceability for 500090 vs unserviceable pincodes', () async {
    final service = SupabaseService();

    // 1. Serviceable check for Nizampet 500090
    final res90 = await service.checkServiceability(pincode: '500090');
    expect(res90.isServiceable, isTrue);
    expect(res90.estimatedMinutes, 11);
    expect(res90.deliveryFee, 25.0);
    expect(res90.minOrderValue, 99.0);
    expect(res90.freeDeliveryAbove, 199.0);
    expect(res90.statusHeadline, contains(RegExp(r'11 mins', caseSensitive: false)));

    // 2. Unserviceable check for Banjara Hills 500034
    final res34 = await service.checkServiceability(pincode: '500034');
    expect(res34.isServiceable, isFalse);
    expect(res34.statusHeadline, 'Location Not Serviceable');
    expect(res34.statusMessage, contains('500034 is outside'));

    // 3. Admin Delivery Areas management
    final areas = await service.getDeliveryAreas(onlyActive: false);
    expect(areas.length, greaterThanOrEqualTo(5));
    expect(areas.any((a) => a.pincode == '500090'), isTrue);

    // Toggle area active status
    final area90 = areas.firstWhere((a) => a.pincode == '500090');
    await service.toggleDeliveryArea(area90.id, false);

    final res90Inactive = await service.checkServiceability(pincode: '500090');
    expect(res90Inactive.isServiceable, isFalse);

    // Restore area active status
    await service.toggleDeliveryArea(area90.id, true);
    final res90Restored = await service.checkServiceability(pincode: '500090');
    expect(res90Restored.isServiceable, isTrue);
  });

  testWidgets('Checkout enforces unserviceable location blocking and dynamic delivery fee', (WidgetTester tester) async {
    useSize(tester, const Size(390, 844));

    await tester.pumpWidget(const QuickBasketApp(useGoogleFonts: false));
    await tester.pump();

    // 1. Scroll down on home to reveal product rails and add to cart
    await tester.drag(find.byType(ListView).first, const Offset(0, -600));
    await tester.pumpAndSettle();

    expect(find.text('ADD'), findsWidgets);
    await tester.tap(find.text('ADD').first);
    await tester.pumpAndSettle();

    // 2. Open Cart tab
    await tester.tap(find.text(AppStrings.navCart));
    await tester.pumpAndSettle();

    // Cart shows serviceable ETA for default Nizampet 500090
    expect(find.textContaining('11 minutes'), findsWidgets);

    // Minimum order value (₹99) is enforced: button shows "Min order ₹99"
    expect(find.textContaining('Min order ₹99'), findsOneWidget);

    // Increase quantity so cart exceeds min order value (₹99)
    await tester.tap(find.byIcon(Icons.add_rounded).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.add_rounded).first);
    await tester.pumpAndSettle();

    // Now min order threshold is met and "Proceed to pay" is enabled
    expect(find.text('Proceed to pay'), findsOneWidget);
    await tester.tap(find.text('Proceed to pay'));
    await tester.pumpAndSettle();

    expect(find.text('Checkout'), findsOneWidget);

    // Place Order is enabled for serviceable address
    expect(find.textContaining('Place Order'), findsOneWidget);

    // 4. Select unserviceable address (500034 Banjara Hills)
    final unserviceableFinder = find.textContaining('500034');
    expect(unserviceableFinder, findsOneWidget);
    await tester.tap(unserviceableFinder);
    await tester.pumpAndSettle();

    // Verify unserviceable badge is displayed
    expect(find.text('OUT OF ZONE'), findsWidgets);

    // Verify checkout button is disabled with Unserviceable Location notice
    expect(find.text('Unserviceable Location · Change Address'), findsOneWidget);

    // 5. Switching back to 500090 re-enables checkout
    final serviceableFinder = find.textContaining('500090');
    expect(serviceableFinder, findsWidgets);
    await tester.tap(serviceableFinder.first);
    await tester.pumpAndSettle();

    expect(find.textContaining('Place Order'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Order Cancellation: Customer cancellation vs Store cancellation & Admin table visibility', (WidgetTester tester) async {
    useSize(tester, const Size(1280, 800));

    final customerCancelledOrder = OrderModel(
      id: 'test-cancel-customer',
      orderNumber: '#QB-771122',
      userId: 'test-user-1',
      items: [],
      itemTotal: 150.0,
      deliveryFee: 0.0,
      packagingFee: 5.0,
      grandTotal: 155.0,
      status: OrderStatus.cancelled,
      cancellationReason: 'Cancelled by customer',
      paymentMethod: 'upi',
      createdAt: DateTime.now(),
    );

    final storeCancelledOrder = OrderModel(
      id: 'test-cancel-store',
      orderNumber: '#QB-883344',
      userId: 'test-user-2',
      items: [],
      itemTotal: 220.0,
      deliveryFee: 0.0,
      packagingFee: 5.0,
      grandTotal: 225.0,
      status: OrderStatus.cancelled,
      cancellationReason: 'Cancelled by store',
      paymentMethod: 'upi',
      createdAt: DateTime.now(),
    );

    // 1. Customer cancellation screen check
    await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(order: customerCancelledOrder)));
    await tester.pumpAndSettle();

    expect(find.text('This order was cancelled by you'), findsOneWidget);
    expect(find.textContaining('You cancelled this order'), findsWidgets);
    expect(find.textContaining('This order was cancelled by the store'), findsNothing);

    // 2. Store cancellation screen check
    await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(order: storeCancelledOrder)));
    await tester.pumpAndSettle();

    expect(find.text('This order was cancelled by the store'), findsOneWidget);
    expect(find.textContaining('Order was cancelled by store'), findsWidgets);

    // 3. Admin Overview Page: cancelled orders are visible and restocked badge is rendered
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AdminOverviewPage(
            orders: [customerCancelledOrder, storeCancelledOrder],
            customerName: (o) => 'Sneha',
            onAdvance: (_) async {},
            onOpenSection: (_) {},
            onRestock: (_, __) async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Verify orders are present in overview table
    expect(find.text('#QB-771122'), findsOneWidget);
    expect(find.text('#QB-883344'), findsOneWidget);
    expect(find.text('Cancelled (Customer)'), findsOneWidget);
    expect(find.text('Cancelled (Store)'), findsOneWidget);
    expect(find.text('Restocked'), findsWidgets);

    // Tap 'Cancelled' filter segment
    expect(find.text('Cancelled'), findsOneWidget);
    await tester.tap(find.text('Cancelled'));
    await tester.pumpAndSettle();

    expect(find.text('#QB-771122'), findsOneWidget);
    expect(find.text('#QB-883344'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('COD Order Cancellation: Displays "No payment was collected for this order" without refund mentions', (WidgetTester tester) async {
    useSize(tester, const Size(400, 850));

    final codCancelledOrder = OrderModel(
      id: 'test-cod-cancel',
      orderNumber: '#QB-040581',
      userId: 'test-user-cod',
      items: [],
      itemTotal: 220.0,
      grandTotal: 220.0,
      paymentMethod: 'cod',
      paymentStatus: 'pending',
      status: OrderStatus.cancelled,
      cancelledBy: 'customer',
      cancellationReason: 'Cancelled by customer',
      refundStatus: 'none',
      createdAt: DateTime.now(),
    );

    await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(order: codCancelledOrder)));
    await tester.pumpAndSettle();

    // Verify "No payment was collected for this order." is displayed in both banner and status
    expect(find.textContaining('No payment was collected for this order.'), findsWidgets);

    // Verify NO refund is mentioned
    expect(find.textContaining('Full refund of'), findsNothing);
    expect(find.textContaining('A full refund'), findsNothing);
    expect(find.textContaining('refund has been'), findsNothing);
    expect(find.textContaining('refund will be'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Online Payment Cancellation: Displays exact status ("initiated", "processed", "pending")', (WidgetTester tester) async {
    useSize(tester, const Size(400, 850));

    // 1. Initiated
    final onlineInitiatedOrder = OrderModel(
      id: 'test-online-initiated',
      orderNumber: '#QB-112233',
      userId: 'test-user-online',
      items: [],
      itemTotal: 350.0,
      grandTotal: 350.0,
      paymentMethod: 'upi',
      paymentStatus: 'refunded',
      status: OrderStatus.cancelled,
      cancelledBy: 'customer',
      cancellationReason: 'Cancelled by customer',
      refundStatus: 'initiated',
      createdAt: DateTime.now(),
    );

    await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(order: onlineInitiatedOrder)));
    await tester.pumpAndSettle();

    expect(find.textContaining('Your refund has been initiated.'), findsWidgets);

    // 2. Processed
    final onlineProcessedOrder = onlineInitiatedOrder.copyWith(id: 'test-online-processed', refundStatus: 'processed');
    await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(key: const ValueKey('processed'), order: onlineProcessedOrder)));
    await tester.pumpAndSettle();

    expect(find.textContaining('Your refund has been successfully processed.'), findsWidgets);

    // 3. Pending
    final onlinePendingOrder = onlineInitiatedOrder.copyWith(id: 'test-online-pending', refundStatus: 'pending');
    await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(key: const ValueKey('pending'), order: onlinePendingOrder)));
    await tester.pumpAndSettle();

    expect(find.textContaining('Your refund is being processed.'), findsWidgets);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  test('OrderModel serialization maintains all cancellation and refund fields for Supabase', () {
    final order = OrderModel(
      id: 'db-order-uuid-1',
      orderNumber: '#QB-998877',
      userId: 'user-uuid-1',
      storeId: '11111111-1111-1111-1111-111111111111',
      items: [],
      itemTotal: 100.0,
      grandTotal: 105.0,
      paymentMethod: 'cod',
      paymentStatus: 'pending',
      status: OrderStatus.cancelled,
      cancelledBy: 'customer',
      cancellationReason: 'Accidental order',
      cancelledAt: DateTime(2026, 11, 19, 10, 0, 0),
      refundStatus: 'none',
    );

    final json = order.toJson();
    expect(json['cancelled_by'], 'customer');
    expect(json['cancellation_reason'], 'Accidental order');
    expect(json['cancelled_at'], isNotNull);
    expect(json['refund_status'], 'none');
    expect(json['order_status'], 'cancelled');

    final parsed = OrderModel.fromJson(json);
    expect(parsed.cancelledBy, 'customer');
    expect(parsed.cancellationReason, 'Accidental order');
    expect(parsed.refundStatus, 'none');
    expect(parsed.status, OrderStatus.cancelled);
    expect(parsed.isCod, isTrue);
    expect(parsed.refundStatusMessage, 'No payment was collected for this order.');

    // Status enum aliases check
    expect(OrderStatusExtension.fromString('pending'), OrderStatus.placed);
    expect(OrderStatusExtension.fromString('accepted'), OrderStatus.confirmed);
    expect(OrderStatusExtension.fromString('preparing'), OrderStatus.packing);
    expect(OrderStatusExtension.fromString('partner_assigned'), OrderStatus.partnerAssigned);
    expect(OrderStatusExtension.fromString('out_for_delivery'), OrderStatus.outForDelivery);
    expect(OrderStatusExtension.fromString('delivered'), OrderStatus.delivered);
    expect(OrderStatusExtension.fromString('cancelled'), OrderStatus.cancelled);
  });

  test('DeliveryPartnerModel defaults to offline and serializes cleanly', () {
    final newRider = DeliveryPartnerModel(
      id: 'rider-001',
      name: 'Ramesh Kumar',
      phone: '+919876543210',
      vehicleNumber: 'TS 09 AB 1234',
    );

    // Rule: New riders must default to offline
    expect(newRider.status, DeliveryPartnerStatus.offline);
    expect(newRider.isOnline, isFalse);
    expect(newRider.isAvailable, isFalse);

    final json = newRider.toJson();
    expect(json['status'], 'offline');
    expect(json['name'], 'Ramesh Kumar');

    final parsed = DeliveryPartnerModel.fromJson(json);
    expect(parsed.status, DeliveryPartnerStatus.offline);
    expect(parsed.vehicleNumber, 'TS 09 AB 1234');
  });

  test('OrderModel toRiderView strips plain-text delivery OTP for security', () {
    final customerOrder = OrderModel(
      id: 'order-sec-1',
      orderNumber: '#QB-101010',
      userId: 'customer-1',
      items: [],
      itemTotal: 150.0,
      grandTotal: 150.0,
      deliveryOtp: '4821',
      riderId: 'rider-001',
      riderName: 'Ramesh Kumar',
      status: OrderStatus.outForDelivery,
    );

    expect(customerOrder.deliveryOtp, '4821');

    final riderOrderView = customerOrder.toRiderView();
    // Security check: Rider view MUST NOT contain plain text delivery OTP
    expect(riderOrderView.deliveryOtp, isEmpty);
    expect(riderOrderView.riderId, 'rider-001');
    expect(riderOrderView.riderName, 'Ramesh Kumar');
  });

  test('OrderModel serializes and deserializes all rider fields for Supabase', () {
    final assignedTime = DateTime(2026, 11, 20, 10, 0, 0);
    final pickedTime = DateTime(2026, 11, 20, 10, 15, 0);
    final deliveredTime = DateTime(2026, 11, 20, 10, 30, 0);
    final expiryTime = DateTime(2026, 11, 20, 12, 0, 0);

    final order = OrderModel(
      id: 'order-rider-fields',
      orderNumber: '#QB-223344',
      userId: 'cust-2',
      items: [],
      itemTotal: 250.0,
      grandTotal: 250.0,
      status: OrderStatus.partnerAssigned,
      riderId: 'rider-001',
      riderName: 'Ramesh Kumar',
      riderPhone: '+919876543210',
      riderVehicleNumber: 'TS 09 AB 1234',
      deliveryStage: 'assigned',
      assignedAt: assignedTime,
      pickedUpAt: pickedTime,
      deliveredAt: deliveredTime,
      otpAttempts: 1,
      otpExpiresAt: expiryTime,
    );

    final json = order.toJson();
    expect(json['rider_id'], 'rider-001');
    expect(json['rider_name'], 'Ramesh Kumar');
    expect(json['rider_phone'], '+919876543210');
    expect(json['rider_vehicle'], 'TS 09 AB 1234');
    expect(json['delivery_stage'], 'assigned');
    expect(json['order_status'], 'partner_assigned');
    expect(json['otp_attempts'], 1);

    final parsed = OrderModel.fromJson(json);
    expect(parsed.riderId, 'rider-001');
    expect(parsed.riderName, 'Ramesh Kumar');
    expect(parsed.riderPhone, '+919876543210');
    expect(parsed.riderVehicleNumber, 'TS 09 AB 1234');
    expect(parsed.deliveryStage, 'assigned');
    expect(parsed.status, OrderStatus.partnerAssigned);
    expect(parsed.otpAttempts, 1);
  });

  test('DeliveryConfig centralizes constants and thresholds', () {
    expect(DeliveryConfig.maxOtpAttempts, 3);
    expect(DeliveryConfig.defaultPerDeliveryEarning, 40.0);
    expect(DeliveryConfig.defaultStorePincode, '500090');
    expect(DeliveryConfig.defaultStoreName, 'Nizampet Dark Store');
  });

  test('SupabaseService verifyDoorstepOtp enforces attempt limit, lockout, and atomic delivery completion', () async {
    final service = SupabaseService();

    // Setup an order with known OTP
    final testOrder = OrderModel(
      id: 'otp-test-order-1',
      orderNumber: '#QB-778899',
      userId: 'cust-otp-test',
      items: [],
      itemTotal: 300.0,
      grandTotal: 300.0,
      status: OrderStatus.outForDelivery,
      deliveryStage: 'out_for_delivery',
      deliveryOtp: '6543',
      riderId: 'rider-test-01',
      otpAttempts: 0,
      otpExpiresAt: DateTime.now().add(const Duration(hours: 2)),
    );

    // Seed test order into service local cache
    service.seedOrder(testOrder);
    await service.assignRiderToOrder(
      orderId: testOrder.id,
      riderId: 'rider-test-01',
    );

    // 1. Wrong OTP Attempt 1
    var result = await service.verifyDoorstepOtp(
      orderId: testOrder.id,
      enteredOtp: '0000',
      riderId: 'rider-test-01',
    );
    expect(result['success'], isFalse);
    expect(result['remaining_attempts'], 2);
    expect(result['locked'], isFalse);

    // 2. Wrong OTP Attempt 2
    result = await service.verifyDoorstepOtp(
      orderId: testOrder.id,
      enteredOtp: '1111',
      riderId: 'rider-test-01',
    );
    expect(result['success'], isFalse);
    expect(result['remaining_attempts'], 1);
    expect(result['locked'], isFalse);

    // 3. Wrong OTP Attempt 3 -> Lockout
    result = await service.verifyDoorstepOtp(
      orderId: testOrder.id,
      enteredOtp: '2222',
      riderId: 'rider-test-01',
    );
    expect(result['success'], isFalse);
    expect(result['remaining_attempts'], 0);
    expect(result['locked'], isTrue);

    // 4. Any further attempt is rejected even if correct OTP because of lockout
    result = await service.verifyDoorstepOtp(
      orderId: testOrder.id,
      enteredOtp: '6543',
      riderId: 'rider-test-01',
    );
    expect(result['success'], isFalse);
    expect(result['locked'], isTrue);

    // 5. Fresh order with correct OTP succeeds and transitions to delivered
    final freshOrder = testOrder.copyWith(id: 'otp-success-order', otpAttempts: 0);
    service.seedOrder(freshOrder);
    result = await service.verifyDoorstepOtp(
      orderId: freshOrder.id,
      enteredOtp: '6543',
      riderId: 'rider-test-01',
    );
    expect(result['success'], isTrue);
    final deliveredOrder = service.getOrderById(freshOrder.id);
    expect(deliveredOrder?.status, OrderStatus.delivered);
    expect(deliveredOrder?.deliveredAt, isNotNull);
  });

  testWidgets('Admin Panel: AddDeliveryPartnerDialog registers rider with strict default offline status', (WidgetTester tester) async {
    useSize(tester, const Size(1200, 900));

    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Center(child: AddDeliveryPartnerDialog()))));
    await tester.pumpAndSettle();

    expect(find.text('Add Delivery Partner'), findsOneWidget);
    expect(find.textContaining('New riders default to Offline status'), findsOneWidget);

    // Fill rider details
    final textFields = find.byType(TextFormField);
    await tester.enterText(textFields.at(0), 'Anand Verma');
    await tester.enterText(textFields.at(1), '9876501234');
    await tester.enterText(textFields.at(2), 'TS 08 EF 4321');

    await tester.tap(find.text('Register Partner'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // Verify rider in service has status offline
    final riders = await SupabaseService().getDeliveryPartners();
    final created = riders.firstWhere((r) => r.phone.contains('9876501234'));
    expect(created.name, 'Anand Verma');
    expect(created.status, DeliveryPartnerStatus.offline);
    expect(created.isOffline, isTrue);
  });

  testWidgets('Admin Panel: AdminDeliveryPartnersPage displays fleet and toggles online/offline status', (WidgetTester tester) async {
    useSize(tester, const Size(1200, 900));

    // Register a test rider
    final testRider = await SupabaseService().addDeliveryPartner(
      name: 'Kiran Rao',
      phone: '9848012345',
      vehicleNumber: 'TS 09 XY 9999',
    );
    expect(testRider.isOffline, isTrue);

    await tester.pumpWidget(const MaterialApp(home: AdminDeliveryPartnersPage(orders: [])));
    await tester.pumpAndSettle();

    expect(find.text('Delivery Partners'), findsOneWidget);
    expect(find.text('Kiran Rao'), findsOneWidget);
    expect(find.text('TS 09 XY 9999 (BIKE)'), findsOneWidget);

    // Toggle rider from Offline to Online using rider-specific key
    final switchFinder = find.byKey(ValueKey('switch_${testRider.id}'));
    await tester.ensureVisible(switchFinder);
    await tester.tap(switchFinder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final updatedRider = (await SupabaseService().getDeliveryPartners()).firstWhere((r) => r.id == testRider.id);
    expect(updatedRider.status, DeliveryPartnerStatus.online);
    expect(updatedRider.isOnline, isTrue);
    expect(updatedRider.isAvailableForAssignment, isTrue);
  });

  testWidgets('Admin Panel: AssignRiderDialog enforces that only online available riders can be assigned', (WidgetTester tester) async {
    useSize(tester, const Size(1200, 900));

    // 1. Create an order to assign
    final unassignedOrder = OrderModel(
      id: 'order-to-assign-1',
      orderNumber: '#QB-554433',
      userId: 'cust-assign',
      items: [],
      itemTotal: 400.0,
      grandTotal: 400.0,
      status: OrderStatus.packing,
    );
    SupabaseService().seedOrder(unassignedOrder);

    // 2. Ensure an offline rider exists
    final offlineRider = await SupabaseService().addDeliveryPartner(
      name: 'Offline Partner',
      phone: '9900112233',
      vehicleNumber: 'TS 10 ZZ 1111',
    );
    expect(offlineRider.isOffline, isTrue);

    // 3. Ensure an online rider exists
    final onlineRider = await SupabaseService().addDeliveryPartner(
      name: 'Online Partner',
      phone: '9900112244',
      vehicleNumber: 'TS 10 ZZ 2222',
    );
    await SupabaseService().updateDeliveryPartnerStatus(onlineRider.id, DeliveryPartnerStatus.online);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(child: AssignRiderDialog(order: unassignedOrder)),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Assign Delivery Partner'), findsOneWidget);
    expect(find.text('#QB-554433'), findsOneWidget);

    // The online partner should show 'Available'
    expect(find.text('Available'), findsWidgets);

    // Tap on the online rider using exact rider select key
    final riderKeyFinder = find.byKey(ValueKey('rider_select_${onlineRider.id}'));
    await tester.ensureVisible(riderKeyFinder);
    await tester.tap(riderKeyFinder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // Confirm assignment
    final confirmFinder = find.text('Confirm Assignment');
    await tester.ensureVisible(confirmFinder);
    await tester.tap(confirmFinder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // Verify order was transitioned and rider was assigned
    final orderAfter = SupabaseService().getOrderById('order-to-assign-1');
    expect(orderAfter?.riderId, onlineRider.id);
    expect(orderAfter?.riderName, 'Online Partner');
    expect(orderAfter?.status, OrderStatus.partnerAssigned);
    expect(orderAfter?.deliveryStage, 'assigned');

    // Verify rider is now busy with this active order
    final riderAfter = (await SupabaseService().getDeliveryPartners()).firstWhere((r) => r.id == onlineRider.id);
    expect(riderAfter.status, DeliveryPartnerStatus.busy);
    expect(riderAfter.activeOrderId, 'order-to-assign-1');
    expect(riderAfter.isAvailableForAssignment, isFalse);
  });

  testWidgets('Rider App: Dashboard displays duty toggle, earnings summary, and updates online/offline status', (WidgetTester tester) async {
    useSize(tester, const Size(400, 850));

    final rider = await SupabaseService().addDeliveryPartner(
      name: 'Vikram Rao',
      phone: '+91 98765 11223',
      vehicleNumber: 'TS 07 CD 5678',
    );
    await RiderSession().debugSignIn(rider);

    await tester.pumpWidget(const MaterialApp(home: RiderShell(autoOpenRequests: false)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Vikram Rao'), findsOneWidget);
    expect(find.text("You're offline"), findsOneWidget);
    expect(find.byKey(const ValueKey('today_earnings')), findsOneWidget);

    // Toggle to Online
    await tester.tap(find.byKey(const ValueKey('rider_duty_switch')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text("You're online"), findsOneWidget);
    // Admin sees the same status (shared service state)
    final adminView = (await SupabaseService().getDeliveryPartners()).firstWhere((r) => r.id == rider.id);
    expect(adminView.status, DeliveryPartnerStatus.online);

    await tester.pumpWidget(const SizedBox()); // stop live sync timers
  });

  testWidgets('Rider App: Delivery pipeline advances through stages (Accept -> Reached Store -> Picked Up -> Out for Delivery)', (WidgetTester tester) async {
    useSize(tester, const Size(400, 850));

    final rider = await SupabaseService().addDeliveryPartner(
      name: 'Suresh Reddy',
      phone: '+91 98765 33445',
      vehicleNumber: 'TS 09 XY 8888',
    );
    await SupabaseService().updateDeliveryPartnerStatus(rider.id, DeliveryPartnerStatus.online);

    final assignedOrder = OrderModel(
      id: 'order-rider-stage-1',
      orderNumber: '#QB-889900',
      userId: 'cust-stage-1',
      items: [],
      itemTotal: 300.0,
      grandTotal: 300.0,
      status: OrderStatus.partnerAssigned,
      riderId: rider.id,
      riderName: rider.name,
      riderPhone: rider.phone,
      riderVehicleNumber: rider.vehicleNumber,
      deliveryStage: 'assigned',
      deliveryOtp: '7766',
    );
    SupabaseService().seedOrder(assignedOrder);
    await RiderSession().debugSignIn(rider);

    await tester.pumpWidget(const MaterialApp(home: NewDeliveryRequestScreen(orderId: 'order-rider-stage-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 1. Stage: assigned -> Rider sees "Accept order"
    expect(find.text('Accept order'), findsOneWidget);
    // Security check: plain-text OTP must NOT be displayed on rider screen
    expect(find.text('7766'), findsNothing);
    expect(RiderSession().orderById('order-rider-stage-1')?.deliveryOtp, isEmpty);

    await tester.tap(find.text('Accept order'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition

    // 2. Stage: accepted -> Go to store, slide when reached
    expect(find.text('Go to store'), findsOneWidget);
    expect(SupabaseService().getOrderById('order-rider-stage-1')?.deliveryStage, 'accepted');
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('slide_reached_store')), matching: find.byIcon(Icons.double_arrow_rounded)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition

    // 3. Stage: reached_store -> verify items & pick up
    expect(SupabaseService().getOrderById('order-rider-stage-1')?.deliveryStage, 'reached_store');
    await tester.tap(find.text('Verify items'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition
    await tester.tap(find.text('Check all'));
    await tester.pump();
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('slide_confirm_pickup')), matching: find.byIcon(Icons.double_arrow_rounded)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition

    // 4. Stage: picked_up -> out_for_delivery, customer delivery screen
    expect(find.text('Deliver to customer'), findsOneWidget);
    final updatedOrder = SupabaseService().getOrderById('order-rider-stage-1');
    expect(updatedOrder?.status, OrderStatus.outForDelivery);
    expect(updatedOrder?.deliveryStage, 'out_for_delivery');
    expect(updatedOrder?.pickedUpAt, isNotNull);
    expect(find.text('7766'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Rider App: Doorstep OTP modal securely validates OTP and completes delivery without leaking plain text', (WidgetTester tester) async {
    useSize(tester, const Size(400, 850));

    final rider = await SupabaseService().addDeliveryPartner(
      name: 'Ramesh Kumar',
      phone: '+91 98765 00001',
      vehicleNumber: 'TS 09 AB 1234',
    );

    final outOrder = OrderModel(
      id: 'order-otp-modal-1',
      orderNumber: '#QB-445566',
      userId: 'cust-otp-1',
      items: [],
      itemTotal: 250.0,
      grandTotal: 250.0,
      status: OrderStatus.outForDelivery,
      paymentMethod: 'cod',
      riderId: rider.id,
      riderName: rider.name,
      deliveryStage: 'out_for_delivery',
      deliveryOtp: '8822',
      otpAttempts: 0,
    );
    SupabaseService().seedOrder(outOrder);
    await RiderSession().debugSignIn(rider);

    await tester.pumpWidget(const MaterialApp(home: DeliveryOtpScreen(orderId: 'order-otp-modal-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Verify delivery'), findsOneWidget);
    expect(find.text('#QB-445566'), findsOneWidget);

    // Security check: Plain-text OTP 8822 must NEVER be displayed
    expect(find.text('8822'), findsNothing);

    Future<void> enter(String otp) async {
      for (final d in otp.split('')) {
        await tester.tap(find.byKey(ValueKey('key_$d')));
        await tester.pump();
      }
    }

    // COD order: cash confirmation is required before verifying
    await tester.tap(find.byKey(const ValueKey('cod_collected_check')));
    await tester.pump();

    // 1. Enter wrong OTP
    await enter('1234');
    await tester.tap(find.text('Verify & complete delivery'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.textContaining('Incorrect OTP. 2 attempt(s) remaining.'), findsOneWidget);

    // 2. Enter correct OTP
    await enter('8822');
    await tester.tap(find.text('Verify & complete delivery'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition

    expect(find.text('Delivered!'), findsOneWidget);
    final deliveredOrder = SupabaseService().getOrderById('order-otp-modal-1');
    expect(deliveredOrder?.status, OrderStatus.delivered);
    expect(deliveredOrder?.deliveredAt, isNotNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Rider App: Decline delivery request returns order to pool and frees rider', (WidgetTester tester) async {
    useSize(tester, const Size(400, 850));

    final rider = await SupabaseService().addDeliveryPartner(
      name: 'Declining Rider',
      phone: '+91 98765 99999',
      vehicleNumber: 'TS 08 MN 0000',
    );
    await SupabaseService().updateDeliveryPartnerStatus(rider.id, DeliveryPartnerStatus.online);

    SupabaseService().seedOrder(OrderModel(
      id: 'order-decline-test',
      orderNumber: '#QB-112244',
      userId: 'cust-decline',
      items: [],
      itemTotal: 350.0,
      grandTotal: 350.0,
      status: OrderStatus.packing,
    ));
    // Admin assigns -> rider becomes busy with this active order
    await SupabaseService().assignRiderToOrder(orderId: 'order-decline-test', riderId: rider.id);
    await RiderSession().debugSignIn(rider);

    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('home'))));
    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    nav.push(MaterialPageRoute(builder: (_) => const NewDeliveryRequestScreen(orderId: 'order-decline-test')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition

    expect(find.text('Reject'), findsOneWidget);
    await tester.tap(find.text('Reject'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition

    // Reason sheet
    expect(find.text('Why are you rejecting?'), findsOneWidget);
    await tester.tap(find.text('Too far from my location'));
    await tester.pump();
    await tester.tap(find.text('Reject request'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition

    // Order should revert to packing and rider should be unassigned
    final revertedOrder = SupabaseService().getOrderById('order-decline-test');
    expect(revertedOrder?.status, OrderStatus.packing);
    expect(revertedOrder?.riderId, isNull);

    // Rider is truly freed (activeOrderId cleared) and assignable again
    final freed = (await SupabaseService().getDeliveryPartners()).firstWhere((r) => r.id == rider.id);
    expect(freed.status, DeliveryPartnerStatus.online);
    expect(freed.activeOrderId, isNull);
    expect(freed.isAvailableForAssignment, isTrue);
    expect(await SupabaseService().getRiderRejectionCount(rider.id), 1);

    await tester.pumpWidget(const SizedBox());
  });

  // ===========================================================================
  // PHASE 4: CUSTOMER SYNC & END-TO-END CROSS-ROLE INTEGRATION TESTS
  // ===========================================================================

  testWidgets('Phase 4: Customer OrderTrackingScreen displays assigning state when unassigned and updates dynamically when rider is assigned', (WidgetTester tester) async {
    useSize(tester, const Size(400, 850));

    final order = OrderModel(
      id: 'order-cust-sync-1',
      orderNumber: '#QB-998811',
      userId: 'cust-sync-1',
      items: [],
      itemTotal: 400.0,
      grandTotal: 400.0,
      status: OrderStatus.packing,
      deliveryOtp: '5123',
    );
    SupabaseService().seedOrder(order);

    await tester.pumpWidget(MaterialApp(home: OrderTrackingScreen(order: order)));
    await tester.pump();

    // 1. Initial State: Unassigned
    expect(find.text('Assigning Delivery Partner...'), findsOneWidget);
    expect(find.text('Dark store is dispatching the nearest partner'), findsOneWidget);
    expect(find.text('Delivery OTP'), findsOneWidget);
    expect(find.text('5123'), findsNothing); // Individual digits rendered

    // 2. Register and assign an online delivery partner
    final rider = await SupabaseService().addDeliveryPartner(
      name: 'Kiran Varma',
      phone: '+91 98765 11223',
      vehicleNumber: 'TS 07 KL 9988',
    );
    await SupabaseService().updateDeliveryPartnerStatus(rider.id, DeliveryPartnerStatus.online);
    await SupabaseService().assignRiderToOrder(orderId: order.id, riderId: rider.id);

    // 3. Tracking screen reacts via ordersNotifier
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('Kiran Varma'), findsOneWidget);
    expect(find.textContaining('TS 07 KL 9988'), findsOneWidget);
    expect(find.text('Partner Kiran Varma assigned'), findsOneWidget);

    // 4. Phase 5: "Call" never reveals the rider's number; it offers chat or the store.
    await tester.tap(find.byTooltip('Contact delivery partner'));
    await tester.pumpAndSettle();

    expect(find.text('Contact delivery partner'), findsOneWidget);
    expect(find.text('Chat with delivery partner'), findsOneWidget);
    expect(find.text('Call QuickBasket support'), findsOneWidget);
    expect(find.textContaining('98765'), findsNothing);
    expect(find.textContaining('11223'), findsNothing);

    // Clean up timers
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Phase 4: End-to-End Multi-Role Delivery Workflow (Admin Assign -> Rider Pipeline -> Customer Tracking -> Doorstep OTP Completion)', (WidgetTester tester) async {
    useSize(tester, const Size(400, 850));

    // 1. Setup Delivery Partner in Online status
    final rider = await SupabaseService().addDeliveryPartner(
      name: 'Vikram Singh',
      phone: '+91 98765 44332',
      vehicleNumber: 'TS 08 CD 4321',
    );
    await SupabaseService().updateDeliveryPartnerStatus(rider.id, DeliveryPartnerStatus.online);

    // 2. Customer places order #QB-778899
    final order = OrderModel(
      id: 'order-e2e-workflow-1',
      orderNumber: '#QB-778899',
      userId: 'cust-e2e-1',
      items: [],
      itemTotal: 500.0,
      grandTotal: 500.0,
      status: OrderStatus.packing,
      deliveryOtp: '6543',
    );
    SupabaseService().seedOrder(order);

    // 3. Admin dispatches order to Vikram Singh
    final assignSuccess = await SupabaseService().assignRiderToOrder(
      orderId: order.id,
      riderId: rider.id,
    );
    expect(assignSuccess, isTrue);

    // Verify order and rider status after dispatch
    var currentOrder = SupabaseService().getOrderById(order.id);
    expect(currentOrder?.status, OrderStatus.partnerAssigned);
    expect(currentOrder?.riderName, 'Vikram Singh');
    expect(currentOrder?.deliveryStage, 'assigned');

    var currentRiders = await SupabaseService().getDeliveryPartners();
    var currentRider = currentRiders.firstWhere((r) => r.id == rider.id);
    expect(currentRider.isBusy, isTrue);

    // 4. Rider logs in; the new request pops up automatically on the shell
    await RiderSession().debugSignIn(currentRider);
    await tester.pumpWidget(const MaterialApp(home: RiderShell()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('New delivery request'), findsOneWidget);

    // Accept
    await tester.tap(find.text('Accept order'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition

    // Reached Dark Store
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('slide_reached_store')), matching: find.byIcon(Icons.double_arrow_rounded)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition

    // Verify items & pick up (-> out for delivery)
    await tester.tap(find.text('Verify items'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition
    await tester.tap(find.text('Check all'));
    await tester.pump();
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('slide_confirm_pickup')), matching: find.byIcon(Icons.double_arrow_rounded)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500)); // async action + route transition
    expect(find.text('Deliver to customer'), findsOneWidget);

    // 5. Verify customer tracking reflects Out for Delivery with rider details
    currentOrder = SupabaseService().getOrderById(order.id);
    expect(currentOrder?.status, OrderStatus.outForDelivery);
    expect(currentOrder?.deliveryStage, 'out_for_delivery');

    // 6. Rider verifies Doorstep OTP provided by customer
    // Invalid OTP attempt
    final invalidAttempt = await SupabaseService().verifyDoorstepOtp(
      orderId: order.id,
      enteredOtp: '0000',
      riderId: rider.id,
    );
    expect(invalidAttempt['success'], isFalse);
    expect(invalidAttempt['remaining_attempts'], 2);

    // Valid OTP completion
    final validAttempt = await SupabaseService().verifyDoorstepOtp(
      orderId: order.id,
      enteredOtp: '6543',
      riderId: rider.id,
    );
    expect(validAttempt['success'], isTrue);

    // 7. Atomic state verification across all roles
    final deliveredOrder = SupabaseService().getOrderById(order.id);
    expect(deliveredOrder?.status, OrderStatus.delivered);
    expect(deliveredOrder?.deliveryStage, 'delivered');
    expect(deliveredOrder?.deliveredAt, isNotNull);

    // Rider status automatically reset to online & freed for dispatch
    final updatedRiders = await SupabaseService().getDeliveryPartners();
    final updatedRider = updatedRiders.firstWhere((r) => r.id == rider.id);
    expect(updatedRider.isOnline, isTrue);
    expect(updatedRider.isBusy, isFalse);
    expect(updatedRider.totalDeliveries, 1);
    expect(updatedRider.activeOrderId, isNull); // previously never cleared (copyWith ?? bug)

    // Clean up widget tree
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
