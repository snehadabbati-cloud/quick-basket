import '../../../models/order_model.dart';
import '../../../shared_widgets/qb_ui.dart';

/// Customer wording for a replacement delivery.
String replacementStatusLabel(OrderStatus status) => switch (status) {
      OrderStatus.placed || OrderStatus.confirmed => 'Replacement Confirmed',
      OrderStatus.packing => 'Preparing Replacement',
      OrderStatus.partnerAssigned => 'Delivery Partner Assigned',
      OrderStatus.outForDelivery => 'Out for Delivery',
      OrderStatus.delivered => 'Replacement Delivered',
      OrderStatus.cancelled => 'Replacement cancelled',
    };

/// When each status was really reached, from `order_status_history` rows
/// (oldest first). Going back a step (undo, rider unassigned) forgets the
/// later ones, so an old time is never shown for a step that is repeated.
Map<OrderStatus, DateTime> statusTimesFromHistory(Iterable<(String, DateTime)> history) {
  final times = <OrderStatus, DateTime>{};
  for (final (value, at) in history) {
    final status = OrderStatusExtension.fromString(value);
    times.removeWhere((s, _) => s.index > status.index);
    times.putIfAbsent(status, () => at);
  }
  return times;
}

/// One row of the tracking timeline. [subtitle] is empty when there is
/// nothing true to say yet.
class TimelineStep {
  final String title;
  final String subtitle;
  final bool reached;
  final bool current;
  const TimelineStep(this.title, this.subtitle, {required this.reached, required this.current});
}

/// The tracking timeline. Reached steps show the recorded time, future steps
/// show none; only the last step carries an estimate.
List<TimelineStep> buildOrderTimeline(OrderModel order, OrderStatus status, Map<OrderStatus, DateTime> recorded) {
  // Times the database also keeps on the order, for orders without history.
  final times = <OrderStatus, DateTime>{
    OrderStatus.placed: order.createdAt,
    if (order.pickedUpAt != null) OrderStatus.outForDelivery: order.pickedUpAt!,
    if (order.deliveredAt != null) OrderStatus.delivered: order.deliveredAt!,
    ...recorded,
  };

  String? at(OrderStatus s) {
    final t = times[s];
    if (t == null) return null;
    final c = order.createdAt;
    final sameDay = t.year == c.year && t.month == c.month && t.day == c.day;
    return sameDay ? qbTime(t) : qbFriendlyDate(t);
  }

  String join(List<String?> parts) => parts.whereType<String>().join(' · ');

  final hasRider = (order.riderName ?? '').trim().isNotEmpty;
  final rider = hasRider ? order.riderName!.trim() : 'Delivery partner';
  final expected = 'Expected by ${qbTime(order.createdAt.add(Duration(minutes: order.estimatedDeliveryMinutes)))}';

  // (title, status that reaches it, subtitle once reached)
  final List<(String, OrderStatus, String)> rows;
  if (order.isReplacement) {
    rows = [
      ('Replacement Confirmed', OrderStatus.placed, join(['Your replacement request has been approved', at(OrderStatus.placed)])),
      ('Preparing Replacement', OrderStatus.packing, join(['The dark store is preparing your item', at(OrderStatus.packing)])),
      ('Delivery Partner Assigned', OrderStatus.partnerAssigned, join(['$rider has been assigned', at(OrderStatus.partnerAssigned)])),
      (
        'Out for Delivery',
        OrderStatus.outForDelivery,
        join([
          status == OrderStatus.delivered ? 'Left the store' : 'Your replacement is on its way',
          at(OrderStatus.outForDelivery),
        ]),
      ),
      ('Replacement Delivered', OrderStatus.delivered, join(['Delivered successfully', at(OrderStatus.delivered)])),
    ];
  } else {
    rows = [
      ('Order Placed', OrderStatus.placed, join([at(OrderStatus.placed)])),
      ('Order Confirmed', OrderStatus.confirmed, join([at(OrderStatus.confirmed)])),
      (
        'Packing at Dark Store',
        OrderStatus.packing,
        status == OrderStatus.partnerAssigned && hasRider
            ? join(['Partner $rider assigned', at(OrderStatus.partnerAssigned)])
            : join([at(OrderStatus.packing)]),
      ),
      (
        'Out for Delivery',
        OrderStatus.outForDelivery,
        join([at(OrderStatus.outForDelivery), if (status == OrderStatus.outForDelivery) '$rider on route']),
      ),
      ('Delivered', OrderStatus.delivered, join(['Delivered', at(OrderStatus.delivered)])),
    ];
  }

  final current = rows.lastIndexWhere((r) => r.$2.index <= status.index);
  return [
    for (var i = 0; i < rows.length; i++)
      TimelineStep(
        rows[i].$1,
        i <= current ? rows[i].$3 : (rows[i].$2 == OrderStatus.delivered ? expected : ''),
        reached: i <= current,
        current: i == current,
      ),
  ];
}
