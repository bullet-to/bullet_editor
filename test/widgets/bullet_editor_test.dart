import 'package:bullet_editor/bullet_editor.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('BulletEditor link tap', () {
    testWidgets('tapping text allows segment lookup via controller', (
      tester,
    ) async {
      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.paragraph,
            segments: [
              const StyledSegment('Visit '),
              const StyledSegment(
                'Google',
                {InlineEntityType.link},
                {'url': 'https://google.com'},
              ),
              const StyledSegment(' today'),
            ],
          ),
        ]),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: BulletEditor(controller: controller),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      final textFieldFinder = find.byType(TextField);
      expect(textFieldFinder, findsOneWidget);

      // Tap near the left of the text field.
      final box = tester.getRect(textFieldFinder);
      await tester.tapAt(Offset(box.left + box.width * 0.25, box.top + 20));
      await tester.pumpAndSettle();

      // After tapping, the selection should be valid and we can look up the segment.
      expect(controller.value.selection.isValid, isTrue);
      final segment = controller.segmentAtOffset(
        controller.value.selection.baseOffset,
      );
      expect(segment, isNotNull);
    });

    testWidgets('onInlineEntityTap fires with entity when tapping link text', (
      tester,
    ) async {
      String? tappedUrl;

      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.paragraph,
            segments: [
              const StyledSegment(
                'click here',
                {InlineEntityType.link},
                {'url': 'https://example.com'},
              ),
            ],
          ),
        ]),
        onInlineEntityTap: (entity) =>
            tappedUrl = (entity.data as LinkData).url,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: BulletEditor(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tap on the actual text, not the center of the container (which
      // is empty space below the text and should NOT trigger a link).
      final textFieldFinder = find.byType(TextField);
      final topLeft = tester.getTopLeft(textFieldFinder);
      await tester.tapAt(topLeft + const Offset(50, 20));
      await tester.pumpAndSettle();

      expect(tappedUrl, 'https://example.com');
    });

    testWidgets('onInlineEntityTap works for link inside list item', (
      tester,
    ) async {
      String? tappedUrl;

      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.listItem,
            segments: [
              const StyledSegment(
                'linked item',
                {InlineEntityType.link},
                {'url': 'https://example.com/list'},
              ),
            ],
          ),
        ]),
        onInlineEntityTap: (entity) =>
            tappedUrl = (entity.data as LinkData).url,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: BulletEditor(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final textFieldFinder = find.byType(TextField);
      final topLeft = tester.getTopLeft(textFieldFinder);
      await tester.tapAt(topLeft + const Offset(70, 20));
      await tester.pumpAndSettle();

      expect(tappedUrl, 'https://example.com/list');
    });

    testWidgets('segmentAtOffset returns correct segment for each block', (
      tester,
    ) async {
      // Unit-level test that the segment lookup works for different offsets
      // across multiple blocks, without relying on simulated taps.
      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.paragraph,
            segments: [const StyledSegment('first block')],
          ),
          TextBlock(
            id: 'b',
            blockType: BlockType.paragraph,
            segments: [const StyledSegment('second block')],
          ),
          TextBlock(
            id: 'c',
            blockType: BlockType.paragraph,
            segments: [const StyledSegment('third block')],
          ),
        ]),
      );

      // 'first block' = offsets 0..10, \n at 11,
      // 'second block' = offsets 12..23, \n at 24,
      // 'third block' = offsets 25..35.
      expect(controller.segmentAtOffset(0)?.text, 'first block');
      expect(controller.segmentAtOffset(5)?.text, 'first block');
      expect(controller.segmentAtOffset(12)?.text, 'second block');
      expect(controller.segmentAtOffset(18)?.text, 'second block');
      expect(controller.segmentAtOffset(25)?.text, 'third block');
      expect(controller.segmentAtOffset(30)?.text, 'third block');

      controller.dispose();
    });

    testWidgets('tapping plain text does not trigger onInlineEntityTap', (
      tester,
    ) async {
      String? tappedUrl;

      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.paragraph,
            segments: [
              const StyledSegment('just plain text here nothing special'),
            ],
          ),
        ]),
        onInlineEntityTap: (entity) =>
            tappedUrl = (entity.data as LinkData).url,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: BulletEditor(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final textFieldFinder = find.byType(TextField);
      await tester.tapAt(tester.getCenter(textFieldFinder));
      await tester.pumpAndSettle();

      // Plain text should not trigger onInlineEntityTap.
      expect(tappedUrl, isNull);

      // But the segment at the cursor should be valid plain text.
      expect(controller.value.selection.isValid, isTrue);
      final segment = controller.segmentAtOffset(
        controller.value.selection.baseOffset,
      );
      expect(segment, isNotNull);
      expect(segment!.styles, isNot(contains(InlineEntityType.link)));
    });
  });

  group('BulletEditor checkbox tap', () {
    Future<EditorController> pumpTask(
      WidgetTester tester, {
      required bool readOnly,
    }) async {
      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.taskItem,
            segments: [const StyledSegment('Buy milk')],
            metadata: {kCheckedKey: false},
          ),
        ]),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BulletEditor(controller: controller, readOnly: readOnly),
          ),
        ),
      );
      return controller;
    }

    Finder checkbox() => find.descendant(
      of: find.byType(EditableText),
      matching: find.byType(Container),
    );

    bool isChecked(EditorController controller) =>
        controller.document.allBlocks.first.metadata[kCheckedKey] == true;

    testWidgets('toggles the task when editable', (tester) async {
      final controller = await pumpTask(tester, readOnly: false);

      await tester.tap(checkbox().first);
      await tester.pumpAndSettle();

      expect(isChecked(controller), isTrue);
    });

    testWidgets('leaves the task unchanged when read-only', (tester) async {
      final controller = await pumpTask(tester, readOnly: true);

      await tester.tap(checkbox().first, warnIfMissed: false);
      await tester.pumpAndSettle();

      expect(isChecked(controller), isFalse);
    });

    testWidgets('still calls a custom onPrefixTap when read-only', (
      tester,
    ) async {
      final controller = await pumpTask(tester, readOnly: true);
      var taps = 0;
      controller.onPrefixTap = (_, _) => taps++;
      // Rebuild the text so the new callback is picked up.
      controller.value = controller.value.copyWith(
        selection: const TextSelection.collapsed(offset: 2),
      );
      await tester.pump();

      await tester.tap(checkbox().first);
      await tester.pumpAndSettle();

      expect(taps, 1);
      expect(isChecked(controller), isFalse);
    });
  });

  group('BulletEditor read-only keyboard', () {
    testWidgets('no shortcut edits the document', (tester) async {
      final schema = EditorSchema.standard();
      final controller = EditorController(
        schema: schema,
        document: MarkdownCodec(schema: schema).decode('- one\n- two'),
      );
      addTearDown(controller.dispose);
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BulletEditor(
              controller: controller,
              focusNode: focusNode,
              readOnly: true,
            ),
          ),
        ),
      );
      final before = controller.markdown;

      Future<void> press(
        LogicalKeyboardKey key, {
        LogicalKeyboardKey? modifier,
      }) async {
        focusNode.requestFocus();
        await tester.pump();
        controller.value = controller.value.copyWith(
          selection: TextSelection(
            baseOffset: controller.text.length - 3,
            extentOffset: controller.text.length,
          ),
        );
        if (modifier != null) await tester.sendKeyDownEvent(modifier);
        await tester.sendKeyEvent(key);
        if (modifier != null) await tester.sendKeyUpEvent(modifier);
        await tester.pump();
      }

      await press(LogicalKeyboardKey.tab);
      expect(controller.markdown, before, reason: 'Tab');
      await press(LogicalKeyboardKey.enter, modifier: LogicalKeyboardKey.shift);
      expect(controller.markdown, before, reason: 'Shift+Enter');
      await press(LogicalKeyboardKey.keyB, modifier: LogicalKeyboardKey.meta);
      expect(controller.markdown, before, reason: 'Cmd+B');
      await press(LogicalKeyboardKey.keyX, modifier: LogicalKeyboardKey.meta);
      expect(controller.markdown, before, reason: 'Cmd+X');
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  });

  group('BulletEditor Tab indent/outdent', () {
    testWidgets('Tab key indents via onKeyEvent', (tester) async {
      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.listItem,
            segments: [const StyledSegment('first')],
          ),
          TextBlock(
            id: 'b',
            blockType: BlockType.listItem,
            segments: [const StyledSegment('second')],
          ),
        ]),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: BulletEditor(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Focus and place cursor in "second".
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();
      final secondStart = controller.text.indexOf('second');
      controller.value = controller.value.copyWith(
        selection: TextSelection.collapsed(offset: secondStart),
      );
      await tester.pump();

      // Send Tab key event — handled by onKeyEvent → indent().
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();

      expect(
        controller.document.blocks.length,
        1,
        reason: 'second should be nested under first',
      );
      expect(controller.document.blocks[0].children.length, 1);
      expect(controller.document.blocks[0].children[0].plainText, 'second');
      expect(controller.text.contains('\t'), isFalse);
    });

    testWidgets('Shift+Tab key outdents via onKeyEvent', (tester) async {
      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.listItem,
            segments: [const StyledSegment('parent')],
            children: [
              TextBlock(
                id: 'b',
                blockType: BlockType.listItem,
                segments: [const StyledSegment('child')],
              ),
            ],
          ),
        ]),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: BulletEditor(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Focus and place cursor in "child".
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();
      final childStart = controller.text.indexOf('child');
      controller.value = controller.value.copyWith(
        selection: TextSelection.collapsed(offset: childStart),
      );
      await tester.pump();

      // Send Shift+Tab.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();

      // "child" should now be a root sibling.
      expect(controller.document.blocks.length, 2);
      expect(controller.document.blocks[1].plainText, 'child');
    });

    testWidgets('consecutive Tab then Shift+Tab round-trips', (tester) async {
      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.listItem,
            segments: [const StyledSegment('first')],
          ),
          TextBlock(
            id: 'b',
            blockType: BlockType.listItem,
            segments: [const StyledSegment('second')],
          ),
        ]),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: BulletEditor(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();
      final secondStart = controller.text.indexOf('second');
      controller.value = controller.value.copyWith(
        selection: TextSelection.collapsed(offset: secondStart),
      );
      await tester.pump();

      // Tab → indent.
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();

      expect(
        controller.document.blocks.length,
        1,
        reason: 'second nested under first',
      );

      // Shift+Tab → outdent.
      final childStart = controller.text.indexOf('second');
      controller.value = controller.value.copyWith(
        selection: TextSelection.collapsed(offset: childStart),
      );
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();

      expect(
        controller.document.blocks.length,
        2,
        reason: 'second back at root level',
      );
    });
  });

  group('BulletEditor undo/redo via Actions', () {
    testWidgets('UndoTextIntent routes to controller.undo()', (tester) async {
      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.paragraph,
            segments: [const StyledSegment('hello')],
          ),
        ]),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: BulletEditor(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Focus the text field and type something.
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();
      controller.value = controller.value.copyWith(
        selection: const TextSelection.collapsed(offset: 5),
      );
      // Simulate a typed character so there's something to undo.
      controller.value = controller.value.copyWith(
        text: controller.value.text.replaceRange(5, 5, 'X'),
        selection: const TextSelection.collapsed(offset: 6),
      );
      await tester.pump();
      expect(controller.document.allBlocks.first.plainText, contains('X'));

      // Dispatch UndoTextIntent via the Actions widget.
      final context = tester.element(find.byType(TextField));
      Actions.invoke(
        context,
        const UndoTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();

      // After undo, the 'X' should be gone.
      expect(controller.document.allBlocks.first.plainText, 'hello');
    });

    testWidgets('RedoTextIntent routes to controller.redo()', (tester) async {
      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.paragraph,
            segments: [const StyledSegment('hello')],
          ),
        ]),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: BulletEditor(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Focus and type.
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();
      controller.value = controller.value.copyWith(
        selection: const TextSelection.collapsed(offset: 5),
      );
      controller.value = controller.value.copyWith(
        text: controller.value.text.replaceRange(5, 5, 'X'),
        selection: const TextSelection.collapsed(offset: 6),
      );
      await tester.pump();

      // Undo first.
      final context = tester.element(find.byType(TextField));
      Actions.invoke(
        context,
        const UndoTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();
      expect(controller.document.allBlocks.first.plainText, 'hello');

      // Now redo.
      Actions.invoke(
        context,
        const RedoTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();
      expect(controller.document.allBlocks.first.plainText, contains('X'));
    });
  });

  group('BulletEditor text capitalization', () {
    testWidgets('defaults to sentences so keyboards auto-capitalize', (
      tester,
    ) async {
      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.paragraph,
            segments: [const StyledSegment('hello')],
          ),
        ]),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: BulletEditor(controller: controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final textField = tester.widget<TextField>(find.byType(TextField));
      expect(textField.textCapitalization, TextCapitalization.sentences);
    });

    testWidgets('threads an explicit textCapitalization to the TextField', (
      tester,
    ) async {
      final controller = EditorController(
        schema: EditorSchema.standard(),
        document: Document([
          TextBlock(
            id: 'a',
            blockType: BlockType.paragraph,
            segments: [const StyledSegment('hello')],
          ),
        ]),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 200,
              child: BulletEditor(
                controller: controller,
                textCapitalization: TextCapitalization.none,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final textField = tester.widget<TextField>(find.byType(TextField));
      expect(textField.textCapitalization, TextCapitalization.none);
    });
  });
}
