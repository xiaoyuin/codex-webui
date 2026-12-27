part of '../transcript.dart';

class _ReadingList extends ListView {
  _ReadingList({
    super.controller,
    super.reverse,
    super.padding,
    super.keyboardDismissBehavior,
    super.itemCount,
    super.findChildIndexCallback,
    required super.itemBuilder,
  }) : super.builder();

  @override
  Widget buildChildLayout(BuildContext context) =>
      _ReadingSliver(delegate: childrenDelegate);
}

// Keep the mounted turns when their reverse indices change. Unlike SliverList,
// don't also build replacements at their old indices: those may be far away.
class _ReadingSliver extends SliverMultiBoxAdaptorWidget {
  const _ReadingSliver({required super.delegate});

  @override
  RenderSliverList createRenderObject(BuildContext context) =>
      _ReadingLayout(childManager: context as SliverMultiBoxAdaptorElement);
}

// In a reverse list, a turn's top is its scroll offset PLUS its height.
// Track the particular timeline row crossing the top of the viewport, so a
// change above that row in the same turn cancels out of its distance from the
// bottom. The builder wraps the turn Column in single-child proxy boxes.
class _ReadingPoint {
  _ReadingPoint(this.turn, this.top, this.row, this.inset);

  final RenderBox turn;
  final double top, inset;
  final RenderBox? row;

  static _ReadingPoint? capture(RenderBox turn, double top, double edge) {
    RenderBox? column = turn;
    while (column is RenderProxyBox) {
      column = column.child;
    }
    RenderBox? row;
    var inset = 0.0;
    // The optional "load earlier" button is not a stable reading point.
    if (column is! RenderFlex) return null;
    for (var c = column.firstChild; c != null; c = column.childAfter(c)) {
      final y = (c.parentData! as FlexParentData).offset.dy;
      if (y > top - edge) break;
      row = c;
      inset = y;
    }
    return _ReadingPoint(turn, top, row, inset);
  }

  double change(double newTop) {
    final data = row?.parentData;
    final newInset = data is FlexParentData ? data.offset.dy : inset;
    return (newTop - top) - (newInset - inset);
  }
}

class _ReadingLayout extends RenderSliverList {
  _ReadingLayout({required super.childManager});

  RenderBox? _first;
  double _start = 0;
  _ReadingPoint? _point;

  double _insertBeforeFirst() {
    final added = insertAndLayoutLeadingChild(
      constraints.asBoxConstraints(),
      parentUsesSize: true,
    )!;
    (added.parentData! as SliverMultiBoxAdaptorParentData).layoutOffset = 0;
    return added.size.height;
  }

  // Measure before SliverList can recycle the reading point. When a large
  // batch arrives, only fill the cache below it; SliverList can discover the
  // rest as the user scrolls, just as for unbuilt turns at the other end.
  double _measure(RenderBox first, _ReadingPoint point) {
    final box = constraints.asBoxConstraints();
    var top = _start;
    for (RenderBox? c = first; c != null; c = childAfter(c)) {
      c.layout(box, parentUsesSize: true);
      top += c.size.height;
      if (c == point.turn) break;
    }
    var delta = point.change(top);
    // A large collapse can bring previously unbuilt turns into view. Fill
    // the gap before clamping the correction, otherwise we'd report a false
    // bottom. The leading offset is exact once we reach index zero.
    final cacheStart = constraints.scrollOffset + constraints.cacheOrigin;
    if (cacheStart + delta <= 0 && indexOf(first) > 0) {
      delta -= _start;
      while (indexOf(firstChild!) > 0 &&
          cacheStart + delta <= constraints.viewportMainAxisExtent) {
        delta += _insertBeforeFirst();
      }
    }
    return delta;
  }

  @override
  void performLayout() {
    final first = firstChild;
    final previous = _first;
    final point = _point;
    _point = null;
    _first = null;
    // SliverPadding consumes part of the offset before the first turn.
    final pixels =
        constraints.scrollOffset +
        constraints.precedingScrollExtent -
        (constraints.viewportMainAxisExtent - constraints.remainingPaintExtent);
    if (pixels <= 1 && first != null && indexOf(first) > 0) {
      // Never turn an explicit jumpTo(0) into a correction away from zero.
      if (indexOf(first) <= childCount) {
        // Normal append: keep visible turns (selection, folds, images) alive.
        while (indexOf(firstChild!) > 0) {
          _insertBeforeFirst();
        }
      } else {
        // A jump or a large batch should build only the new bottom window.
        collectGarbage(childCount, 0);
      }
    } else if (first != null &&
        first == previous &&
        point != null &&
        point.turn.parent == this &&
        pixels > 1) {
      // Flutter invalidates offsets on a key move. Reuse the measured base
      // of the mounted window instead of extrapolating from maxScrollExtent.
      (first.parentData! as SliverMultiBoxAdaptorParentData).layoutOffset =
          _start;
      final delta = _measure(first, point).clamp(-pixels, double.infinity);
      if (delta.abs() > .001) {
        // Viewport retries layout before paint without a jump or scroll event.
        geometry = SliverGeometry(scrollOffsetCorrection: delta);
        return;
      }
    }
    super.performLayout();
    if (geometry!.scrollOffsetCorrection != null || firstChild == null) return;
    _first = firstChild;
    _start = childScrollOffset(firstChild!)!;
    final edge = constraints.scrollOffset + constraints.remainingPaintExtent;
    for (var c = lastChild; c != null; c = childBefore(c)) {
      final offset = childScrollOffset(c)!;
      if (offset < edge && c.size.height > 0) {
        _point = _ReadingPoint.capture(c, offset + c.size.height, edge);
        if (_point != null) break;
      }
    }
  }
}
