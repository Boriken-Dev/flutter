// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:test/bootstrap/browser.dart';
import 'package:test/test.dart';
import 'package:ui/src/engine.dart';
import 'package:ui/ui.dart' as ui;

import '../../common/test_initialization.dart';
import 'semantics_tester.dart';

DateTime _testTime = DateTime(2018, 12, 17);

EngineSemantics semantics() => EngineSemantics.instance;
EngineSemanticsOwner owner() => EnginePlatformDispatcher.instance.implicitView!.semantics;

void main() {
  internalBootstrapBrowserTest(() {
    return testMain;
  });
}

Future<void> testMain() async {
  await bootstrapAndRunApp(withImplicitView: true);
  setUp(() {
    EngineSemantics.debugResetSemantics();
  });

  test('SemanticScrollable transitions from non-scrollable to scrollable', () async {
    semantics()
      ..debugOverrideTimestampFunction(() => _testTime)
      ..semanticsEnabled = true;

    final tester = SemanticsTester(owner());

    // Initial state: Generic node, NOT scrollable
    tester.updateNode(
      id: 0,
      flags: const ui.SemanticsFlags(
        isEnabled: ui.Tristate.isTrue,
        // No scroll container flags
      ),
      rect: const ui.Rect.fromLTRB(0, 0, 100, 100),
    );
    tester.apply();

    // Should NOT have flt-semantics-scroll-overflow
    expectSemanticsTree(owner(), '<sem></sem>');
    expect(owner().semanticsHost.querySelector('flt-semantics-scroll-overflow'), isNull);

    // Make it Vertical Scrollable
    tester.updateNode(
      id: 0,
      flags: const ui.SemanticsFlags(isEnabled: ui.Tristate.isTrue, hasImplicitScrolling: true),
      scrollChildren: 10,
      scrollIndex: 0,
      scrollExtentMin: 0.0,
      scrollExtentMax: 500.0,
      scrollPosition: 0.0,
      rect: const ui.Rect.fromLTRB(0, 0, 100, 100),
      hasScrollUp: true,
      hasScrollDown: true,
    );
    tester.apply();

    // Now it should be a scrollable and have the overflow element.
    expectSemanticsTree(
      owner(),
      '<sem role="group"><flt-semantics-scroll-overflow></flt-semantics-scroll-overflow></sem>',
    );
    expect(owner().semanticsHost.querySelector('flt-semantics-scroll-overflow'), isNotNull);

    // Transition back to NON-scrollable provided (remove actions)
    // BUT keep hasImplicitScrolling: true so it stays as SemanticScrollable role
    tester.updateNode(
      id: 0,
      flags: const ui.SemanticsFlags(isEnabled: ui.Tristate.isTrue, hasImplicitScrolling: true),
      rect: const ui.Rect.fromLTRB(0, 0, 100, 100),
      // Implicitly actions = 0 (no scroll flags set)
    );
    tester.apply();

    // Should still have role="group" (from SemanticScrollable)
    expectSemanticsTree(owner(), '<sem role="group"></sem>');
    // Should NOT have overflow element because it cannot scroll
    expect(owner().semanticsHost.querySelector('flt-semantics-scroll-overflow'), isNull);

    // Verify it is indeed SemanticScrollable
    expect(tester.getSemanticsObject(0).semanticRole, isA<SemanticScrollable>());

    semantics().semanticsEnabled = false;
  });

  // A list that is already scrolled when its semantics are built, e.g. when
  // they come back after a dialog closes, holds only the rows near the viewport.
  test('scrolls a vertical scrollable that appears already scrolled', () {
    semantics()
      ..debugOverrideTimestampFunction(() => _testTime)
      ..semanticsEnabled = true;

    addTearDown(() {
      semantics().semanticsEnabled = false;
    });

    final tester = SemanticsTester(owner());
    const viewportExtent = 400.0;
    const rowExtent = 40.0;
    const scrollOffset = 1000.0;

    tester.updateNode(
      id: 0,
      flags: const ui.SemanticsFlags(hasImplicitScrolling: true),
      hasScrollUp: true,
      hasScrollDown: true,
      scrollChildren: 60,
      scrollIndex: 25,
      scrollExtentMin: 0,
      scrollExtentMax: 60 * rowExtent - viewportExtent,
      scrollPosition: scrollOffset,
      rect: const ui.Rect.fromLTRB(0, 0, viewportExtent, viewportExtent),
      children: <SemanticsNodeUpdate>[
        for (var i = 25; i < 35; i++)
          tester.updateNode(
            id: i + 1,
            hasTap: true,
            rect: const ui.Rect.fromLTRB(0, 0, viewportExtent, rowExtent),
            transform: Matrix4.translationValues(0, rowExtent * i - scrollOffset, 0).toFloat64(),
          ),
      ],
    );
    tester.apply();

    final SemanticsObject list = tester.getSemanticsObject(0);
    expect(list.element.scrollTop, scrollOffset);
    expect(list.verticalScrollAdjustment, scrollOffset);
    // Row 29 (id 30) is painted at viewport y=160..200.
    expect(domDocument.elementFromPoint(200, 180), tester.getSemanticsObject(30).element);
  });

  // A list of 20 columns, 40px each, in a 400px viewport, as the framework
  // describes it at [offset]. A list that starts at its right end offers the
  // actions the other way around.
  SemanticsNodeUpdate columns(
    SemanticsTester tester,
    double offset, {
    required bool startsAtRight,
    ui.TextDirection? textDirection,
    int visible = 20,
    double? extentMax,
    bool reverseHitTestOrder = true,
  }) {
    const viewportExtent = 400.0;
    const columnExtent = 40.0;
    final double scrollExtentMax = extentMax ?? 20 * columnExtent - viewportExtent;
    return tester.updateNode(
      id: 0,
      flags: const ui.SemanticsFlags(hasImplicitScrolling: true),
      hasScrollLeft: startsAtRight ? offset > 0 : offset < scrollExtentMax,
      hasScrollRight: startsAtRight ? offset < scrollExtentMax : offset > 0,
      scrollChildren: 20,
      scrollIndex: 0,
      scrollExtentMin: 0,
      scrollExtentMax: scrollExtentMax,
      scrollPosition: offset,
      rect: const ui.Rect.fromLTRB(0, 0, viewportExtent, viewportExtent),
      reverseHitTestOrder: reverseHitTestOrder,
      children: <SemanticsNodeUpdate>[
        // Column 7 is the first one on screen at offset 300.
        for (var i = visible == 1 ? 7 : 0; i < (visible == 1 ? 8 : 20); i++)
          tester.updateNode(
            id: i + 1,
            hasTap: true,
            label: 'column $i',
            textDirection: textDirection,
            rect: const ui.Rect.fromLTRB(0, 0, columnExtent, viewportExtent),
            transform: Matrix4.translationValues(
              startsAtRight
                  ? viewportExtent - columnExtent * (i + 1) + offset
                  : columnExtent * i - offset,
              0,
              0,
            ).toFloat64(),
          ),
      ],
    );
  }

  // The offset that the browser's next scroll of the list sends to the framework.
  Future<double> offsetAfterScroll(DomElement list, {double? left, double? top}) async {
    final ui.SemanticsActionEventCallback? previous =
        ui.PlatformDispatcher.instance.onSemanticsActionEvent;
    final event = Completer<ui.SemanticsActionEvent>();
    ui.PlatformDispatcher.instance.onSemanticsActionEvent = event.complete;
    if (left != null) {
      list.scrollLeft = left;
    } else {
      list.scrollTop = top!;
    }
    final offsets = const StandardMessageCodec().decodeMessage(
      (await event.future).arguments! as ByteData,
    ) as Float64List;
    ui.PlatformDispatcher.instance.onSemanticsActionEvent = previous;
    return offsets[left != null ? 0 : 1];
  }

  test('scrolls a horizontal scrollable that appears already scrolled', () async {
    semantics()
      ..debugOverrideTimestampFunction(() => _testTime)
      ..semanticsEnabled = true;
    addTearDown(() {
      semantics().semanticsEnabled = false;
    });

    final tester = SemanticsTester(owner());
    columns(tester, 300, startsAtRight: false, textDirection: ui.TextDirection.ltr);
    tester.apply();

    final SemanticsObject list = tester.getSemanticsObject(0);
    expect(list.element.scrollLeft, 300);
    expect(list.element.scrollTop, 0);
    // Column 12 (id 13) is painted at viewport x=180..220.
    expect(domDocument.elementFromPoint(190, 200), tester.getSemanticsObject(13).element);

    expect(await offsetAfterScroll(list.element, left: 250), 250);
  });

  test('scrolls a scrollable that starts at its right end from that end', () async {
    semantics()
      ..debugOverrideTimestampFunction(() => _testTime)
      ..semanticsEnabled = true;
    addTearDown(() {
      semantics().semanticsEnabled = false;
    });

    final tester = SemanticsTester(owner());
    columns(tester, 0, startsAtRight: true);
    tester.apply();
    final SemanticsObject list = tester.getSemanticsObject(0);
    // The start of the list is its right end.
    expect(list.element.scrollLeft, 400);

    // The browser scrolls towards the left, further into the list.
    expect(await offsetAfterScroll(list.element, left: 100), 300);

    // Between the ends the actions no longer tell which way the list runs.
    columns(tester, 300, startsAtRight: true);
    tester.apply();
    expect(list.element.scrollLeft, 100);
    // Column 12 (id 13) is painted at viewport x=180..220.
    expect(domDocument.elementFromPoint(190, 200), tester.getSemanticsObject(13).element);
  });

  // Slivers are painted last to first, so the order of the hit test does not
  // give the order of a list made of several.
  for (final startsAtRight in <bool>[false, true]) {
    final way = startsAtRight ? 'right to left' : 'left to right';

    test('takes the way a $way list runs from the movement of its children', () async {
      semantics()
        ..debugOverrideTimestampFunction(() => _testTime)
        ..semanticsEnabled = true;
      addTearDown(() {
        semantics().semanticsEnabled = false;
      });

      final tester = SemanticsTester(owner());
      for (final offset in <double>[300, 350]) {
        columns(tester, offset, startsAtRight: startsAtRight, reverseHitTestOrder: false);
        tester.apply();
      }
      final DomElement list = tester.getSemanticsObject(0).element;
      expect(list.scrollLeft, startsAtRight ? 50 : 350);
      expect(await offsetAfterScroll(list, left: startsAtRight ? 0 : 400), 400);
    });
  }

  // A reversed list of an application whose text runs left to right, built again
  // while it is between its ends, as after a dialog closes.
  test('takes the way a list runs from the order of its children between its ends', () {
    semantics()
      ..debugOverrideTimestampFunction(() => _testTime)
      ..semanticsEnabled = true;
    addTearDown(() {
      semantics().semanticsEnabled = false;
    });

    final tester = SemanticsTester(owner());
    columns(tester, 300, startsAtRight: true, textDirection: ui.TextDirection.ltr);
    tester.apply();

    expect(tester.getSemanticsObject(0).element.scrollLeft, 100);
    expect(domDocument.elementFromPoint(190, 200), tester.getSemanticsObject(13).element);
  });

  test('takes the way a list of one child runs from its text', () {
    semantics()
      ..debugOverrideTimestampFunction(() => _testTime)
      ..semanticsEnabled = true;
    addTearDown(() {
      semantics().semanticsEnabled = false;
    });

    final tester = SemanticsTester(owner());
    columns(tester, 300, startsAtRight: true, textDirection: ui.TextDirection.rtl, visible: 1);
    tester.apply();

    expect(tester.getSemanticsObject(0).element.scrollLeft, 100);
  });

  // A browser cuts an element off at some millions of pixels.
  test('scrolls a right-to-left list longer than the browser can show', () async {
    semantics()
      ..debugOverrideTimestampFunction(() => _testTime)
      ..semanticsEnabled = true;
    addTearDown(() {
      semantics().semanticsEnabled = false;
    });

    final tester = SemanticsTester(owner());
    columns(tester, 0, startsAtRight: true, extentMax: 2e8);
    tester.apply();
    final DomElement list = tester.getSemanticsObject(0).element;
    expect(await offsetAfterScroll(list, left: list.scrollLeft - 50), 50);
  });

  // As a looping wheel above its first item: it has no first and no last
  // scroll extent, and a position below zero.
  test('gives no size to an endless scrollable above its zero', () {
    semantics()
      ..debugOverrideTimestampFunction(() => _testTime)
      ..semanticsEnabled = true;
    addTearDown(() {
      semantics().semanticsEnabled = false;
    });

    final tester = SemanticsTester(owner());
    const viewportExtent = 400.0;
    const rowExtent = 40.0;
    const scrollOffset = -1200.0;

    tester.updateNode(
      id: 0,
      flags: const ui.SemanticsFlags(hasImplicitScrolling: true),
      hasScrollUp: true,
      hasScrollDown: true,
      scrollExtentMin: double.negativeInfinity,
      scrollExtentMax: double.infinity,
      scrollPosition: scrollOffset,
      rect: const ui.Rect.fromLTRB(0, 0, viewportExtent, viewportExtent),
      children: <SemanticsNodeUpdate>[
        for (var i = 0; i < 10; i++)
          tester.updateNode(
            id: i + 1,
            hasTap: true,
            rect: const ui.Rect.fromLTRB(0, 0, viewportExtent, rowExtent),
            transform: Matrix4.translationValues(0, rowExtent * i, 0).toFloat64(),
          ),
      ],
    );
    tester.apply();

    // With nothing to scroll the browser does not send a position, which
    // would take the list from where it is to near zero.
    final DomElement list = tester.getSemanticsObject(0).element;
    list.scrollTop = 50;
    expect(list.scrollTop, 0);
  });

  // A list with no item count has no last scroll extent.
  test('keeps the position of an endless scrollable through a browser scroll', () async {
    semantics()
      ..debugOverrideTimestampFunction(() => _testTime)
      ..semanticsEnabled = true;
    addTearDown(() {
      semantics().semanticsEnabled = false;
    });

    final tester = SemanticsTester(owner());
    const viewportExtent = 400.0;
    const rowExtent = 40.0;
    const scrollOffset = 1000.0;

    tester.updateNode(
      id: 0,
      flags: const ui.SemanticsFlags(hasImplicitScrolling: true),
      hasScrollUp: true,
      hasScrollDown: true,
      scrollExtentMin: 0,
      scrollExtentMax: double.infinity,
      scrollPosition: scrollOffset,
      rect: const ui.Rect.fromLTRB(0, 0, viewportExtent, viewportExtent),
      children: <SemanticsNodeUpdate>[
        for (var i = 25; i < 35; i++)
          tester.updateNode(
            id: i + 1,
            hasTap: true,
            rect: const ui.Rect.fromLTRB(0, 0, viewportExtent, rowExtent),
            transform: Matrix4.translationValues(0, rowExtent * i - scrollOffset, 0).toFloat64(),
          ),
      ],
    );
    tester.apply();

    final SemanticsObject list = tester.getSemanticsObject(0);
    expect(list.element.scrollTop, scrollOffset);
    expect(await offsetAfterScroll(list.element, top: scrollOffset + 50), scrollOffset + 50);
  });

  // Regression test for https://github.com/flutter/flutter/issues/195469.
  //
  // When a scrollable list shrinks until its content fits the viewport, the
  // framework drops the scroll actions and the node stops being scrollable.
  // The stale DOM scroll offset and the scroll adjustments derived from it
  // must be reset, otherwise the semantics elements stay shifted and DOM hit
  // tests (e.g. clicks, screen reader hit tests) land on the wrong rows.
  test('resets stale scroll offset when a vertical scrollable stops scrolling', () async {
    semantics()
      ..debugOverrideTimestampFunction(() => _testTime)
      ..semanticsEnabled = true;

    addTearDown(() async {
      semantics().semanticsEnabled = false;
    });

    final tester = SemanticsTester(owner());

    // A 400px viewport containing rows that are 40px tall, matching the
    // repro from the issue.
    const viewportExtent = 400.0;
    const rowExtent = 40.0;

    List<SemanticsNodeUpdate> buildRows(int rowCount, double scrollOffset) {
      return <SemanticsNodeUpdate>[
        for (var i = 0; i < rowCount; i++)
          tester.updateNode(
            id: i + 1,
            hasTap: true,
            rect: const ui.Rect.fromLTRB(0, 0, viewportExtent, rowExtent),
            transform: Matrix4.translationValues(0, rowExtent * i - scrollOffset, 0).toFloat64(),
          ),
      ];
    }

    void updateList(int rowCount, double scrollOffset, {required bool canScroll}) {
      tester.updateNode(
        id: 0,
        flags: const ui.SemanticsFlags(hasImplicitScrolling: true),
        hasScrollUp: canScroll,
        hasScrollDown: canScroll,
        scrollChildren: rowCount,
        scrollIndex: 0,
        scrollExtentMin: 0,
        scrollExtentMax: canScroll ? rowCount * rowExtent - viewportExtent : 0,
        scrollPosition: scrollOffset,
        rect: const ui.Rect.fromLTRB(0, 0, viewportExtent, viewportExtent),
        children: buildRows(rowCount, scrollOffset),
      );
      tester.apply();
    }

    // 20 rows x 40px = 800px of content in a 400px viewport.
    updateList(20, 0, canScroll: true);

    final SemanticsObject list = tester.getSemanticsObject(0);
    final DomElement listElement = list.element;
    expect(listElement.scrollTop, 0);

    // Scroll 300px. The framework echoes the new offset as scrollPosition and
    // the engine applies it to the DOM element's scrollTop.
    updateList(20, 300, canScroll: true);
    expect(listElement.scrollTop, 300);
    expect(list.verticalScrollAdjustment, 300.0);

    // While scrolled, the semantics DOM agrees with the painted content: row
    // 12 (id 13) is painted at viewport y=180..220.
    expect(domDocument.elementFromPoint(200, 190), tester.getSemanticsObject(13).element);

    // Shrink the list to 8 rows (320px < 400px viewport). The framework drops
    // the scroll actions so the node stops being scrollable.
    updateList(8, 0, canScroll: false);

    // The leftover scroll offset and adjustment must be cleared.
    expect(list.verticalScrollAdjustment, 0.0);
    expect(listElement.scrollTop, 0);

    // Row 4 (id 5) is painted at viewport y=160..200; a hit test at that point
    // must resolve to its node, not a stale-offset sibling.
    expect(domDocument.elementFromPoint(200, 180), tester.getSemanticsObject(5).element);
  });

  test('resets stale scroll offset when a horizontal scrollable stops scrolling', () async {
    semantics()
      ..debugOverrideTimestampFunction(() => _testTime)
      ..semanticsEnabled = true;

    addTearDown(() async {
      semantics().semanticsEnabled = false;
    });

    final tester = SemanticsTester(owner());

    const viewportExtent = 400.0;
    const columnExtent = 40.0;

    List<SemanticsNodeUpdate> buildColumns(int columnCount, double scrollOffset) {
      return <SemanticsNodeUpdate>[
        for (var i = 0; i < columnCount; i++)
          tester.updateNode(
            id: i + 1,
            hasTap: true,
            rect: const ui.Rect.fromLTRB(0, 0, columnExtent, viewportExtent),
            transform: Matrix4.translationValues(columnExtent * i - scrollOffset, 0, 0).toFloat64(),
          ),
      ];
    }

    void updateColumns(int columnCount, double scrollOffset, {required bool canScroll}) {
      tester.updateNode(
        id: 0,
        flags: const ui.SemanticsFlags(hasImplicitScrolling: true),
        hasScrollLeft: canScroll,
        hasScrollRight: canScroll,
        scrollChildren: columnCount,
        scrollIndex: 0,
        scrollExtentMin: 0,
        scrollExtentMax: canScroll ? columnCount * columnExtent - viewportExtent : 0,
        scrollPosition: scrollOffset,
        rect: const ui.Rect.fromLTRB(0, 0, viewportExtent, viewportExtent),
        children: buildColumns(columnCount, scrollOffset),
      );
      tester.apply();
    }

    // 20 columns x 40px = 800px of content in a 400px viewport.
    updateColumns(20, 0, canScroll: true);

    final SemanticsObject list = tester.getSemanticsObject(0);
    final DomElement listElement = list.element;
    expect(listElement.scrollLeft, 0);

    // Scroll 300px via the DOM, like a real browser scroll gesture would.
    final ui.SemanticsActionEventCallback? previousActionEventHandler =
        ui.PlatformDispatcher.instance.onSemanticsActionEvent;
    addTearDown(() {
      ui.PlatformDispatcher.instance.onSemanticsActionEvent = previousActionEventHandler;
    });
    final scrollAction = Completer<ui.SemanticsActionEvent>();
    ui.PlatformDispatcher.instance.onSemanticsActionEvent = scrollAction.complete;
    listElement.scrollLeft = 300;
    await scrollAction.future;
    expect(list.horizontalScrollAdjustment, 300.0);

    // The framework echoes the new offset and the updated column positions.
    updateColumns(20, 300, canScroll: true);

    // Column 12 (id 13) is painted at viewport x=180..220.
    expect(domDocument.elementFromPoint(190, 200), tester.getSemanticsObject(13).element);

    // Shrink to 8 columns: no more scroll actions.
    updateColumns(8, 0, canScroll: false);

    expect(list.horizontalScrollAdjustment, 0.0);
    expect(listElement.scrollLeft, 0);
    expect(domDocument.elementFromPoint(180, 200), tester.getSemanticsObject(5).element);
  });
}
