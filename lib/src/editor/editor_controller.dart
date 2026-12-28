import 'package:flutter/services.dart' hide UndoManager;
import 'package:flutter/widgets.dart';

import '../codec/markdown_codec.dart';
import '../model/block.dart';
import '../model/document.dart';
import '../model/inline_entity.dart';
import '../schema/editor_schema.dart';
import '../schema/inline_entity_def.dart';
import 'edit_operation.dart';
import 'input_rule.dart';
import 'offset_mapper.dart' as mapper;
import 'span_builder.dart' as spans;
import 'text_diff.dart';
import 'transaction.dart';
import 'undo_manager.dart';

/// Callback for inline entity taps.
///
/// Inline entities are data-carrying inline styles such as links, mentions,
/// or tags. The callback receives the resolved entity info at the tapped range.
typedef InlineEntityTapCallback<E extends Object> =
    void Function(InlineEntityInfo<E> entity);

/// A concrete contiguous segment occurrence with resolved offsets.
///
/// Unlike [StyledSegment], this includes where the segment lives in the
/// document in block-local, model, and display coordinates.
final class SegmentRun<B extends Object> {
  const SegmentRun({
    required this.blockIndex,
    required this.block,
    required this.segment,
    required this.localStart,
    required this.localEnd,
    required this.globalStart,
    required this.globalEnd,
    required this.displayStart,
    required this.displayEnd,
  });

  final int blockIndex;
  final TextBlock<B> block;
  final StyledSegment segment;
  final int localStart;
  final int localEnd;
  final int globalStart;
  final int globalEnd;
  final int displayStart;
  final int displayEnd;
}

/// Resolved info for a data-carrying inline entity at a concrete range.
///
/// This is the public, editor-level counterpart to [SegmentRun]. It exposes
/// the entity type, payload, text, and ranges without leaking block-local
/// document structure to callers.
class InlineEntityInfo<E extends Object> {
  const InlineEntityInfo({
    required this.type,
    required this.text,
    required this.data,
    required this.modelStart,
    required this.modelEnd,
    required this.displayStart,
    required this.displayEnd,
  });

  /// Public entity key, e.g. [InlineEntityType.link] in the standard schema.
  final E type;

  /// Visible text covered by the entity.
  final String text;

  /// Typed entity payload, e.g. [LinkData] for a link.
  final InlineEntityData data;

  /// Entity range in model/document coordinates.
  final int modelStart;
  final int modelEnd;

  /// Entity range in display/TextField coordinates.
  final int displayStart;
  final int displayEnd;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is InlineEntityInfo<E> &&
          type == other.type &&
          text == other.text &&
          data == other.data &&
          modelStart == other.modelStart &&
          modelEnd == other.modelEnd &&
          displayStart == other.displayStart &&
          displayEnd == other.displayEnd;

  @override
  int get hashCode => Object.hash(
    type,
    text,
    data,
    modelStart,
    modelEnd,
    displayStart,
    displayEnd,
  );

  @override
  String toString() =>
      'InlineEntityInfo(type: $type, text: "$text", data: $data, '
      'model: $modelStart..$modelEnd, display: $displayStart..$displayEnd)';
}

/// Pre-fill info for an inline entity edit UI.
///
/// For a collapsed cursor inside an entity this contains the entity's full text
/// and payload. For a non-collapsed selection it contains the selected text and,
/// only when every entity touched by the selection is the same type with the
/// same attributes, that shared entity payload.
class InlineEntityEditInfo<E extends Object> {
  const InlineEntityEditInfo({this.text = '', this.type, this.data});

  /// Text to pre-fill. Selected text, or the full entity text when the cursor
  /// is collapsed inside an entity.
  final String text;

  /// Entity key when the current selection resolves to exactly one entity.
  final E? type;

  /// Entity payload when the current selection resolves to exactly one entity.
  final InlineEntityData? data;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is InlineEntityEditInfo<E> &&
          text == other.text &&
          type == other.type &&
          data == other.data;

  @override
  int get hashCode => Object.hash(text, type, data);

  @override
  String toString() =>
      'InlineEntityEditInfo(text: "$text", type: $type, data: $data)';
}

/// The bridge between Flutter's TextField and our document model.
///
/// [B] is the block type key, [S] is the inline style key.
///
/// Offset translation is handled by [offset_mapper.dart].
/// Rendering is handled by [span_builder.dart].
/// This class owns the edit pipeline, undo/redo, and public actions.
class EditorController<B extends Object, S extends Object, E extends Object>
    extends TextEditingController {
  EditorController({
    Document<B>? document,
    required EditorSchema<B, S, E> schema,
    List<InputRule>? additionalInputRules,
    InlineEntityTapCallback<E>? onInlineEntityTap,
    ShouldGroupUndo? undoGrouping,
    int maxUndoStack = 100,
  }) : assert(
         B != Object && S != Object && E != Object,
         'EditorController requires explicit type parameters.\n'
         'Use EditorController<BlockType, InlineStyle, InlineEntityType>(...) '
         'instead of EditorController(...).',
       ),
       _document = document ?? Document.empty(schema.defaultBlockType),
       _schema = schema,
       _onInlineEntityTap = onInlineEntityTap,
       _undoManager = UndoManager(
         grouping: undoGrouping,
         maxStackSize: maxUndoStack,
       ) {
    _inputRules = [
      ..._schema.inputRules,
      if (additionalInputRules != null) ...additionalInputRules,
    ];
    _syncToTextField();
    _selectionStyles = _document.stylesAt(
      mapper.displayToModel(_document, value.selection.baseOffset, _schema),
    );
    _typingStyles = _filterTypingStyles(_selectionStyles);
    addListener(_onValueChanged);
  }

  Document<B> _document;
  late final List<InputRule> _inputRules;
  final EditorSchema<B, S, E> _schema;
  final UndoManager _undoManager;
  InlineEntityTapCallback<E>? _onInlineEntityTap;
  bool _isSyncing = false;

  /// The cursor offset at which [_typingStyles] was manually set (by
  /// [toggleStyle]). While the cursor stays at this offset, that typing-style
  /// override is preserved even if the document at the cursor has different
  /// styles.
  /// Set to -1 when no override is active.
  int _styleOverrideOffset = -1;
  TextEditingValue _previousValue = TextEditingValue.empty;

  /// Snapshot of the value BEFORE composing started.
  /// Set on the first composing frame; used to diff when composing resolves.
  TextEditingValue? _preComposingValue;

  /// Model cursor after the last composing edit. Used to position the cursor
  /// when syncing on composing resolve (when the platform text may differ
  /// from the model text, e.g. Safari dead key fix).
  int? _composingModelCursor;

  Set<Object> _selectionStyles = {};
  Set<Object> _typingStyles = {};

  Document<B> get document => _document;
  EditorSchema<B, S, E> get schema => _schema;

  /// Active formatting styles for the current typing position. Typed as `Set<S>`
  /// for exhaustive switch. This represents formatting styles that newly typed
  /// text would inherit, which may differ temporarily from the document styles
  /// when the user has toggled a style at a collapsed cursor.
  Set<S> get activeStyles => _typingStyles.cast<S>().toSet();

  Set<Object> _filterTypingStyles(Iterable<Object> styles) => styles
      .where((style) => _schema.isInlineStyleKey(style))
      .where((style) => !_schema.inlineStyleDef(style).isDataCarrying)
      .toSet();

  void _setStyleStateFromResolvedStyles(
    Iterable<Object> styles, {
    bool preserveTypingOverride = false,
  }) {
    _selectionStyles = Set<Object>.of(styles);
    if (!preserveTypingOverride) {
      _typingStyles = _filterTypingStyles(_selectionStyles);
    }
  }

  /// Called when the editor detects a tap on a data-carrying inline entity.
  InlineEntityTapCallback<E>? get onInlineEntityTap => _onInlineEntityTap;
  set onInlineEntityTap(InlineEntityTapCallback<E>? value) =>
      _onInlineEntityTap = value;
  bool get canUndo => _undoManager.canUndo;
  bool get canRedo => _undoManager.canRedo;

  /// Get the segment attributes at the cursor position.
  /// Returns the attributes of the segment the cursor is inside (e.g.
  /// `{'url': '...'}` for a link). Empty map if no attributes.
  Map<String, dynamic> get currentAttributes {
    if (!value.selection.isValid) return const {};
    // With a selection, prefer the segment being selected (forward).
    // With a collapsed cursor, prefer the segment the cursor is "on" (backward)
    // so that positioning at the end of a link reports that link's attributes.
    final boundary = value.selection.isCollapsed
        ? SegmentBoundary.backward
        : SegmentBoundary.forward;
    return _segmentRunAtDisplayOffset(
          value.selection.baseOffset,
          boundary: boundary,
        )?.segment.attributes ??
        const {};
  }

  /// Pre-fill info for an inline entity edit UI, or null if selection is invalid.
  InlineEntityEditInfo<E>? get inlineEntityEditInfo {
    final sel = value.selection;
    if (!sel.isValid) return null;

    if (sel.isCollapsed) {
      final entity = inlineEntityAtCursor;
      if (entity != null) {
        return InlineEntityEditInfo<E>(
          text: entity.text,
          type: entity.type,
          data: entity.data,
        );
      }
      return InlineEntityEditInfo<E>();
    }

    final (start, end) = _orderedRange(sel);
    final modelStart = displayToModel(start);
    final modelEnd = displayToModel(end);
    final textBuf = StringBuffer();

    _forEachBlockInRange(modelStart, modelEnd, (
      _,
      block,
      localStart,
      localEnd,
    ) {
      if (textBuf.isNotEmpty) textBuf.write('\n');
      textBuf.write(block.plainText.substring(localStart, localEnd));
    });

    final entities = _inlineEntitiesInModelRange(modelStart, modelEnd);
    final firstEntity = entities.isEmpty ? null : entities.first;
    final hasMixedEntities = firstEntity != null &&
        entities.any(
          (entity) =>
              entity.type != firstEntity.type || entity.data != firstEntity.data,
        );

    return InlineEntityEditInfo<E>(
      text: textBuf.toString(),
      type: hasMixedEntities ? null : firstEntity?.type,
      data: hasMixedEntities ? null : firstEntity?.data,
    );
  }

  /// Resolved inline entity at the collapsed cursor, or null.
  ///
  /// Only returns entities for data-carrying inline styles.
  InlineEntityInfo<E>? get inlineEntityAtCursor {
    final sel = value.selection;
    if (!sel.isValid || !sel.isCollapsed) return null;
    return _inlineEntityInfoFromRun(
      _inlineEntityRunAtModelOffset(
        displayToModel(sel.baseOffset),
        boundary: SegmentBoundary.backward,
      ),
    );
  }

  /// Resolved inline entities touched by the current selection.
  ///
  /// - Collapsed selection: returns the entity at the cursor, if any.
  /// - Non-collapsed selection: returns every distinct entity run touched by
  ///   the selection. Adjacent segments with the same entity type and payload
  ///   are coalesced into one logical entity run.
  ///
  /// This method is intentionally factual: it reports which entities are
  /// touched, but does not decide what the app should do when multiple
  /// entities are returned.
  List<InlineEntityInfo<E>> inlineEntitiesInSelection({E? type}) {
    final sel = value.selection;
    if (!sel.isValid) return const [];

    if (sel.isCollapsed) {
      final entity = inlineEntityAtCursor;
      if (entity == null) return const [];
      if (type != null && entity.type != type) return const [];
      return [entity];
    }

    final (start, end) = _orderedRange(sel);
    return _inlineEntitiesInModelRange(
      displayToModel(start),
      displayToModel(end),
      type: type,
    );
  }

  // -- Offset helpers (delegate to offset_mapper) --

  /// Return ordered (start, end) from a possibly-reversed selection.
  static (int, int) _orderedRange(TextSelection sel) {
    final a = sel.baseOffset;
    final b = sel.extentOffset;
    return a < b ? (a, b) : (b, a);
  }

  /// Iterate blocks within a model offset range, calling [visitor] with
  /// the flat block index, the block, and the local (start, end) offsets.
  void _forEachBlockInRange(
    int start,
    int end,
    void Function(
      int flatIndex,
      TextBlock<B> block,
      int localStart,
      int localEnd,
    )
    visitor,
  ) {
    final startPos = _document.blockAt(start);
    final endPos = _document.blockAt(end);
    for (var i = startPos.blockIndex; i <= endPos.blockIndex; i++) {
      final block = _document.allBlocks[i];
      final localStart = i == startPos.blockIndex ? startPos.localOffset : 0;
      final localEnd = i == endPos.blockIndex
          ? endPos.localOffset
          : block.length;
      if (localEnd > localStart) {
        visitor(i, block, localStart, localEnd);
      }
    }
  }

  /// Resolve the concrete segment occurrence at a model offset.
  ///
  /// This mirrors [Document.segmentAt] boundary semantics, but returns the
  /// full resolved run so callers can edit or report ranges without repeating
  /// block/offset math.
  SegmentRun<B>? _segmentRunAtModelOffset(
    int modelOffset, {
    SegmentBoundary boundary = SegmentBoundary.forward,
  }) {
    final pos = _document.blockAt(modelOffset);
    final block = _document.allBlocks[pos.blockIndex];
    var localStart = 0;

    for (var i = 0; i < block.segments.length; i++) {
      final seg = block.segments[i];
      final localEnd = localStart + seg.text.length;
      final isInside =
          pos.localOffset > localStart && pos.localOffset < localEnd;
      final isAtEnd = pos.localOffset == localEnd && seg.text.isNotEmpty;
      final isAtStart = pos.localOffset == localStart && seg.text.isNotEmpty;

      if (isInside ||
          (isAtEnd &&
              (boundary == SegmentBoundary.backward ||
                  i + 1 == block.segments.length)) ||
          (isAtStart &&
              (boundary == SegmentBoundary.forward || localStart == 0))) {
        final globalStart = _document.globalOffset(pos.blockIndex, localStart);
        final globalEnd = _document.globalOffset(pos.blockIndex, localEnd);
        return SegmentRun(
          blockIndex: pos.blockIndex,
          block: block,
          segment: seg,
          localStart: localStart,
          localEnd: localEnd,
          globalStart: globalStart,
          globalEnd: globalEnd,
          displayStart: mapper.modelToDisplay(_document, globalStart, _schema),
          displayEnd: mapper.modelToDisplay(_document, globalEnd, _schema),
        );
      }

      localStart = localEnd;
    }

    return null;
  }

  SegmentRun<B>? _inlineEntityRunAtModelOffset(
    int modelOffset, {
    SegmentBoundary boundary = SegmentBoundary.backward,
  }) {
    final run = _segmentRunAtModelOffset(modelOffset, boundary: boundary);
    return run != null && _inlineEntityDefOf(run.segment) != null ? run : null;
  }

  SegmentRun<B>? _segmentRunAtDisplayOffset(
    int displayOffset, {
    SegmentBoundary boundary = SegmentBoundary.forward,
  }) => _segmentRunAtModelOffset(
    displayToModel(displayOffset),
    boundary: boundary,
  );

  SegmentRun<B>? _inlineEntityRunAtDisplayOffset(
    int displayOffset, {
    SegmentBoundary boundary = SegmentBoundary.backward,
  }) => _inlineEntityRunAtModelOffset(
    displayToModel(displayOffset),
    boundary: boundary,
  );

  InlineEntityDef<E>? _inlineEntityDefOf(StyledSegment seg) {
    if (seg.attributes.isEmpty) return null;
    for (final style in seg.styles) {
      final def = _schema.inlineEntityDefForKey(style);
      if (def != null) return def;
    }
    return null;
  }

  /// Styles and attributes to use for text inserted at [modelOffset].
  /// Uses the segment at [modelOffset] (forward) only when the position is
  /// strictly inside it (not at the segment end), so typing after a link
  /// stays plain; typing inside a link keeps the link.
  (Set<Object>?, Map<String, dynamic>?) _stylesAndAttrsForInsertAt(
    int modelOffset,
  ) {
    final run = _segmentRunAtModelOffset(
      modelOffset,
      boundary: SegmentBoundary.forward,
    );
    if (run != null &&
        _inlineEntityDefOf(run.segment) != null &&
        modelOffset < run.globalEnd) {
      return (Set.of(run.segment.styles), Map.of(run.segment.attributes));
    }
    return (_typingStyles, null);
  }

  /// Return the public entity type for this segment, if any.
  E? _inlineEntityTypeOf(StyledSegment seg) => _inlineEntityDefOf(seg)?.type;

  /// Convert an internal [SegmentRun] into the public entity representation.
  InlineEntityInfo<E>? _inlineEntityInfoFromRun(SegmentRun<B>? run) {
    if (run == null) return null;
    final def = _inlineEntityDefOf(run.segment);
    if (def == null) return null;
    return InlineEntityInfo<E>(
      type: def.type,
      text: run.segment.text,
      data: def.decode(run.segment.attributes),
      modelStart: run.globalStart,
      modelEnd: run.globalEnd,
      displayStart: run.displayStart,
      displayEnd: run.displayEnd,
    );
  }

  List<InlineEntityInfo<E>> _inlineEntitiesInModelRange(
    int start,
    int end, {
    E? type,
  }) {
    if (end <= start) return const [];

    final entities = <InlineEntityInfo<E>>[];
    E? activeType;
    InlineEntityData? activeData;
    var activeText = '';
    int? activeStart;
    int? activeEnd;

    void flush() {
      if (activeType == null ||
          activeData == null ||
          activeStart == null ||
          activeEnd == null) {
        return;
      }
      entities.add(
        InlineEntityInfo<E>(
          type: activeType!,
          text: activeText,
          data: activeData!,
          modelStart: activeStart!,
          modelEnd: activeEnd!,
          displayStart: mapper.modelToDisplay(_document, activeStart!, _schema),
          displayEnd: mapper.modelToDisplay(_document, activeEnd!, _schema),
        ),
      );
      activeType = null;
      activeData = null;
      activeText = '';
      activeStart = null;
      activeEnd = null;
    }

    _forEachBlockInRange(start, end, (blockIndex, block, localStart, localEnd) {
      var offset = 0;
      for (final seg in block.segments) {
        final segStart = offset;
        final segEnd = offset + seg.text.length;
        final touchesSelection = segEnd > localStart && segStart < localEnd;

        if (!touchesSelection) {
          offset = segEnd;
          continue;
        }

        final def = _inlineEntityDefOf(seg);
        if (def == null || (type != null && def.type != type)) {
          flush();
          offset = segEnd;
          continue;
        }

        final data = def.decode(seg.attributes);
        final globalStart = _document.globalOffset(blockIndex, segStart);
        final globalEnd = _document.globalOffset(blockIndex, segEnd);

        if (activeType == def.type &&
            activeData == data &&
            activeEnd == globalStart) {
          activeEnd = globalEnd;
          activeText += seg.text;
        } else {
          flush();
          activeType = def.type;
          activeData = data;
          activeText = seg.text;
          activeStart = globalStart;
          activeEnd = globalEnd;
        }

        offset = segEnd;
      }
    });

    flush();
    return entities;
  }

  /// Fallback visible text when inserting a collapsed entity without explicit text.
  ///
  /// Links default to their URL. Other entity types should supply [text] until
  /// they define a better default representation.
  String? _defaultInlineEntityText(E type, InlineEntityData data) =>
      _schema.inlineEntityDef(type)?.defaultText?.call(data);

  /// Convert a display offset (TextField position) to a model offset.
  int displayToModel(int displayOffset) =>
      mapper.displayToModel(_document, displayOffset, _schema);

  TextSelection _selectionToModel(TextSelection sel) =>
      mapper.selectionToModel(_document, sel, _schema);

  TextSelection _selectionToDisplay(TextSelection sel) =>
      mapper.selectionToDisplay(_document, sel, _schema);

  /// Compute the raw inline keys present at the current selection.
  ///
  /// - Collapsed: keys at the cursor position.
  /// - Non-collapsed: intersection of keys across ALL characters in the
  ///   selection.
  Set<Object> _selectionStylesForSelection(TextSelection sel) {
    final modelSel = _selectionToModel(sel);

    if (sel.isCollapsed) {
      return _document.stylesAt(modelSel.baseOffset);
    }

    final (start, end) = _orderedRange(modelSel);
    if (start == end) return _document.stylesAt(start);

    // Walk segments in the range, intersect their styles.
    Set<Object>? result;
    _forEachBlockInRange(start, end, (_, block, localStart, localEnd) {
      var offset = 0;
      for (final seg in block.segments) {
        final segStart = offset;
        final segEnd = offset + seg.text.length;
        offset = segEnd;
        if (segEnd <= localStart || segStart >= localEnd) continue;
        result = result == null
            ? Set.of(seg.styles)
            : result!.intersection(seg.styles);
      }
    });

    return result ?? {};
  }

  // -- Undo / Redo --

  /// Capture the current state as an undo entry and push it.
  ///
  /// Uses [_previousValue.selection] because inside [_onValueChanged],
  /// Flutter has already updated [value] to the post-edit state. We want
  /// the *pre-edit* cursor position so undo restores it correctly.
  void _pushUndo() {
    final displaySel = _previousValue.selection.isValid
        ? _previousValue.selection
        : value.selection;
    final modelSel = _selectionToModel(displaySel);
    _undoManager.push(
      UndoEntry(
        document: _document,
        selection: modelSel,
        timestamp: DateTime.now(),
      ),
    );
  }

  /// Undo the last edit. Restores the document and cursor from the snapshot.
  void undo() =>
      _applyUndoRedo(retrieve: _undoManager.undo, stash: _undoManager.pushRedo);

  /// Redo the last undone edit. Restores the document and cursor from the snapshot.
  void redo() => _applyUndoRedo(
    retrieve: _undoManager.redo,
    stash: _undoManager.pushUndoRaw,
  );

  void _applyUndoRedo({
    required UndoEntry? Function() retrieve,
    required void Function(UndoEntry) stash,
  }) {
    final entry = retrieve();
    if (entry == null) return;

    stash(
      UndoEntry(
        document: _document,
        selection: _selectionToModel(value.selection),
        timestamp: DateTime.now(),
      ),
    );

    _document = entry.document as Document<B>;
    _syncToTextField(modelSelection: entry.selection);
    _setStyleStateFromResolvedStyles(
      _document.stylesAt(
        entry.selection.baseOffset.clamp(0, _document.plainText.length),
      ),
    );
  }

  // -- Public queries --

  /// Encode the current selection as markdown. Returns null if no selection.
  String? encodeSelection() {
    if (!value.selection.isValid || value.selection.isCollapsed) return null;
    final modelSel = _selectionToModel(value.selection);
    final (start, end) = _orderedRange(modelSel);
    final blocks = _document.extractRange(start, end);
    if (blocks.isEmpty) return null;
    final tempDoc = Document(blocks);
    return MarkdownCodec(schema: _schema).encode(tempDoc);
  }

  /// Delete the current selection through the document model.
  ///
  /// Does nothing if the selection is collapsed or invalid.
  void deleteSelection() {
    if (!value.selection.isValid || value.selection.isCollapsed) return;
    final modelSel = _selectionToModel(value.selection);
    final (start, end) = _orderedRange(modelSel);
    final startPos = _document.blockAt(start);
    final endPos = _document.blockAt(end);

    _pushUndo();

    final ops = <EditOperation>[];

    if (startPos.blockIndex == endPos.blockIndex) {
      ops.add(
        DeleteText(startPos.blockIndex, startPos.localOffset, end - start),
      );
    } else {
      ops.add(
        DeleteRange(
          startPos.blockIndex,
          startPos.localOffset,
          endPos.blockIndex,
          endPos.localOffset,
        ),
      );
    }

    // If the selection started at position 0 of a non-default block,
    // reset to default (e.g. cutting all text from a heading → paragraph).
    if (startPos.localOffset == 0) {
      final blockType = _document.allBlocks[startPos.blockIndex].blockType;
      if (blockType != _schema.defaultBlockType) {
        ops.add(
          ChangeBlockType(
            startPos.blockIndex,
            _schema.defaultBlockType,
            policies: _schema.policies,
          ),
        );
      }
    }

    final cursor = TextSelection.collapsed(offset: start);
    _commitTransaction(
      Transaction(operations: ops, selectionAfter: cursor),
      cursorOverride: cursor,
    );
  }

  /// Rich copy: encode the selection as markdown and place it on the clipboard.
  ///
  /// Returns true if something was copied.
  bool richCopy() {
    final md = encodeSelection();
    if (md == null) return false;
    Clipboard.setData(ClipboardData(text: md));
    return true;
  }

  /// Rich cut: encode the selection as markdown, place it on the clipboard,
  /// then delete the selection through the document model.
  ///
  /// Returns true if something was cut.
  bool richCut() {
    final md = encodeSelection();
    if (md == null) return false;
    Clipboard.setData(ClipboardData(text: md));
    deleteSelection();
    return true;
  }

  /// Whether the block at the cursor can be indented.
  bool get canIndent {
    if (!value.selection.isValid || !value.selection.isCollapsed) return false;
    final modelSel = _selectionToModel(value.selection);
    final pos = _document.blockAt(modelSel.baseOffset);
    final result = IndentBlock(
      pos.blockIndex,
      policies: _schema.policies,
    ).apply(_document);
    return !identical(result, _document);
  }

  /// Whether the block at the cursor can be changed to [type].
  /// Returns false for void types, same-type no-ops, and policy violations.
  bool canSetBlockType(B type) {
    if (!value.selection.isValid) return false;
    if (_schema.isVoid(type)) return false;
    final modelSel = _selectionToModel(value.selection);
    final pos = _document.blockAt(modelSel.baseOffset);
    final block = _document.allBlocks[pos.blockIndex];
    if (block.blockType == type) return true; // already this type — "valid"
    final result = ChangeBlockType(
      pos.blockIndex,
      type,
      policies: _schema.policies,
    ).apply(_document);
    return !identical(result, _document);
  }

  /// Whether the block at the cursor can be outdented (is nested).
  bool get canOutdent {
    if (!value.selection.isValid || !value.selection.isCollapsed) return false;
    final modelSel = _selectionToModel(value.selection);
    final pos = _document.blockAt(modelSel.baseOffset);
    return _document.depthOf(pos.blockIndex) > 0;
  }

  // -- Public actions --

  void indent() {
    if (!value.selection.isValid) return;
    final modelSel = _selectionToModel(value.selection);
    final (start, end) = _orderedRange(modelSel);
    final startBlock = _document.blockAt(start).blockIndex;
    final endBlock = _document.blockAt(end).blockIndex;

    _pushUndo();
    // Indent from first to last so they all become siblings under the
    // preceding block, rather than nesting inside each other.
    for (var i = startBlock; i <= endBlock; i++) {
      _document = IndentBlock(i, policies: _schema.policies).apply(_document);
    }
    _syncToTextField(modelSelection: modelSel);
    _setStyleStateFromResolvedStyles(_document.stylesAt(start));
  }

  void outdent() {
    if (!value.selection.isValid) return;
    final modelSel = _selectionToModel(value.selection);
    final (start, end) = _orderedRange(modelSel);
    final startBlock = _document.blockAt(start).blockIndex;
    final endBlock = _document.blockAt(end).blockIndex;

    _pushUndo();
    // Collect block IDs and original depths. Process first-to-last so
    // parents outdent before children (children travel with parent).
    // Skip blocks whose depth already decreased (moved with parent).
    // For siblings at the same depth, insert after the last outdented
    // block to preserve order (OutdentBlock inserts after the parent,
    // which reverses siblings when done first-to-last).
    final blockInfo = <(String, int)>[];
    for (var i = startBlock; i <= endBlock; i++) {
      blockInfo.add((_document.allBlocks[i].id, _document.depthOf(i)));
    }
    String? lastOutdentedId;
    int? lastOriginalDepth;
    for (final (id, originalDepth) in blockInfo) {
      final idx = _document.indexOfBlock(id);
      if (idx < 0) continue;
      final currentDepth = _document.depthOf(idx);
      if (currentDepth < originalDepth) continue; // Moved with parent.
      if (currentDepth > 0) {
        // Sibling of the previously outdented block: insert after it
        // to preserve order instead of using OutdentBlock (which inserts
        // after the shared parent, reversing order).
        if (lastOutdentedId != null && originalDepth == lastOriginalDepth) {
          final block = _document.allBlocks[idx];
          _document = _document.removeBlockPromoteChildren(idx);
          final insertAfter = _document.indexOfBlock(lastOutdentedId);
          if (insertAfter >= 0) {
            _document = _document.insertAfterFlatIndex(insertAfter, block);
            lastOutdentedId = id;
            continue;
          }
        }
        _document = OutdentBlock(idx).apply(_document);
        lastOutdentedId = id;
        lastOriginalDepth = originalDepth;
      }
    }
    _syncToTextField(modelSelection: modelSel);
    _setStyleStateFromResolvedStyles(_document.stylesAt(start));
  }

  /// Insert a divider at the cursor position.
  ///
  /// Splits the current block at the cursor, inserts a divider before the
  /// second half, and places the cursor after the divider. Only works on
  /// root-level non-void blocks.
  void insertDivider() {
    if (!value.selection.isValid) return;
    final modelSel = _selectionToModel(value.selection);
    final pos = _document.blockAt(modelSel.baseOffset);
    final block = _document.allBlocks[pos.blockIndex];

    // Don't insert divider inside a void block or nested block.
    if (_schema.isVoid(block.blockType)) return;
    if (_document.depthOf(pos.blockIndex) > 0) return;

    _pushUndo();

    // Split at cursor, then change the new block to divider, then split
    // again to create a paragraph after the divider.
    final dividerBlock = TextBlock<B>(
      id: generateBlockId(),
      blockType: BlockType.divider as B,
    );

    // Split current block at cursor position.
    _document = SplitBlock(
      pos.blockIndex,
      pos.localOffset,
      defaultBlockType: _schema.defaultBlockType,
      isListLikeFn: _schema.isListLike,
    ).apply(_document);
    // Insert divider between the two halves.
    _document = _document.insertAfterFlatIndex(pos.blockIndex, dividerBlock);
    // Cursor goes to the block after the divider (pos.blockIndex + 2).
    final cursorOffset = _document.globalOffset(pos.blockIndex + 2, 0);
    _syncToTextField(
      modelSelection: TextSelection.collapsed(offset: cursorOffset),
    );
    _setStyleStateFromResolvedStyles(_document.stylesAt(cursorOffset));
  }

  /// Insert a soft line break (`\n`) within the current block.
  ///
  /// Unlike Enter (which splits into a new block), this keeps the cursor
  /// in the same block. Works on any non-void block.
  void insertSoftBreak() {
    if (!value.selection.isValid) return;
    final modelSel = _selectionToModel(value.selection);
    final pos = _document.blockAt(modelSel.baseOffset);
    final block = _document.allBlocks[pos.blockIndex];
    if (_schema.isVoid(block.blockType)) return;

    _pushUndo();

    final ops = <EditOperation>[];

    // Delete selection first if non-collapsed.
    if (!modelSel.isCollapsed) {
      final start = modelSel.start;
      final end = modelSel.end;
      final startPos = _document.blockAt(start);
      final endPos = _document.blockAt(end);
      if (startPos.blockIndex == endPos.blockIndex) {
        ops.add(
          DeleteText(
            startPos.blockIndex,
            startPos.localOffset,
            endPos.localOffset - startPos.localOffset,
          ),
        );
      }
    }

    final insertOffset = pos.localOffset;
    ops.add(InsertText(pos.blockIndex, insertOffset, '\n'));

    final globalAfter =
        _document.globalOffset(pos.blockIndex, insertOffset) + 1;
    final tx = Transaction(
      operations: ops,
      selectionAfter: TextSelection.collapsed(offset: globalAfter),
    );
    _document = tx.apply(_document);
    _syncToTextField(
      modelSelection: TextSelection.collapsed(offset: globalAfter),
    );
    _setStyleStateFromResolvedStyles(_document.stylesAt(globalAfter));
  }

  /// Whether a divider can be inserted at the cursor position.
  bool get canInsertDivider {
    if (!value.selection.isValid) return false;
    final modelSel = _selectionToModel(value.selection);
    final pos = _document.blockAt(modelSel.baseOffset);
    final block = _document.allBlocks[pos.blockIndex];
    if (_schema.isVoid(block.blockType)) return false;
    if (_document.depthOf(pos.blockIndex) > 0) return false;
    return true;
  }

  /// Toggle an inline style.
  ///
  /// - Collapsed cursor: toggles the style in [_typingStyles] so the next
  ///   typed text gets (or loses) the style.
  /// - Non-collapsed selection: applies [ToggleStyle] to the selected range.
  void toggleStyle(S style) {
    if (!value.selection.isValid) return;
    assert(
      !_schema.inlineStyleDef(style).isDataCarrying,
      'toggleStyle only supports formatting styles. Use setInlineEntity or removeInlineEntity for data-carrying inline entities.',
    );
    if (_schema.inlineStyleDef(style).isDataCarrying) return;

    if (value.selection.isCollapsed) {
      if (_typingStyles.contains(style)) {
        _typingStyles = Set.of(_typingStyles)..remove(style);
      } else {
        _typingStyles = Set.of(_typingStyles)..add(style);
      }
      _styleOverrideOffset = displayToModel(value.selection.baseOffset);
      notifyListeners();
      return;
    }

    // Non-collapsed: apply ToggleStyle to each block in the range.
    final modelSel = _selectionToModel(value.selection);
    final (start, end) = _orderedRange(modelSel);

    final ops = <EditOperation>[];
    _forEachBlockInRange(start, end, (i, _, localStart, localEnd) {
      ops.add(ToggleStyle(i, localStart, localEnd, style));
    });

    if (ops.isEmpty) return;

    _pushUndo();
    final tx = Transaction(operations: ops, selectionAfter: modelSel);
    _document = tx.apply(_document);
    _setStyleStateFromResolvedStyles(
      _selectionStylesForSelection(
        TextSelection(baseOffset: start, extentOffset: end),
      ),
    );
    _syncToTextField(modelSelection: modelSel);
  }

  /// Apply a data-carrying inline entity to the current selection.
  ///
  /// - **Non-collapsed selection:** applies [type] with [data].
  /// - **Collapsed cursor inside an entity of the same type:** updates that
  ///   entity's payload (and optionally its display [text]).
  /// - **Collapsed cursor not on that entity type:** inserts a new entity at
  ///   the cursor using [text], or the entity's default display string.
  void setInlineEntity(E type, InlineEntityData data, {String? text}) {
    final def = _schema.inlineEntityDef(type);
    assert(def != null, 'No inline entity definition registered for $type.');
    if (def == null) return;
    final attributes = def.encode(data);
    if (!value.selection.isValid) return;

    if (value.selection.isCollapsed) {
      final modelOffset = displayToModel(value.selection.baseOffset);
      final run = _segmentRunAtModelOffset(
        modelOffset,
        boundary: SegmentBoundary.backward,
      );
      if (run != null && _inlineEntityTypeOf(run.segment) == type) {
        _pushUndo();
        final ops = <EditOperation>[
          ToggleStyle(
            run.blockIndex,
            run.localStart,
            run.localEnd,
            type,
            attributes: run.segment.attributes,
          ),
          if (text != null) ...[
            DeleteText(
              run.blockIndex,
              run.localStart,
              run.localEnd - run.localStart,
            ),
            InsertText(
              run.blockIndex,
              run.localStart,
              text,
              styles: {type},
              attributes: attributes,
            ),
          ] else
            ToggleStyle(
              run.blockIndex,
              run.localStart,
              run.localEnd,
              type,
              attributes: attributes,
            ),
        ];
        final cursorAfter =
            run.globalStart + (text?.length ?? (modelOffset - run.globalStart));
        _document = Transaction(
          operations: ops,
          selectionAfter: TextSelection.collapsed(offset: cursorAfter),
        ).apply(_document);
        _syncToTextField(
          modelSelection: TextSelection.collapsed(offset: cursorAfter),
        );
        return;
      }

      final pos = _document.blockAt(modelOffset);
      final displayText = text ?? _defaultInlineEntityText(type, data);
      if (displayText == null || displayText.isEmpty) return;
      _pushUndo();
      final ops = <EditOperation>[
        InsertText(pos.blockIndex, pos.localOffset, displayText),
        ToggleStyle(
          pos.blockIndex,
          pos.localOffset,
          pos.localOffset + displayText.length,
          type,
          attributes: attributes,
        ),
      ];
      final cursorAfter = modelOffset + displayText.length;
      _document = Transaction(
        operations: ops,
        selectionAfter: TextSelection.collapsed(offset: cursorAfter),
      ).apply(_document);
      _syncToTextField(
        modelSelection: TextSelection.collapsed(offset: cursorAfter),
      );
      return;
    }

    final (start, end) = _orderedRange(_selectionToModel(value.selection));

    if (text != null) {
      final startPos = _document.blockAt(start);
      final endPos = _document.blockAt(end);
      _pushUndo();
      final ops = <EditOperation>[];

      _forEachBlockInRange(start, end, (i, block, localStart, localEnd) {
        var offset = 0;
        for (final seg in block.segments) {
          final segEnd = offset + seg.text.length;
          if (segEnd > localStart &&
              offset < localEnd &&
              seg.styles.contains(type)) {
            ops.add(
              ToggleStyle(
                i,
                localStart,
                localEnd,
                type,
                attributes: seg.attributes,
              ),
            );
            break;
          }
          offset = segEnd;
        }
      });

      if (startPos.blockIndex == endPos.blockIndex) {
        ops.add(
          DeleteText(startPos.blockIndex, startPos.localOffset, end - start),
        );
      } else {
        ops.add(
          DeleteRange(
            startPos.blockIndex,
            startPos.localOffset,
            endPos.blockIndex,
            endPos.localOffset,
          ),
        );
      }

      ops.add(
        InsertText(
          startPos.blockIndex,
          startPos.localOffset,
          text,
          styles: {type},
          attributes: attributes,
        ),
      );

      final cursorAfter = start + text.length;
      _document = Transaction(
        operations: ops,
        selectionAfter: TextSelection.collapsed(offset: cursorAfter),
      ).apply(_document);
      _syncToTextField(
        modelSelection: TextSelection.collapsed(offset: cursorAfter),
      );
      return;
    }

    final removeOps = <EditOperation>[];
    final addOps = <EditOperation>[];
    _forEachBlockInRange(start, end, (i, block, localStart, localEnd) {
      var hasEntity = false;
      var offset = 0;
      for (final seg in block.segments) {
        final segEnd = offset + seg.text.length;
        if (segEnd > localStart &&
            offset < localEnd &&
            seg.styles.contains(type)) {
          hasEntity = true;
          break;
        }
        offset = segEnd;
      }
      if (hasEntity) {
        removeOps.add(
          ToggleStyle(i, localStart, localEnd, type, attributes: attributes),
        );
      }
      addOps.add(
        ToggleStyle(i, localStart, localEnd, type, attributes: attributes),
      );
    });

    if (addOps.isEmpty) return;

    _pushUndo();
    final modelSel = TextSelection(baseOffset: start, extentOffset: end);
    _document = Transaction(
      operations: [...removeOps, ...addOps],
      selectionAfter: modelSel,
    ).apply(_document);
    _setStyleStateFromResolvedStyles(
      _selectionStylesForSelection(
        TextSelection(baseOffset: start, extentOffset: end),
      ),
    );
    _syncToTextField(modelSelection: modelSel);
  }

  /// Remove an inline entity from the current cursor or selection.
  ///
  /// - **Collapsed cursor inside an entity of [type]:** removes that whole entity.
  /// - **Non-collapsed selection:** removes [type] anywhere in the selection.
  void removeInlineEntity(E type) {
    final def = _schema.inlineEntityDef(type);
    assert(def != null, 'No inline entity definition registered for $type.');
    if (def == null) return;
    if (!value.selection.isValid) return;
    if (value.selection.isCollapsed) {
      final modelOffset = displayToModel(value.selection.baseOffset);
      final run = _segmentRunAtModelOffset(
        modelOffset,
        boundary: SegmentBoundary.backward,
      );
      if (run == null || _inlineEntityTypeOf(run.segment) != type) return;

      _pushUndo();
      _document = Transaction(
        operations: [
          ToggleStyle(
            run.blockIndex,
            run.localStart,
            run.localEnd,
            type,
            attributes: run.segment.attributes,
          ),
        ],
        selectionAfter: TextSelection.collapsed(offset: modelOffset),
      ).apply(_document);
      _syncToTextField(
        modelSelection: TextSelection.collapsed(offset: modelOffset),
      );
      return;
    }

    final (start, end) = _orderedRange(_selectionToModel(value.selection));
    final ops = <EditOperation>[];
    _forEachBlockInRange(start, end, (i, block, localStart, localEnd) {
      var offset = 0;
      for (final seg in block.segments) {
        final segEnd = offset + seg.text.length;
        if (segEnd > localStart &&
            offset < localEnd &&
            _inlineEntityTypeOf(seg) == type) {
          ops.add(
            ToggleStyle(
              i,
              localStart,
              localEnd,
              type,
              attributes: seg.attributes,
            ),
          );
          break;
        }
        offset = segEnd;
      }
    });

    if (ops.isEmpty) return;

    _pushUndo();
    final modelSel = TextSelection.collapsed(offset: start);
    _document = Transaction(
      operations: ops,
      selectionAfter: modelSel,
    ).apply(_document);
    _syncToTextField(modelSelection: modelSel);
  }

  /// Change the block type of blocks in the current selection.
  ///
  /// - Collapsed selection: changes the single block at the cursor.
  /// - Non-collapsed selection: changes every block touched by the range.
  void setBlockType(B type) {
    if (!value.selection.isValid) return;
    final modelSel = _selectionToModel(value.selection);
    final (start, end) = _orderedRange(modelSel);
    final startBlock = _document.blockAt(start).blockIndex;
    final endBlock = _document.blockAt(end).blockIndex;

    _pushUndo();
    for (var i = startBlock; i <= endBlock; i++) {
      _document = ChangeBlockType(
        i,
        type,
        policies: _schema.policies,
      ).apply(_document);
    }
    _syncToTextField(modelSelection: modelSel);
  }

  /// Get the block type at the current cursor position.
  B get currentBlockType {
    if (!value.selection.isValid) return _schema.defaultBlockType;
    final modelSel = _selectionToModel(value.selection);
    final pos = _document.blockAt(modelSel.baseOffset);
    return _document.allBlocks[pos.blockIndex].blockType;
  }

  /// Whether the task at the cursor is checked. Returns false if not a task.
  bool get isTaskChecked {
    if (!value.selection.isValid) return false;
    final modelSel = _selectionToModel(value.selection);
    final pos = _document.blockAt(modelSel.baseOffset);
    final block = _document.allBlocks[pos.blockIndex];
    if (block.blockType != BlockType.taskItem) return false;
    return block.metadata[kCheckedKey] == true;
  }

  /// Toggle checked state of the task at the cursor.
  void toggleTaskChecked() {
    if (!value.selection.isValid) return;
    final modelSel = _selectionToModel(value.selection);
    final pos = _document.blockAt(modelSel.baseOffset);
    toggleTaskCheckedAt(pos.blockIndex);
  }

  /// Toggle checked state of the task at [flatIndex].
  ///
  /// Used by prefix tap handling — the checkbox prefix calls this directly
  /// with the block's flat index, independent of cursor position.
  void toggleTaskCheckedAt(int flatIndex) {
    final flat = _document.allBlocks;
    if (flatIndex < 0 || flatIndex >= flat.length) return;
    final block = flat[flatIndex];
    if (block.blockType != BlockType.taskItem) return;

    final current = block.metadata[kCheckedKey] == true;
    _pushUndo();
    _document = SetBlockMetadata(
      flatIndex,
      kCheckedKey,
      !current,
    ).apply(_document);

    // Preserve current selection if valid, otherwise just sync.
    final modelSel = value.selection.isValid
        ? _selectionToModel(value.selection)
        : null;
    _syncToTextField(modelSelection: modelSel);
  }

  // -- Edit pipeline --

  /// Run input rules on [tx], push undo, apply, sync to TextField, update styles.
  ///
  /// If no input rule overrides selectionAfter, the fallback selection is
  /// computed from the current display cursor against the NEW document.
  void _commitTransaction(Transaction tx, {TextSelection? cursorOverride}) {
    // During composing (and the resolve frame), skip input rules and undo.
    // One undo entry was already pushed when composing started.
    final isProvisional = _preComposingValue != null;

    var finalTx = tx;
    if (!isProvisional) {
      for (final rule in _inputRules) {
        final transformed = rule.tryTransform(finalTx, _document, _schema);
        if (transformed != null) {
          finalTx = transformed;
          break;
        }
      }
      _pushUndo();
    }

    _document = finalTx.apply(_document);

    final TextSelection afterSel;
    if (finalTx != tx && finalTx.selectionAfter != null) {
      // Input rule overrode the selection.
      afterSel = finalTx.selectionAfter!;
    } else if (cursorOverride != null) {
      // Caller supplied an explicit post-apply cursor (model space).
      afterSel = cursorOverride;
    } else {
      // Map the display cursor through the NEW document.
      final newModelOffset = displayToModel(value.selection.baseOffset);
      afterSel = TextSelection.collapsed(offset: newModelOffset);
    }
    _syncToTextField(modelSelection: afterSel);
    _setStyleStateFromResolvedStyles(
      _document.stylesAt(displayToModel(value.selection.baseOffset)),
    );
  }

  /// Handle selection-only changes (no text diff). Skips prefix chars,
  /// updates active styles, preserves manual style overrides.
  void _handleSelectionChange() {
    final adjusted = mapper.skipPrefixChars(
      text,
      value.selection,
      _previousValue.selection,
    );
    if (adjusted != null) {
      _isSyncing = true;
      value = value.copyWith(selection: adjusted);
      _previousValue = value;
      _isSyncing = false;
    }
    final modelOffset = displayToModel(value.selection.baseOffset);
    if (_styleOverrideOffset >= 0 && modelOffset == _styleOverrideOffset) {
      // Cursor still at the override position — preserve manual typing styles,
      // but still refresh the raw styles actually present in the document.
      _setStyleStateFromResolvedStyles(
        _selectionStylesForSelection(value.selection),
        preserveTypingOverride: true,
      );
    } else {
      _styleOverrideOffset = -1;
      _setStyleStateFromResolvedStyles(
        _selectionStylesForSelection(value.selection),
      );
    }
    _previousValue = value;
  }

  /// Handle deletion of only prefix chars (user backspaced over a bullet).
  /// Treats it as backspace at block start → merge (which input rules may
  /// intercept, e.g. list item → paragraph).
  void _handlePrefixDelete(int modelStart) {
    final pos = _document.blockAt(modelStart);
    final flat = _document.allBlocks;

    if (pos.blockIndex > 0 && pos.localOffset == 0) {
      // Backspace at block start → merge with previous block.
      final mergePoint = _document.globalOffset(
        pos.blockIndex - 1,
        flat[pos.blockIndex - 1].length,
      );
      final cursorAfter = TextSelection.collapsed(offset: mergePoint);
      final tx = Transaction(
        operations: [MergeBlocks(pos.blockIndex)],
        selectionAfter: cursorAfter,
      );
      _commitTransaction(tx, cursorOverride: cursorAfter);
      return;
    } else if (pos.localOffset == flat[pos.blockIndex].length &&
        pos.blockIndex + 1 < flat.length) {
      // Cursor at end of a block (e.g. after deleting an empty block's
      // placeholder) → forward-merge with the next block.
      final nextIndex = pos.blockIndex + 1;
      final cursorAfter = TextSelection.collapsed(offset: modelStart);
      final tx = Transaction(
        operations: [MergeBlocks(nextIndex)],
        selectionAfter: cursorAfter,
      );
      _commitTransaction(tx, cursorOverride: cursorAfter);
      return;
    } else if (pos.blockIndex == 0 && pos.localOffset == 0) {
      // First block: can't merge, but convert to default type.
      // ChangeBlockType handles outdenting children if the new type
      // doesn't allow them (via policies).
      final block = _document.allBlocks[0];
      if (block.blockType != _schema.defaultBlockType) {
        final tx = Transaction(
          operations: [
            ChangeBlockType(
              0,
              _schema.defaultBlockType,
              policies: _schema.policies,
            ),
          ],
          selectionAfter: const TextSelection.collapsed(offset: 0),
        );
        _commitTransaction(
          tx,
          cursorOverride: const TextSelection.collapsed(offset: 0),
        );
        return;
      }
    }

    // Prefix deleted but not at block start — just re-sync to restore it.
    _syncToTextField(
      modelSelection: TextSelection.collapsed(offset: modelStart),
    );
  }

  void _onValueChanged() {
    if (_isSyncing) return;

    final isComposing =
        value.composing.isValid && value.composing.start != value.composing.end;

    // Track composing lifecycle. On first composing frame, save the
    // pre-composing state and push one undo entry for the whole sequence.
    if (isComposing && _preComposingValue == null) {
      _preComposingValue = _previousValue;
      _pushUndo();
    }

    final cursor = value.selection.isValid ? value.selection.baseOffset : null;
    final diff = diffTexts(_previousValue.text, text, cursorOffset: cursor);

    // 1. Selection-only change (no text edit).
    if (diff == null) {
      _handleSelectionChange();
      if (!isComposing && _preComposingValue != null) {
        _finalizeComposing();
      }
      return;
    }

    // 2. Active composing — see [_handleComposingEdit].
    if (isComposing) {
      _handleComposingEdit(diff);
      return;
    }

    // 3. Non-composing text edit.
    final (modelDiff, displayOnlyDeleted) = _displayToModelDiff(diff);

    // 3a. Only display-only chars deleted (backspace over bullet prefix).
    if (modelDiff.deletedLength == 0 &&
        displayOnlyDeleted > 0 &&
        modelDiff.insertedText.isEmpty) {
      _handlePrefixDelete(modelDiff.start);
      if (_preComposingValue != null) _finalizeComposing();
      return;
    }

    // 3b. Build and commit the transaction.
    final modelSelection = _selectionToModel(value.selection);
    final (tx, pasteCursor) = _transactionFromDiff(modelDiff, modelSelection);
    if (tx == null) {
      _previousValue = value;
      if (_preComposingValue != null) _finalizeComposing();
      return;
    }

    // Cursor positioning strategy:
    // - Paste: use pasteCursor (computed from decoded block lengths).
    // - Platform cursor past the edit (autocorrect): the edit is mid-word
    //   but the cursor is further ahead (after the trailing space). Use
    //   the platform cursor mapped through the new document (null →
    //   fallback in _commitTransaction).
    // - Otherwise: use the diff-based cursor. Display-only chars (e.g.
    //   \u200B placeholder) may appear or disappear, making the platform
    //   cursor stale relative to the new display text.
    TextSelection? cursorOverride;
    if (pasteCursor != null) {
      cursorOverride = pasteCursor;
    } else {
      final diffEnd = diff.start + diff.insertedText.length;
      final platformCursor = value.selection.baseOffset;
      if (platformCursor <= diffEnd) {
        cursorOverride = TextSelection.collapsed(
          offset: modelDiff.start + modelDiff.insertedText.length,
        );
      }
    }
    _commitTransaction(tx, cursorOverride: cursorOverride);

    // Clear composing state AFTER the resolve frame so _commitTransaction
    // sees isProvisional and skips undo + input rules.
    if (_preComposingValue != null) {
      _preComposingValue = null;
      _composingModelCursor = null;
    }
  }

  // -- Composing helpers --

  /// Handle a text edit during active IME composing.
  ///
  /// Updates the document model so [buildTextSpan] renders composing text
  /// with full styling, but does NOT sync back to the platform. On Safari
  /// Web, pushing the value back via [_syncToTextField] during composing
  /// disrupts the browser's IME, causing dead key characters to persist.
  ///
  /// Also works around a Safari Web bug where the browser appends the
  /// resolved character AFTER the dead key instead of replacing it
  /// (e.g. "hello´é" instead of "helloé"). When an insert lands at or
  /// beyond the composing range end, the diff is rewritten to replace
  /// the composing range content (the dead key) with the resolved char.
  void _handleComposingEdit(TextDiff diff) {
    var adjusted = diff;
    if (diff.isInsert && value.composing.isValid) {
      final compStart = value.composing.start;
      final compEnd = value.composing.end;
      if (compStart < compEnd && diff.start >= compEnd) {
        adjusted = TextDiff(compStart, compEnd - compStart, diff.insertedText);
      }
    }

    final (modelDiff, _) = _displayToModelDiff(adjusted);
    final mSel = _selectionToModel(value.selection);
    final (tx, _) = _transactionFromDiff(modelDiff, mSel);
    if (tx != null) {
      _document = tx.apply(_document);
      _composingModelCursor = modelDiff.start + modelDiff.insertedText.length;
    }
    _previousValue = value;
  }

  /// End the composing lifecycle and sync model → display.
  ///
  /// On Safari Web the model may have been corrected during composing
  /// (dead key replaced with resolved char) while the platform text still
  /// has the uncorrected value. This sync reconciles the two.
  void _finalizeComposing() {
    _preComposingValue = null;
    final modelCursor = _composingModelCursor ?? _document.plainText.length;
    _composingModelCursor = null;
    _syncToTextField(
      modelSelection: TextSelection.collapsed(
        offset: modelCursor.clamp(0, _document.plainText.length),
      ),
    );
  }

  /// Translate a display-space [TextDiff] to model space.
  ///
  /// Strips display-only characters (prefix \uFFFC, spacer \u200C,
  /// empty block \u200B) from the inserted text and maps offsets
  /// through [displayToModel].
  ///
  /// Returns the model-space diff and the count of display-only chars
  /// that were deleted (used to detect prefix-only deletions).
  (TextDiff, int) _displayToModelDiff(TextDiff diff) {
    final cleanInserted = diff.insertedText
        .replaceAll('${mapper.spacerChar}\n', '')
        .replaceAll(mapper.spacerChar, '')
        .replaceAll(mapper.prefixChar, '')
        .replaceAll(mapper.emptyBlockChar, '');
    final modelStart = displayToModel(diff.start);
    final modelEnd = displayToModel(diff.start + diff.deletedLength);
    final modelDeletedLength = modelEnd - modelStart;
    final displayOnlyDeleted = diff.deletedLength - modelDeletedLength;
    return (
      TextDiff(modelStart, modelDeletedLength, cleanInserted),
      displayOnlyDeleted,
    );
  }

  // -- Transaction building (all in model space) --

  /// Returns (transaction, optional model-space cursor override).
  /// The cursor override is used by paste to position the cursor correctly.
  (Transaction?, TextSelection?) _transactionFromDiff(
    TextDiff diff,
    TextSelection selection,
  ) {
    if (diff.deletedLength == 0 && diff.insertedText.isEmpty) {
      return (null, null);
    }

    // Tab character — strip it. Indent is handled by BulletEditor's
    // onKeyEvent (which must intercept Tab to prevent focus traversal).
    // If \t somehow reaches here (e.g. external paste), just discard it.
    if (diff.insertedText == '\t' && diff.deletedLength == 0) {
      _syncToTextField(modelSelection: selection);
      return (null, null);
    }

    // Multi-character insert (paste heuristic): try markdown decode.
    // Fires for both pure inserts and selection replacements (delete + insert).
    // If the decoded result has formatting, use PasteBlocks.
    if (diff.insertedText.length > 1) {
      final pasteResult = _tryMarkdownPaste(diff, selection);
      if (pasteResult != null) return pasteResult;
    }

    // Pure newline insert → split (no delete involved).
    if (diff.insertedText == '\n' && diff.deletedLength == 0) {
      final pos = _document.blockAt(diff.start);
      // After split, cursor goes to the start of the new block (index + 1).
      // Compute the model offset: everything before the split point, plus the
      // separator (\n) between the two blocks = diff.start + 1 char past
      // the split point... but actually it's simpler: the new block starts
      // at model offset = (text before split point) + 1 (block separator).
      // That's diff.start + 1 if splitting at end, or the global offset of
      // the new block at local 0. We compute it post-apply via cursorOverride.
      final splitOffset = diff.start;
      // When splitting at offset 0 of a non-empty block, the new empty
      // block is inserted BEFORE. The cursor stays on the original block
      // (now at splitOffset + 1) — the user pressed Enter to push their
      // line down, so the cursor follows the content.
      final cursorAfter = TextSelection.collapsed(offset: splitOffset + 1);
      return (
        Transaction(
          operations: [
            SplitBlock(
              pos.blockIndex,
              pos.localOffset,
              defaultBlockType: _schema.defaultBlockType,
              isListLikeFn: _schema.isListLike,
            ),
          ],
          selectionAfter: selection,
        ),
        cursorAfter,
      );
    }

    // General delete (possibly cross-block) + optional insert.
    final startPos = _document.blockAt(diff.start);

    if (diff.deletedLength > 0) {
      final deleteEnd = diff.start + diff.deletedLength;
      final endPos = _document.blockAt(deleteEnd);

      final ops = <EditOperation>[];

      if (startPos.blockIndex == endPos.blockIndex) {
        ops.add(
          DeleteText(
            startPos.blockIndex,
            startPos.localOffset,
            diff.deletedLength,
          ),
        );
      } else if (endPos.blockIndex == startPos.blockIndex + 1 &&
          startPos.localOffset ==
              _document.allBlocks[startPos.blockIndex].length &&
          endPos.localOffset == 0 &&
          diff.insertedText.isEmpty) {
        // Delete exactly one block boundary — use MergeBlocks for input rules.
        ops.add(MergeBlocks(endPos.blockIndex));
      } else {
        ops.add(
          DeleteRange(
            startPos.blockIndex,
            startPos.localOffset,
            endPos.blockIndex,
            endPos.localOffset,
          ),
        );
      }

      if (diff.insertedText.isNotEmpty) {
        final (insertStyles, insertAttrs) =
            _stylesAndAttrsForInsertAt(diff.start);
        ops.add(
          InsertText(
            startPos.blockIndex,
            startPos.localOffset,
            diff.insertedText,
            styles: insertStyles,
            attributes: insertAttrs,
          ),
        );
      }

      // Cut/delete from position 0 of a non-default block → reset to default.
      // The cursor was at the very start of the block's content, so the
      // block formatting (heading, list item, etc.) should be stripped.
      // This applies to both within-block cuts and cross-block selections
      // that start at the beginning of a block.
      if (startPos.localOffset == 0 && diff.insertedText.isEmpty) {
        final blockType = _document.allBlocks[startPos.blockIndex].blockType;
        if (blockType != _schema.defaultBlockType) {
          ops.add(
            ChangeBlockType(
              startPos.blockIndex,
              _schema.defaultBlockType,
              policies: _schema.policies,
            ),
          );
        }
      }

      return (Transaction(operations: ops, selectionAfter: selection), null);
    }

    // Pure insert (no delete).
    if (diff.insertedText.isNotEmpty) {
      final (insertStyles, insertAttrs) = _stylesAndAttrsForInsertAt(diff.start);
      return (
        Transaction(
          operations: [
            InsertText(
              startPos.blockIndex,
              startPos.localOffset,
              diff.insertedText,
              styles: insertStyles,
              attributes: insertAttrs,
            ),
          ],
          selectionAfter: selection,
        ),
        null,
      );
    }

    return (null, null);
  }

  // -- Paste helpers --

  /// Try to decode pasted text as markdown. Returns (transaction, modelCursor)
  /// if the decoded result has formatting, or null to fall through.
  (Transaction, TextSelection)? _tryMarkdownPaste(
    TextDiff diff,
    TextSelection selection,
  ) {
    final codec = MarkdownCodec(schema: _schema);
    final decoded = codec.decode(diff.insertedText);
    final blocks = decoded.allBlocks;

    // Check if the decoded result has any formatting worth preserving.
    // If it's just a single paragraph with no styles/attributes, skip — let
    // the normal plain-text pipeline handle it.
    final hasFormatting =
        blocks.length > 1 ||
        blocks.any((b) => b.blockType != _schema.defaultBlockType) ||
        blocks.any(
          (b) => b.segments.any(
            (s) => s.styles.isNotEmpty || s.attributes.isNotEmpty,
          ),
        );

    if (!hasFormatting) return null;

    final ops = <EditOperation>[];

    // If there's a deletion (selection replacement), delete first.
    if (diff.deletedLength > 0) {
      final startPos = _document.blockAt(diff.start);
      final deleteEnd = diff.start + diff.deletedLength;
      final endPos = _document.blockAt(deleteEnd);
      if (startPos.blockIndex == endPos.blockIndex) {
        ops.add(
          DeleteText(
            startPos.blockIndex,
            startPos.localOffset,
            diff.deletedLength,
          ),
        );
      } else {
        ops.add(
          DeleteRange(
            startPos.blockIndex,
            startPos.localOffset,
            endPos.blockIndex,
            endPos.localOffset,
          ),
        );
      }
    }

    final pos = _document.blockAt(diff.start);

    ops.add(PasteBlocks(pos.blockIndex, pos.localOffset, decoded.blocks));

    // Compute cursor position: end of the last pasted block.
    var cursorOffset = diff.start;
    for (final b in blocks) {
      cursorOffset += b.length;
    }
    // Add separators between blocks.
    cursorOffset += blocks.length - 1;

    final modelCursor = TextSelection.collapsed(offset: cursorOffset);
    return (
      Transaction(operations: ops, selectionAfter: selection),
      modelCursor,
    );
  }

  // -- TextField sync --

  /// Push document state to the TextField. Selection is in model space and
  /// gets translated to display space.
  void _syncToTextField({TextSelection? modelSelection}) {
    _isSyncing = true;
    final displayText = mapper.buildDisplayText(_document, _schema);
    final modelSel =
        modelSelection ??
        TextSelection.collapsed(offset: _document.plainText.length);
    final displaySel = _selectionToDisplay(modelSel);

    // Preserve the composing range during IME composing so the platform
    // knows composing is still active.
    final composing = _preComposingValue != null && value.composing.isValid
        ? value.composing
        : TextRange.empty;

    value = TextEditingValue(
      text: displayText,
      selection: TextSelection(
        baseOffset: displaySel.baseOffset.clamp(0, displayText.length),
        extentOffset: displaySel.extentOffset.clamp(0, displayText.length),
      ),
      composing: composing,
    );
    // Always notify even if the TextEditingValue is identical — the document
    // structure may have changed (e.g. indent/outdent) which affects
    // buildTextSpan output without changing the raw display text.
    notifyListeners();
    _previousValue = value;
    _isSyncing = false;
  }

  // -- Tap handling --

  /// Get the styled segment at a model offset, or null if out of range.
  /// Delegates to [Document.segmentAt] with forward boundary.
  StyledSegment? segmentAtOffset(int modelOffset) =>
      _segmentRunAtModelOffset(modelOffset)?.segment;

  /// Get the inline entity at a display offset, or null if not on one.
  /// Checks both forward and backward boundaries so tapping at either
  /// edge of an entity detects it.
  InlineEntityInfo<E>? inlineEntityAtDisplayOffset(int displayOffset) =>
      _inlineEntityInfoFromRun(
        _inlineEntityRunAtDisplayOffset(
          displayOffset,
          boundary: SegmentBoundary.forward,
        ),
      ) ??
      _inlineEntityInfoFromRun(
        _inlineEntityRunAtDisplayOffset(
          displayOffset,
          boundary: SegmentBoundary.backward,
        ),
      );

  // -- Rendering --

  /// Called when a prefix widget (bullet, checkbox, etc.) is tapped.
  /// Override or set [onPrefixTap] to customize behavior.
  ///
  /// Default: toggles checked state for task items, no-op for other types and
  /// in a read-only editor.
  spans.PrefixTapCallback? onPrefixTap;

  void _defaultPrefixTap(BuildContext context, int flatIndex, TextBlock block) {
    final host = context.widget;
    if (host is EditableText && host.readOnly) return;
    if (block.blockType == BlockType.taskItem) {
      toggleTaskCheckedAt(flatIndex);
    }
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    return spans.buildDocumentSpan(
      _document,
      style,
      _schema,
      onPrefixTap:
          onPrefixTap ??
          (flatIndex, block) => _defaultPrefixTap(context, flatIndex, block),
    );
  }

  @override
  void dispose() {
    removeListener(_onValueChanged);
    super.dispose();
  }
}
