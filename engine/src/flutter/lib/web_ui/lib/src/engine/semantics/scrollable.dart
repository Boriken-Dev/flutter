// Copyright 2013 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:ui/src/engine.dart';
import 'package:ui/ui.dart' as ui;

/// Implements vertical and horizontal scrolling functionality for semantics
/// objects.
///
/// Scrolling is controlled by sending the current DOM scroll position in a
/// [ui.SemanticsAction.scrollToOffset] to the framework where it applies the
/// value to its scrollable and the engine receives a [ui.SemanticsUpdate]
/// containing the new [SemanticsObject.scrollPosition] and child positions.
class SemanticScrollable extends SemanticRole {
  SemanticScrollable(SemanticsObject semanticsObject)
    : super.withBasics(
        EngineSemanticsRole.scrollable,
        semanticsObject,
        preferredLabelRepresentation: LabelRepresentation.ariaLabel,
      ) {
    // Mark as group to prevent the browser from merging this element along with
    // all the children into one giant node. This is what happened with the
    // repro provided in https://github.com/flutter/flutter/issues/130950.
    setAriaRole('group');
  }

  /// Disables browser-driven scrolling in the presence of pointer events.
  GestureModeCallback? _gestureModeListener;

  /// DOM element used to indicate to the browser the total quantity of available
  /// content under this scrollable area. This element is sized based on the
  /// total scroll extent calculated by scrollExtentMax - scrollExtentMin + rect.height
  /// of the [SemanticsObject] managed by this scrollable.
  DomElement? _scrollOverflowElement;

  /// Listens to HTML "scroll" gestures detected by the browser.
  ///
  /// When the browser detects a "scroll" gesture we send the updated DOM scroll position
  /// to the framework in a [ui.SemanticsAction.scrollToOffset].
  @visibleForTesting
  DomEventListener? scrollListener;

  /// Whether this scrollable can scroll vertically or horizontally.
  bool get _canScroll =>
      semanticsObject.isVerticalScrollContainer || semanticsObject.isHorizontalScrollContainer;

  /// The previous value of the "scrollTop" or "scrollLeft" property of this object's
  /// [element], used to determine if the content was scrolled.
  int _previousDomScrollPosition = 0;

  /// Whether a horizontal list starts at its right end, as one that runs from
  /// right to left does. Its DOM scroll position counts from the other end.
  bool? _startsAtRight;

  /// Where the list and its children were at the last update.
  double? _lastPosition;
  Map<int, double> _lastLefts = <int, double>{};

  /// The scroll extent at the end of what the DOM content spans.
  double _contentEnd = 0.0;

  /// How far past the present position the content of an endless list reaches,
  /// in viewports.
  static const int _endlessViewports = 4;

  /// The longest content given its full size. Browsers cut an element off at
  /// some millions of pixels, Firefox at about 17.9, which would move the far
  /// end of a list that counts from it.
  static const double _largestContent = 1e7;

  /// Turns a scroll position into the DOM's scroll offset, and back.
  double _mirrored(double offset) => (_startsAtRight ?? false) ? _contentEnd - offset : offset;

  void _updateDirection() {
    if (!semanticsObject.isHorizontalScrollContainer) {
      return;
    }
    final double position = semanticsObject.scrollPosition!;
    final bool left = semanticsObject.hasAction(ui.SemanticsAction.scrollLeft);
    final bool right = semanticsObject.hasAction(ui.SemanticsAction.scrollRight);
    final bool atStart = position <= semanticsObject.scrollExtentMin!;
    final bool atEnd = position >= semanticsObject.scrollExtentMax!;
    _readDirectionFromMovement(position);
    // At an end of a list the framework offers only the way out of it, named
    // after the way the list runs.
    if (left != right && (atStart || atEnd)) {
      _startsAtRight = atStart ? right : left;
    } else if (!atStart && !atEnd) {
      // A list first seen between its ends is read from where its children
      // are, or from its text when they do not tell.
      _startsAtRight ??= _childrenRunRightToLeft() ?? _textRunsRightToLeft();
    }
  }

  /// Reads the direction from which way the children went as the position
  /// changed.
  void _readDirectionFromMovement(double position) {
    final Map<int, double> lefts = _childLefts();
    final double moved = position - (_lastPosition ?? position);
    var rightward = 0;
    if (moved != 0) {
      for (final MapEntry<int, double> child in lefts.entries) {
        final double? last = _lastLefts[child.key];
        // Only a child that went as far as the list did tells: others changed
        // their place in it.
        if (last != null && ((child.value - last).abs() - moved.abs()).abs() < 1) {
          rightward += ((child.value - last).sign * moved.sign).toInt();
        }
      }
    }
    if (rightward != 0) {
      _startsAtRight = rightward > 0;
    }
    _lastPosition = position;
    _lastLefts = lefts;
  }

  /// The left edge of each child, by its id.
  Map<int, double> _childLefts() {
    final lefts = <int, double>{};
    semanticsObject.visitDepthFirstInTraversalOrder((SemanticsObject node) {
      // The visit starts with the list itself, and goes below its children.
      if (node.parent == semanticsObject) {
        lefts[node.id] = node.rect!.left + (node.transform?[12] ?? 0.0);
      }
      return true;
    });
    return lefts;
  }

  /// Whether later children lie to the left of earlier ones, or null when the
  /// children do not tell.
  bool? _childrenRunRightToLeft() {
    final Int32List? order = semanticsObject.childrenInHitTestOrder;
    if (order == null || order.length < 2) {
      return null;
    }
    final Map<int, double> lefts = _childLefts();
    // The hit test order is the paint order reversed, so each child comes
    // before the one that precedes it in the list. The neighbors that agree
    // outnumber the few that paint order puts apart, e.g. between two slivers.
    var leftward = 0;
    for (var i = 1; i < order.length; i++) {
      leftward += (lefts[order[i]]! - lefts[order[i - 1]]!).sign.toInt();
    }
    return leftward == 0 ? null : leftward > 0;
  }

  bool _textRunsRightToLeft() {
    ui.TextDirection? direction;
    semanticsObject.visitDepthFirstInTraversalOrder((SemanticsObject node) {
      direction = node.textDirection;
      return direction == null;
    });
    return direction == ui.TextDirection.rtl;
  }

  /// Responds to browser-detected "scroll" gestures.
  void _recomputeScrollPosition() {
    if (_domScrollPosition != _previousDomScrollPosition) {
      if (!EngineSemantics.instance.shouldAcceptBrowserGesture('scroll')) {
        return;
      }

      _previousDomScrollPosition = _domScrollPosition;
      _updateScrollableState();
      semanticsObject.recomputePositionAndSize();
      semanticsObject.updateChildrenPositionAndSize();

      final int semanticsId = semanticsObject.id;
      final offsets = Float64List(2);

      // Either SemanticsObject.isVerticalScrollContainer or
      // SemanticsObject.isHorizontalScrollContainer should be
      // true otherwise scrollToOffset cannot be called.
      if (semanticsObject.isVerticalScrollContainer) {
        offsets[0] = 0.0;
        offsets[1] = element.scrollTop;
      } else {
        assert(semanticsObject.isHorizontalScrollContainer);
        offsets[0] = _mirrored(element.scrollLeft);
        offsets[1] = 0.0;
      }

      final ByteData? message = const StandardMessageCodec().encodeMessage(offsets);
      EnginePlatformDispatcher.instance.invokeOnSemanticsAction(
        viewId,
        semanticsId,
        ui.SemanticsAction.scrollToOffset,
        message,
      );
    }
  }

  @override
  void initState() {
    // Scrolling is controlled by setting overflow-y/overflow-x to 'scroll`. The
    // default overflow = "visible" needs to be unset.
    semanticsObject.element.style.overflow = '';
    // On macOS the scrollbar behavior which can be set in the settings application
    // may sometimes insert scrollbars into an application when a peripheral like a
    // mouse or keyboard is plugged in. This causes the clientHeight or clientWidth
    // of the scrollable DOM element to be offset by the width of the scrollbar.
    // This causes issues in the vertical scrolling context because the max scroll
    // extent is calculated by the element's scrollHeight - clientHeight, so when
    // the clientHeight is offset by scrollbar width the browser may there is
    // a greater scroll extent then what is actually available.
    //
    // The scrollbar is already made transparent in SemanticsRole._initElement so here
    // set scrollbar-width to "none" to prevent it from affecting the max scroll extent.
    //
    // Support for scrollbar-width was only added to Safari v18.2+, so versions before
    // that may still experience overscroll issues when macOS inserts scrollbars
    // into the application.
    semanticsObject.element.style.scrollbarWidth = 'none';
  }

  @override
  void update() {
    super.update();
    semanticsObject.owner.addOneTimePostUpdateCallback(() {
      if (!semanticsObject.hasLabel && hasMenuOrListBoxAncestor) {
        setAriaRole('none');
      } else {
        setAriaRole('group');
      }
    });
    if (!_canScroll) {
      _cleanUp();
      semanticsObject.owner.addOneTimePostUpdateCallback(() {
        if (isDisposed) {
          return;
        }

        // The node can no longer scroll, e.g. because its content shrank
        // until it fit inside the viewport. The DOM scroll offset and the
        // scroll adjustments derived from it must be reset, otherwise the
        // children stay shifted by the stale offset and no longer line up
        // with the painted content.
        _resetScrollOffsets();
        semanticsObject.recomputePositionAndSize();
        semanticsObject.updateChildrenPositionAndSize();
      });
      return;
    }
    if (_scrollOverflowElement == null) {
      _scrollOverflowElement = createDomElement('flt-semantics-scroll-overflow');
      _scrollOverflowElement!.style
        ..position = 'absolute'
        ..transformOrigin = '0 0 0'
        // Ignore pointer events since this is a dummy element.
        ..pointerEvents = 'none';
      append(_scrollOverflowElement!);
    }

    semanticsObject.owner.addOneTimePostUpdateCallback(() {
      if (_canScroll) {
        assert(semanticsObject.scrollPosition != null);
        _updateDirection();
        // The browser cuts the scroll offset to what the content spans, so the
        // content gets its size first.
        _updateScrollableState();
        final double offset = _mirrored(semanticsObject.scrollPosition!);
        if (offset != _domScrollPosition) {
          if (semanticsObject.isVerticalScrollContainer) {
            element.scrollTop = offset;
          } else {
            element.scrollLeft = offset;
          }
          _previousDomScrollPosition = _domScrollPosition;
        }
      }
      _updateScrollableState();
      semanticsObject.recomputePositionAndSize();
      semanticsObject.updateChildrenPositionAndSize();
    });

    _updateCssOverflow();

    if (scrollListener == null) {
      // We need to set touch-action:none explicitly here, despite the fact
      // that we already have it on the <body> tag because overflow:scroll
      // still causes the browser to take over pointer events in order to
      // process scrolling. We don't want that when scrolling is handled by
      // the framework.
      //
      // This is effective only in Chrome. Safari does not implement this
      // CSS property. In Safari the `PointerBinding` uses `preventDefault`
      // to prevent browser scrolling.
      element.style.touchAction = 'none';

      // Memoize the tear-off because Dart does not guarantee that two
      // tear-offs of a method on the same instance will produce the same
      // object.
      _gestureModeListener = (_) {
        _updateCssOverflow();
      };
      EngineSemantics.instance.addGestureModeListener(_gestureModeListener!);

      scrollListener = createDomEventListener((DomEvent _) {
        if (!_canScroll) {
          return;
        }
        _recomputeScrollPosition();
      });
      addEventListener('scroll', scrollListener);
    }
  }

  /// The value of "scrollTop" or "scrollLeft", depending on the scroll axis.
  int get _domScrollPosition {
    if (semanticsObject.isVerticalScrollContainer) {
      return element.scrollTop.toInt();
    } else {
      assert(semanticsObject.isHorizontalScrollContainer);
      return element.scrollLeft.toInt();
    }
  }

  void _updateScrollableState() {
    // This value is arbitrary.
    final ui.Rect? rect = semanticsObject.rect;
    if (rect == null) {
      printWarning('Warning! the rect attribute of semanticsObject is null');
      return;
    }
    final double? scrollExtentMax = semanticsObject.scrollExtentMax;
    final double? scrollExtentMin = semanticsObject.scrollExtentMin;
    assert(scrollExtentMax != null);
    assert(scrollExtentMin != null);
    final double viewportExtent = semanticsObject.isVerticalScrollContainer
        ? rect.height
        : rect.width;
    // The browser ignores an infinite size and cuts a huge one, so a list with
    // no end, or a very long one, is given a size that reaches ahead of where it
    // is. One with no start begins where it is.
    final double position = semanticsObject.scrollPosition ?? 0.0;
    _contentEnd = scrollExtentMax! <= _largestContent
        ? scrollExtentMax
        : math.min(scrollExtentMax, position + _endlessViewports * viewportExtent);
    final double contentStart = scrollExtentMin!.isFinite
        ? scrollExtentMin
        : math.min(position, 0.0);
    // With no start to count from, a position below zero has no offset in the
    // DOM: the content gets no size, so that the browser does not scroll it.
    final double scrollExtentTotal = !scrollExtentMin.isFinite && position < 0
        ? 0.0
        : _contentEnd - contentStart + viewportExtent;
    // Place the _scrollOverflowElement at the beginning of the content
    // and size it based on the total scroll extent so the browser
    // knows how much scrollable content there is.
    if (semanticsObject.isVerticalScrollContainer) {
      _scrollOverflowElement!.style
        // The cross axis size should be non-zero so it is taken into
        // account in the scrollable elements scrollHeight.
        ..width = '1px'
        ..height = '${scrollExtentTotal.toStringAsFixed(1)}px';
      semanticsObject
        ..verticalScrollAdjustment = element.scrollTop
        ..horizontalScrollAdjustment = 0.0;
    } else if (semanticsObject.isHorizontalScrollContainer) {
      _scrollOverflowElement!.style
        ..width = '${scrollExtentTotal.toStringAsFixed(1)}px'
        // The cross axis size should be non-zero so it is taken into
        // account in the scrollable elements scrollHeight.
        ..height = '1px';
      semanticsObject
        ..verticalScrollAdjustment = 0.0
        ..horizontalScrollAdjustment = element.scrollLeft;
    } else {
      _scrollOverflowElement!.style
        ..transform = 'translate(0px,0px)'
        ..width = '0px'
        ..height = '0px';
      _resetScrollOffsets();
    }
  }

  /// Resets the browser's scroll offset of this object's [element] and the
  /// scroll adjustments applied to the positions of its children.
  ///
  /// Called when the object can no longer scroll, e.g. because its content
  /// shrank until it fit inside the viewport.
  void _resetScrollOffsets() {
    element.scrollLeft = 0.0;
    element.scrollTop = 0.0;
    _previousDomScrollPosition = 0;
    semanticsObject
      ..verticalScrollAdjustment = 0.0
      ..horizontalScrollAdjustment = 0.0;
  }

  void _updateCssOverflow() {
    switch (EngineSemantics.instance.gestureMode) {
      case GestureMode.browserGestures:
        // overflow:scroll will cause the browser report "scroll" events when
        // the accessibility focus shifts outside the visible bounds.
        //
        // Note that on Android overflow:hidden also works. However, we prefer
        // "scroll" because it works both on Android and iOS.
        if (semanticsObject.isVerticalScrollContainer) {
          // This will reset both `overflow-x` and `overflow-y`.
          element.style.removeProperty('overflow');
          element.style.overflowY = 'scroll';
        } else if (semanticsObject.isHorizontalScrollContainer) {
          // This will reset both `overflow-x` and `overflow-y`.
          element.style.removeProperty('overflow');
          element.style.overflowX = 'scroll';
        } else {
          element.style.overflow = 'hidden';
        }
      case GestureMode.pointerEvents:
        // We use "hidden" instead of "scroll" so that the browser does
        // not "steal" pointer events. Flutter gesture recognizers need
        // all pointer events in order to recognize gestures correctly.
        element.style.overflow = 'hidden';
    }
  }

  @override
  void dispose() {
    super.dispose();
    _cleanUp();
  }

  void _cleanUp() {
    _scrollOverflowElement?.remove();
    _scrollOverflowElement = null;
    final DomCSSStyleDeclaration style = element.style;
    style.removeProperty('overflowY');
    style.removeProperty('overflowX');
    style.removeProperty('touch-action');
    if (scrollListener != null) {
      removeEventListener('scroll', scrollListener);
      scrollListener = null;
    }
    if (_gestureModeListener != null) {
      EngineSemantics.instance.removeGestureModeListener(_gestureModeListener!);
      _gestureModeListener = null;
    }
  }

  @override
  bool focusAsRouteDefault() => focusable?.focusAsRouteDefault() ?? false;
}
