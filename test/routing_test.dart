import 'package:flutter_test/flutter_test.dart';
import 'package:quick_basket/main.dart';

void main() {
  test('the rider app opened directly has no customer screen underneath (no back arrow into the shop)', () {
    final r = QuickBasketApp.initialRoutes('/rider');
    expect(r.length, 1);
    expect(r.single.settings.name, '/rider');
  });

  test('the admin panel opened directly starts on its own', () {
    expect(QuickBasketApp.initialRoutes('/admin').map((r) => r.settings.name), ['/admin']);
    expect(QuickBasketApp.initialRoutes('/store').map((r) => r.settings.name), ['/store']);
  });

  test('the shop and unknown links open the customer home', () {
    expect(QuickBasketApp.initialRoutes('/').map((r) => r.settings.name), ['/']);
    expect(QuickBasketApp.initialRoutes('/nope').map((r) => r.settings.name), ['/']);
  });
}
