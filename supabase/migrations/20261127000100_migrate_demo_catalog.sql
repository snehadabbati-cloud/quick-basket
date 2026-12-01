-- ============================================================================
-- QUICK BASKET: Move the app's demo catalog into Supabase
--
-- Until now products lived only in the app (MockDataService) and stock lived in
-- each browser's local storage. This copies all 23 products and 36 variants into
-- products / product_variants with stable ids, keeping every field the app
-- shows (brand, description, images, featured, best seller, rating, reviews,
-- MRP, price, units). Old ids are kept as the SKU (VAR-9-2, ...).
--
-- Categories are linked by slug to the categories already in Supabase.
-- Stock: the demo stock levels become the opening balance, recorded in
-- inventory_movements as 'opening_balance'.
-- Shared pools (loose produce): Fresh Red Onions, Shimla Fresh Red Apples.
--
-- Safe to re-run: rows that already exist are left untouched.
-- Generated from lib/services/mock_data_service.dart.
-- ============================================================================

SELECT set_config('qb.inventory_write', 'on', false);

-- Brands
INSERT INTO public.brands (name, slug) VALUES
    ('Amul Taaza', 'amul-taaza'),
    ('Eggoz', 'eggoz'),
    ('Farm Pick', 'farm-pick'),
    ('Green Farms', 'green-farms'),
    ('Aashirvaad', 'aashirvaad'),
    ('Lay''s', 'lays'),
    ('Raw Pressery', 'raw-pressery'),
    ('Maggi', 'maggi'),
    ('Farm Fresh', 'farm-fresh'),
    ('Amul', 'amul'),
    ('Modern', 'modern'),
    ('Fortune', 'fortune'),
    ('Haldiram''s', 'haldirams'),
    ('Coca-Cola', 'coca-cola'),
    ('Kissan', 'kissan'),
    ('Tata Tea', 'tata-tea'),
    ('Cadbury', 'cadbury'),
    ('Britannia', 'britannia'),
    ('Dettol', 'dettol'),
    ('Pampers', 'pampers'),
    ('Vim', 'vim'),
    ('Harpic', 'harpic'),
    ('Pedigree', 'pedigree')
ON CONFLICT (slug) DO NOTHING;

-- Products
INSERT INTO public.products (
    id, name, slug, description, category_id, brand_id, image_url, additional_images,
    is_featured, is_best_seller, is_active, rating, review_count,
    inventory_mode, stock_base_unit, shared_stock, shared_reorder_level
) VALUES
    (md5('qb-demo-product:prod-1')::uuid, 'Fresh Cow Milk', 'fresh-cow-milk', 'Homogenised toned milk with 3.0% fat and 8.5% SNF.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'dairy-bread-eggs'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380002'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'amul-taaza'),
     'https://images.unsplash.com/photo-1550583724-b2692b85b150?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], true, true, TRUE,
     4.8, 412, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-2')::uuid, 'Farm Fresh Brown Eggs', 'farm-fresh-brown-eggs', 'Farm-fresh, antibiotic-free brown eggs packed with nutrition.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'dairy-bread-eggs'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380002'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'eggoz'),
     'https://images.unsplash.com/photo-1506976785307-8732e854ad03?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], true, true, TRUE,
     4.7, 289, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-3')::uuid, 'Shimla Fresh Red Apples', 'shimla-fresh-red-apples', 'Sweet, crisp and juicy Shimla Royal Delicious Apples.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'fruits-vegetables'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380001'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'farm-pick'),
     'https://images.unsplash.com/photo-1560806887-1e4cd0b6cbd6?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], true, false, TRUE,
     4.6, 154, 'shared', 'g', 37500, 10000),
    (md5('qb-demo-product:prod-4')::uuid, 'Fresh Hydroponic Spinach', 'fresh-hydroponic-spinach', 'Pesticide-free, tender and washed baby spinach leaves.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'fruits-vegetables'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380001'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'green-farms'),
     'https://images.unsplash.com/photo-1576045057995-568f588f82fb?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, true, TRUE,
     4.5, 88, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-5')::uuid, 'Chakki Fresh Sharbati Atta', 'chakki-fresh-sharbati-atta', '100% pure whole wheat grain flour with 0% maida.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'atta-rice-pulses'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380003'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'aashirvaad'),
     'https://images.unsplash.com/photo-1509440159596-0249088772ff?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], true, true, TRUE,
     4.9, 520, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-6')::uuid, 'Classic Salted Potato Chips', 'classic-salted-potato-chips', 'Crispy fried thinly-sliced potatoes sprinkled with rock salt.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'snacks-munchies'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380004'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'lays'),
     'https://images.unsplash.com/photo-1566478989037-eec170784d0b?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, true, TRUE,
     4.6, 310, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-7')::uuid, 'Cold Pressed Tender Coconut Water', 'cold-pressed-tender-coconut-water', '100% natural, no added sugar, replenishing electrolytes.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'cold-drinks-juices'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380005'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'raw-pressery'),
     'https://images.unsplash.com/photo-1525385141776-db55bf934b12?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], true, false, TRUE,
     4.7, 198, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-8')::uuid, '2-Minute Masala Noodles', '2-minute-masala-noodles', 'Iconic instant noodles with authentic aromatic Indian spices.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'instant-packaged-food'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380007'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'maggi'),
     'https://images.unsplash.com/photo-1612927601601-6638404737ce?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], true, true, TRUE,
     4.8, 640, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-9')::uuid, 'Fresh Red Onions', 'fresh-red-onions', 'Crisp and pungent quality onions sourced directly from farmers.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'fruits-vegetables'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380001'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'farm-fresh'),
     'https://images.unsplash.com/photo-1508747703725-719777637510?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, true, TRUE,
     4.7, 420, 'shared', 'g', 140000, 15000),
    (md5('qb-demo-product:prod-10')::uuid, 'Pasteurised Table Butter', 'pasteurised-table-butter', 'Utterly butterly delicious creamy salted butter.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'dairy-bread-eggs'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380002'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'amul'),
     'https://images.unsplash.com/photo-1589985270826-4b7bb135bc9d?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], true, true, TRUE,
     4.9, 890, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-11')::uuid, '100% Whole Wheat Brown Bread', '100-whole-wheat-brown-bread', 'Soft, wholesome bread prepared with 100% whole wheat grains.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'dairy-bread-eggs'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380002'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'modern'),
     'https://images.unsplash.com/photo-1509440159596-0249088772ff?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, true, TRUE,
     4.6, 310, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-12')::uuid, 'Everyday Basmati Rice', 'everyday-basmati-rice', 'Aromatic, slender long-grain basmati rice for daily meals.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'atta-rice-pulses'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380003'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'fortune'),
     'https://images.unsplash.com/photo-1586201375761-83865001e31c?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], true, false, TRUE,
     4.7, 215, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-13')::uuid, 'Aloo Bhujia Namkeen', 'aloo-bhujia-namkeen', 'Crispy spicy mint-flavoured potato and gram flour strings.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'snacks-munchies'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380004'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'haldirams'),
     'https://images.unsplash.com/photo-1621996346565-e3d5d6281691?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], true, true, TRUE,
     4.8, 540, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-14')::uuid, 'Coca-Cola Can', 'coca-cola-can', 'Crisp, delicious sparkling cola drink best served chilled.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'cold-drinks-juices'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380005'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'coca-cola'),
     'https://images.unsplash.com/photo-1622483767028-3f66f32aef97?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, true, TRUE,
     4.8, 420, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-15')::uuid, 'Fresh Tomato Ketchup', 'fresh-tomato-ketchup', '100% real ripe tomatoes blended into sweet and tangy ketchup.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'breakfast-sauces'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380006'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'kissan'),
     'https://images.unsplash.com/photo-1589135233689-d56d11f813a3?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, false, TRUE,
     4.6, 180, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-16')::uuid, 'Tea Gold Rich Taste', 'tea-gold-rich-taste', 'Exquisite blend of Assam CTC teas with gently rolled long leaves.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'tea-coffee-health-drinks'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380008'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'tata-tea'),
     'https://images.unsplash.com/photo-1576092768241-dec231879fc3?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], true, true, TRUE,
     4.9, 610, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-17')::uuid, 'Dairy Milk Silk Chocolate', 'dairy-milk-silk-chocolate', 'Irresistibly smooth and creamy pure milk chocolate bar.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'sweet-tooth'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380009'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'cadbury'),
     'https://images.unsplash.com/photo-1549007994-cb92caebd54b?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], true, true, TRUE,
     4.9, 920, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-18')::uuid, 'Good Day Butter Cookies', 'good-day-butter-cookies', 'Rich, crumbly and aromatic butter cookies baked to golden perfection.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'bakery-biscuits'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380010'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'britannia'),
     'https://images.unsplash.com/photo-1499636136210-6f4ee915583e?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, true, TRUE,
     4.7, 380, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-19')::uuid, 'Original Germ Protection Soap', 'original-germ-protection-soap', 'Protects against 100 illness-causing germs with pine fragrance.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'personal-care'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380011'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'dettol'),
     'https://images.unsplash.com/photo-1607613009820-a29f7bb81c04?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, true, TRUE,
     4.8, 460, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-20')::uuid, 'Diaper Pants Large (9-14 kg)', 'diaper-pants-large-9-14-kg', 'Up to 12 hours absorption with anti-rash lotion and aloe vera.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'baby-care'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380012'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'pampers'),
     'https://images.unsplash.com/photo-1519689680058-324335c77eba?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, false, TRUE,
     4.7, 230, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-21')::uuid, 'Lemon Dishwash Gel', 'lemon-dishwash-gel', 'Concentrated gel with 100 lemon power removes grease effortlessly.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'household-essentials'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380013'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'vim'),
     'https://images.unsplash.com/photo-1585421514738-01798e348b17?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, true, TRUE,
     4.8, 390, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-22')::uuid, 'Power Plus Toilet Cleaner', 'power-plus-toilet-cleaner', '10x better stain removal and kills 99.9% germs.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'cleaning-supplies'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380014'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'harpic'),
     'https://images.unsplash.com/photo-1563453392212-326f5e854473?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, true, TRUE,
     4.8, 520, 'variant', NULL, 0, 0),
    (md5('qb-demo-product:prod-23')::uuid, 'Adult Dry Dog Food Chicken & Veg', 'adult-dry-dog-food-chicken-and-veg', 'Complete and balanced nutrition for adult dogs with strong muscles.',
     COALESCE((SELECT id FROM public.categories WHERE slug = 'pet-care'), 'b0eebc99-9c0b-4ef8-bb6d-6bb9bd380015'::uuid),
     (SELECT id FROM public.brands WHERE slug = 'pedigree'),
     'https://images.unsplash.com/photo-1568640347023-a616a30bc3bd?w=400&auto=format&fit=crop&q=80', ARRAY[]::text[], false, false, TRUE,
     4.7, 160, 'variant', NULL, 0, 0)
ON CONFLICT (id) DO NOTHING;

-- Variants (stock in packs; 0 for shared-pool products, whose stock is on the product)
INSERT INTO public.product_variants (
    id, product_id, unit, sku, mrp, selling_price, stock_quantity, pack_size, base_unit, reorder_level, is_active
) VALUES
    (md5('qb-demo-variant:var-1-1')::uuid, md5('qb-demo-product:prod-1')::uuid, '500 ml', 'VAR-1-1', 30, 28, 45, 500, 'ml', 15, TRUE),
    (md5('qb-demo-variant:var-1-2')::uuid, md5('qb-demo-product:prod-1')::uuid, '1 Litre', 'VAR-1-2', 58, 54, 30, 1000, 'ml', 15, TRUE),
    (md5('qb-demo-variant:var-2-1')::uuid, md5('qb-demo-product:prod-2')::uuid, 'Pack of 6', 'VAR-2-1', 75, 62, 25, 6, 'pc', 15, TRUE),
    (md5('qb-demo-variant:var-2-2')::uuid, md5('qb-demo-product:prod-2')::uuid, 'Pack of 12', 'VAR-2-2', 145, 119, 18, 12, 'pc', 15, TRUE),
    (md5('qb-demo-variant:var-3-1')::uuid, md5('qb-demo-product:prod-3')::uuid, '500 g (3-4 pcs)', 'VAR-3-1', 120, 95, 0, 500, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-3-2')::uuid, md5('qb-demo-product:prod-3')::uuid, '1 kg', 'VAR-3-2', 230, 179, 0, 1000, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-4-1')::uuid, md5('qb-demo-product:prod-4')::uuid, '250 g', 'VAR-4-1', 40, 28, 0, 250, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-5-1')::uuid, md5('qb-demo-product:prod-5')::uuid, '5 kg', 'VAR-5-1', 275, 235, 40, 5000, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-5-2')::uuid, md5('qb-demo-product:prod-5')::uuid, '10 kg', 'VAR-5-2', 530, 459, 20, 10000, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-6-1')::uuid, md5('qb-demo-product:prod-6')::uuid, '50 g', 'VAR-6-1', 20, 20, 80, 50, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-6-2')::uuid, md5('qb-demo-product:prod-6')::uuid, '115 g Party Pack', 'VAR-6-2', 50, 42, 50, 115, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-7-1')::uuid, md5('qb-demo-product:prod-7')::uuid, '200 ml', 'VAR-7-1', 60, 49, 2, 200, 'ml', 15, TRUE),
    (md5('qb-demo-variant:var-8-1')::uuid, md5('qb-demo-product:prod-8')::uuid, 'Pack of 4 (280 g)', 'VAR-8-1', 60, 54, 65, 280, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-9-1')::uuid, md5('qb-demo-product:prod-9')::uuid, '1 kg', 'VAR-9-1', 45, 34, 0, 1000, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-9-2')::uuid, md5('qb-demo-product:prod-9')::uuid, '2 kg', 'VAR-9-2', 90, 65, 0, 2000, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-10-1')::uuid, md5('qb-demo-product:prod-10')::uuid, '100 g', 'VAR-10-1', 58, 56, 50, 100, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-10-2')::uuid, md5('qb-demo-product:prod-10')::uuid, '500 g', 'VAR-10-2', 275, 260, 30, 500, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-11-1')::uuid, md5('qb-demo-product:prod-11')::uuid, '400 g', 'VAR-11-1', 50, 45, 28, 400, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-12-1')::uuid, md5('qb-demo-product:prod-12')::uuid, '1 kg', 'VAR-12-1', 110, 89, 40, 1000, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-12-2')::uuid, md5('qb-demo-product:prod-12')::uuid, '5 kg', 'VAR-12-2', 520, 429, 25, 5000, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-13-1')::uuid, md5('qb-demo-product:prod-13')::uuid, '200 g', 'VAR-13-1', 55, 48, 70, 200, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-13-2')::uuid, md5('qb-demo-product:prod-13')::uuid, '400 g', 'VAR-13-2', 110, 94, 35, 400, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-14-1')::uuid, md5('qb-demo-product:prod-14')::uuid, '300 ml Can', 'VAR-14-1', 40, 38, 90, 300, 'ml', 15, TRUE),
    (md5('qb-demo-variant:var-14-2')::uuid, md5('qb-demo-product:prod-14')::uuid, 'Pack of 6 Cans', 'VAR-14-2', 240, 215, 30, 6, 'pc', 15, TRUE),
    (md5('qb-demo-variant:var-15-1')::uuid, md5('qb-demo-product:prod-15')::uuid, '950 g Squeezo', 'VAR-15-1', 140, 115, 35, 950, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-16-1')::uuid, md5('qb-demo-product:prod-16')::uuid, '500 g', 'VAR-16-1', 320, 279, 45, 500, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-16-2')::uuid, md5('qb-demo-product:prod-16')::uuid, '1 kg', 'VAR-16-2', 620, 535, 20, 1000, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-17-1')::uuid, md5('qb-demo-product:prod-17')::uuid, '60 g', 'VAR-17-1', 90, 85, 75, 60, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-17-2')::uuid, md5('qb-demo-product:prod-17')::uuid, '150 g', 'VAR-17-2', 195, 175, 40, 150, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-18-1')::uuid, md5('qb-demo-product:prod-18')::uuid, '200 g', 'VAR-18-1', 40, 35, 60, 200, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-19-1')::uuid, md5('qb-demo-product:prod-19')::uuid, 'Pack of 4 x 75 g', 'VAR-19-1', 140, 122, 45, 300, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-20-1')::uuid, md5('qb-demo-product:prod-20')::uuid, 'Pack of 34 Pants', 'VAR-20-1', 599, 479, 25, 34, 'pc', 15, TRUE),
    (md5('qb-demo-variant:var-21-1')::uuid, md5('qb-demo-product:prod-21')::uuid, '750 ml Bottle', 'VAR-21-1', 175, 145, 50, 750, 'ml', 15, TRUE),
    (md5('qb-demo-variant:var-22-1')::uuid, md5('qb-demo-product:prod-22')::uuid, '1 Litre', 'VAR-22-1', 215, 189, 40, 1000, 'ml', 15, TRUE),
    (md5('qb-demo-variant:var-23-1')::uuid, md5('qb-demo-product:prod-23')::uuid, '1.2 kg', 'VAR-23-1', 380, 340, 20, 1200, 'g', 15, TRUE),
    (md5('qb-demo-variant:var-23-2')::uuid, md5('qb-demo-product:prod-23')::uuid, '3 kg', 'VAR-23-2', 850, 765, 15, 3000, 'g', 15, TRUE)
ON CONFLICT (id) DO NOTHING;

-- Opening balances in stock history (once)
INSERT INTO public.inventory_movements (
    variant_id, product_id, store_id, movement_type, reason, quantity, unit, base_quantity, base_unit,
    previous_quantity, quantity_changed, new_quantity, reserved_before, reserved_after, note, actor_label)
SELECT pv.id, pv.product_id, (SELECT id FROM public.stores ORDER BY created_at LIMIT 1),
       'opening_balance', 'opening_balance', pv.stock_quantity, 'pack', pv.stock_quantity * pv.pack_size, pv.base_unit,
       0, pv.stock_quantity, pv.stock_quantity, 0, 0, 'Migrated from the demo catalog', 'System'
FROM public.product_variants pv
JOIN public.products p ON p.id = pv.product_id AND p.inventory_mode = 'variant'
WHERE pv.sku LIKE 'VAR-%' AND pv.stock_quantity > 0
  AND NOT EXISTS (SELECT 1 FROM public.inventory_movements m WHERE m.variant_id = pv.id AND m.movement_type = 'opening_balance');

INSERT INTO public.inventory_movements (
    variant_id, product_id, store_id, movement_type, reason, quantity, unit, base_quantity, base_unit,
    previous_quantity, quantity_changed, new_quantity, reserved_before, reserved_after, note, actor_label)
SELECT NULL, p.id, (SELECT id FROM public.stores ORDER BY created_at LIMIT 1),
       'opening_balance', 'opening_balance', p.shared_stock, p.stock_base_unit, p.shared_stock, p.stock_base_unit,
       0, p.shared_stock, p.shared_stock, 0, 0, 'Migrated from the demo catalog (shared pool)', 'System'
FROM public.products p
WHERE p.inventory_mode = 'shared' AND p.shared_stock > 0
  AND p.id IN (md5('qb-demo-product:prod-9')::uuid, md5('qb-demo-product:prod-3')::uuid)
  AND NOT EXISTS (SELECT 1 FROM public.inventory_movements m WHERE m.product_id = p.id AND m.variant_id IS NULL AND m.movement_type = 'opening_balance');

SELECT set_config('qb.inventory_write', '', false);
