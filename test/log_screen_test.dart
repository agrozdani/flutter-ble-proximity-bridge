import 'package:ble_proximity_bridge/src/logging/log.dart';
import 'package:ble_proximity_bridge/src/ui/log_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// The Logs screen: when it follows new lines, and when it leaves the reader
/// alone. Lines go to the one [Log.buffer] of the process, so they add up
/// from test to test.
void main() {
  final list = find.byType(ListView);
  final following = find.byTooltip('Stop following');
  final notFollowing = find.byTooltip('Follow new lines');

  ScrollPosition position(WidgetTester tester) => tester
      .state<ScrollableState>(
        find.descendant(of: list, matching: find.byType(Scrollable)).first,
      )
      .position;

  void expectAtEnd(WidgetTester tester) =>
      expect(position(tester).pixels, position(tester).maxScrollExtent);

  /// Logs [count] short lines, then [long] that each take several rows.
  void log(int count, {int long = 0}) {
    for (var i = 0; i < count; i++) {
      Log.i('test', 'line $i');
    }
    for (var i = 0; i < long; i++) {
      Log.i('test', 'long line $i ${'x ' * 150}');
    }
  }

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: LogScreen()));
    await tester.pumpAndSettle();
  }

  /// Logs a line and lets the screen's 200 ms refresh show it.
  Future<void> logAndRefresh(WidgetTester tester, String message) async {
    Log.i('test', message);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
  }

  testWidgets('follows new lines', (tester) async {
    log(100);
    await open(tester);
    await logAndRefresh(tester, 'the newest line');
    await tester.pumpAndSettle();
    expect(find.textContaining('the newest line'), findsOneWidget);
    expectAtEnd(tester);
  });

  testWidgets('scrolling back stops following', (tester) async {
    log(100);
    await open(tester);
    await tester.drag(list, const Offset(0, 200));
    await tester.pumpAndSettle();
    expect(notFollowing, findsOneWidget);

    final at = position(tester).pixels;
    await logAndRefresh(tester, 'a line while reading');
    await tester.pumpAndSettle();
    expect(position(tester).pixels, at);

    await tester.tap(notFollowing);
    await tester.pumpAndSettle();
    expect(following, findsOneWidget);
    expectAtEnd(tester);
  });

  testWidgets('a new line does not interrupt a slow drag back', (tester) async {
    log(100);
    await open(tester);
    final finger = await tester.startGesture(tester.getCenter(list));
    // Past the touch slop: the list is being dragged from here on.
    await finger.moveBy(const Offset(0, 30));
    await tester.pump();
    final start = position(tester).pixels;
    // 10 px a line: the screen refreshes before the drag has gone far enough
    // to stop following.
    for (var i = 0; i < 12; i++) {
      await finger.moveBy(const Offset(0, 10));
      await logAndRefresh(tester, 'busy $i');
    }
    expect(position(tester).pixels, start - 120);
    await finger.up();
    await tester.pumpAndSettle();
    expect(notFollowing, findsOneWidget);
  });

  testWidgets('a small drag back returns to the end when it is over', (
    tester,
  ) async {
    log(100);
    await open(tester);
    final finger = await tester.startGesture(tester.getCenter(list));
    await finger.moveBy(const Offset(0, 30));
    await finger.moveBy(const Offset(0, 5));
    await logAndRefresh(tester, 'a line during the drag');
    await finger.up();
    await tester.pumpAndSettle();
    expect(following, findsOneWidget);
    expectAtEnd(tester);
  });

  testWidgets('Follow pressed during a fling back takes effect', (
    tester,
  ) async {
    log(300);
    await open(tester);
    await tester.fling(list, const Offset(0, 200), 3000);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(notFollowing);
    await tester.pumpAndSettle();
    expect(following, findsOneWidget);
    expectAtEnd(tester);
  });

  testWidgets('a filter that lets more lines through keeps following', (
    tester,
  ) async {
    log(100);
    await open(tester);
    await tester.tap(find.text('E'));
    await tester.pumpAndSettle();
    expect(find.text('Logs (0)'), findsOneWidget);
    await tester.tap(find.text('D'));
    await tester.pumpAndSettle();
    expect(following, findsOneWidget);
    expect(position(tester).maxScrollExtent, greaterThan(0));
    expectAtEnd(tester);
  });

  testWidgets('in landscape nothing sits under the camera cutout', (
    tester,
  ) async {
    // An iPhone 17 Pro in landscape.
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(874, 402);
    const padding = FakeViewPadding(left: 62, right: 62, bottom: 20);
    tester.view.padding = padding;
    tester.view.viewPadding = padding;
    addTearDown(tester.view.reset);
    log(50);
    await open(tester);
    for (final finder in [
      find.byType(TextField),
      find.byType(SelectableText).last,
    ]) {
      final rect = tester.getRect(finder);
      expect(rect.left, greaterThanOrEqualTo(62), reason: '$finder');
      expect(rect.right, lessThanOrEqualTo(874 - 62), reason: '$finder');
    }
  });

  // Last: its long lines would leave every later test with an uneven list.
  testWidgets('opens at the last line, also when later lines are longer', (
    tester,
  ) async {
    log(150, long: 150);
    await open(tester);
    expect(following, findsOneWidget);
    expect(find.textContaining('long line 149 ').hitTestable(), findsOneWidget);
    expectAtEnd(tester);
  });
}
